-- Ruoli: amministratori (vedono tutto) e gestori di punto vendita (solo moto e check della loro sede).

alter table public.membri add column if not exists ruolo text not null default 'admin';
alter table public.membri add column if not exists sede text;
do $$ begin
  alter table public.membri add constraint membri_ruolo_ok check (ruolo in ('admin', 'gestore') and (ruolo = 'admin' or sede is not null));
exception when duplicate_object then null;
end $$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.membri where user_id = auth.uid() and ruolo = 'admin');
$$;
create or replace function public.mia_sede() returns text
language sql stable security definer set search_path = '' as $$
  select sede from public.membri where user_id = auth.uid() and ruolo = 'gestore';
$$;
create or replace function public.mio_ruolo() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('ruolo', ruolo, 'sede', sede) from public.membri where user_id = auth.uid();
$$;
revoke execute on function public.is_admin(), public.mia_sede(), public.mio_ruolo() from public, anon;
grant execute on function public.is_admin(), public.mia_sede(), public.mio_ruolo() to authenticated;

-- Accesso ai dati
do $$
declare t text;
begin
  foreach t in array array['moto','interventi','documenti','ricambi','spostamenti','controlli'] loop
    execute format('drop policy if exists garage_accesso on public.%I', t);
    execute format('drop policy if exists garage_admin on public.%I', t);
    execute format('create policy garage_admin on public.%I for all to authenticated using (public.is_admin()) with check (public.is_admin())', t);
  end loop;
end $$;
drop policy if exists gestore_lettura on public.moto;
create policy gestore_lettura on public.moto for select to authenticated using (data->>'sede' = public.mia_sede());
drop policy if exists gestore_lettura on public.controlli;
create policy gestore_lettura on public.controlli for select to authenticated using (data->>'sede' = public.mia_sede());

drop policy if exists garage_file on storage.objects;
create policy garage_file on storage.objects for all to authenticated
  using (bucket_id = 'documenti' and public.is_admin())
  with check (bucket_id = 'documenti' and public.is_admin());

-- Salvataggio del check (anche per i gestori, solo sulle moto della loro sede)
create or replace function public.salva_check(p_moto uuid, p_controllo jsonb, p_moto_upd jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare v_sede text; v_upd jsonb;
begin
  select data->>'sede' into v_sede from public.moto where id = p_moto;
  if v_sede is null and not public.is_admin() then raise exception 'moto non trovata'; end if;
  if not (public.is_admin() or (v_sede is not null and v_sede = public.mia_sede())) then raise exception 'non autorizzato'; end if;
  insert into public.controlli (id, data)
    values (coalesce((p_controllo->>'id')::uuid, gen_random_uuid()), (p_controllo - 'id') || jsonb_build_object('motoId', p_moto::text, 'sede', v_sede))
    on conflict (id) do nothing;
  select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) into v_upd
    from jsonb_each(coalesce(p_moto_upd, '{}'::jsonb)) where key in ('km', 'ultimoTagliando', 'ultimoCheck', 'problemi', 'aggiornato');
  update public.moto set data = data || v_upd where id = p_moto;
end $$;
revoke execute on function public.salva_check(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.salva_check(uuid, jsonb, jsonb) to authenticated;

-- Inviti: uno per gli amministratori e uno per ogni punto vendita
create table if not exists private.inviti (codice text primary key, ruolo text not null, sede text);
alter table private.inviti enable row level security;
insert into private.inviti (codice, ruolo, sede)
  select codice, 'admin', null from private.invito where id = 1 on conflict do nothing;
insert into private.inviti (codice, ruolo, sede)
  select encode(extensions.gen_random_bytes(12), 'hex'), 'gestore', s
    from unnest(array['BO', 'EP', 'PE', 'RU', 'SB']) s
   where not exists (select 1 from private.inviti i where i.ruolo = 'gestore' and i.sede = s);

create or replace function private.nuovo_utente() returns trigger
language plpgsql security definer set search_path = '' as $$
declare inv record;
begin
  select * into inv from private.inviti where codice = coalesce(new.raw_user_meta_data->>'invito', '');
  if found then
    insert into public.membri (user_id, ruolo, sede) values (new.id, inv.ruolo, inv.sede) on conflict (user_id) do nothing;
  end if;
  return new;
end $$;

create or replace function public.inviti_lista() returns table (ruolo text, sede text, codice text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  return query select i.ruolo, i.sede, i.codice from private.inviti i order by i.ruolo, i.sede nulls first;
end $$;
create or replace function public.rigenera_invito_ruolo(p_ruolo text, p_sede text) returns text
language plpgsql security definer set search_path = '' as $$
declare c text := encode(extensions.gen_random_bytes(12), 'hex');
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  delete from private.inviti where ruolo = p_ruolo and sede is not distinct from p_sede;
  insert into private.inviti (codice, ruolo, sede) values (c, p_ruolo, p_sede);
  return c;
end $$;

-- Categoria "famiglia": account conosciuti ma senza accesso all'app
create table if not exists private.utenti_categoria (user_id uuid primary key references auth.users(id) on delete cascade, categoria text not null);
alter table private.utenti_categoria enable row level security;

-- Gestione utenti (solo amministratori)
drop function if exists public.utenti_lista();
create or replace function public.utenti_lista() returns table (id uuid, email text, ultimo_accesso timestamptz, ruolo text, sede text)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  return query select u.id, u.email::text, u.last_sign_in_at, coalesce(m.ruolo, c.categoria), m.sede
    from auth.users u left join public.membri m on m.user_id = u.id left join private.utenti_categoria c on c.user_id = u.id
    where not (m.user_id is null and c.categoria = 'famiglia')
    order by u.created_at;
end $$;
create or replace function public.imposta_ruolo(p_user uuid, p_ruolo text, p_sede text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  if p_ruolo not in ('admin', 'gestore', 'nessuno', 'famiglia') then raise exception 'ruolo non valido'; end if;
  if p_ruolo = 'gestore' and coalesce(p_sede, '') = '' then raise exception 'manca il punto vendita'; end if;
  if p_ruolo <> 'admin' and (select count(*) from public.membri where ruolo = 'admin' and user_id <> p_user) = 0 then
    raise exception 'deve restare almeno un amministratore';
  end if;
  delete from private.utenti_categoria where user_id = p_user;
  if p_ruolo in ('nessuno', 'famiglia') then
    delete from public.membri where user_id = p_user;
    if p_ruolo = 'famiglia' then insert into private.utenti_categoria (user_id, categoria) values (p_user, 'famiglia'); end if;
  else
    insert into public.membri (user_id, ruolo, sede) values (p_user, p_ruolo, case when p_ruolo = 'gestore' then p_sede end)
    on conflict (user_id) do update set ruolo = excluded.ruolo, sede = excluded.sede;
  end if;
end $$;
revoke execute on function public.inviti_lista(), public.rigenera_invito_ruolo(text, text), public.utenti_lista(), public.imposta_ruolo(uuid, text, text) from public, anon;
grant execute on function public.inviti_lista(), public.rigenera_invito_ruolo(text, text), public.utenti_lista(), public.imposta_ruolo(uuid, text, text) to authenticated;

-- Funzioni esistenti: solo amministratori (il vecchio invito unico non serve più)
drop function if exists public.rigenera_invito();
create or replace function public.codice_invito() returns text
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  return (select codice from private.inviti where ruolo = 'admin' limit 1);
end $$;
create or replace function public.calendario_link() returns text
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  return (select token from private.calendario where id = 1);
end $$;
create or replace function public.salva_push(sub jsonb) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  insert into private.push_iscrizioni (endpoint, user_id, sub) values (sub->>'endpoint', auth.uid(), sub)
  on conflict (endpoint) do update set user_id = excluded.user_id, sub = excluded.sub;
end $$;
create or replace function public.push_iscrizioni(uid uuid default null) returns table (endpoint text, sub jsonb)
language sql stable security definer set search_path = '' as $$
  select p.endpoint, p.sub from private.push_iscrizioni p
  join public.membri m on m.user_id = p.user_id and m.ruolo = 'admin'
  where uid is null or p.user_id = uid;
$$;

-- Greta e Agata: famiglia, senza accesso
delete from public.membri where user_id in (select id from auth.users where email in ('greta.gambirasioo@gmail.com', 'arcangeliagata44@gmail.com'));
insert into private.utenti_categoria (user_id, categoria)
  select id, 'famiglia' from auth.users where email in ('greta.gambirasioo@gmail.com', 'arcangeliagata44@gmail.com')
  on conflict (user_id) do update set categoria = excluded.categoria;

select u.email, coalesce(m.ruolo, c.categoria, 'nessuno') as ruolo, m.sede
  from auth.users u left join public.membri m on m.user_id = u.id left join private.utenti_categoria c on c.user_id = u.id order by u.created_at;

-- I problemi aperti li vedono solo amministratori (e in futuro il meccanico):
-- i gestori leggono moto e check da gestore_dati(), che toglie problemi, risposte e note.
drop policy if exists gestore_lettura on public.moto;
drop policy if exists gestore_lettura on public.controlli;
create or replace function public.gestore_dati(p_tab text)
returns table(id uuid, data jsonb)
language plpgsql stable security definer set search_path to '' as $$
declare v_sede text := public.mia_sede();
begin
  if public.is_admin() then raise exception 'usa le tabelle'; end if;
  if v_sede is null then return; end if;
  if p_tab = 'moto' then
    return query select m.id, m.data - 'problemi' - 'demolizione' - 'demolizioniAnnullate' from public.moto m where m.data->>'sede' = v_sede and coalesce(m.data->>'stato', '') <> 'Demolita' order by m.created_at;
  elsif p_tab = 'controlli' then
    return query select c.id, c.data - 'problemi' - 'voci' - 'note' - 'altre' from public.controlli c where c.data->>'sede' = v_sede order by c.created_at;
  else
    raise exception 'tabella non valida';
  end if;
end $$;
revoke all on function public.gestore_dati(text) from public, anon;
grant execute on function public.gestore_dati(text) to authenticated;
