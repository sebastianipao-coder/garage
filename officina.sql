-- OFFICINA
-- Gli amministratori (e il responsabile) mandano una moto con i suoi problemi in officina.
-- Il meccanico vede solo i lavori dell'officina, senza prezzi: li lavora, segna pezzi usati
-- (scaricati subito dal magazzino), ore e note, chiede i pezzi mancanti e la segna "Pronta".
-- Un amministratore conferma: i problemi si chiudono e nasce l'intervento con il costo.

-- ruolo meccanico
alter table public.membri drop constraint if exists membri_ruolo_ok;
alter table public.membri add constraint membri_ruolo_ok
  check (ruolo in ('admin', 'gestore', 'meccanico') and (ruolo <> 'gestore' or sede is not null));

create or replace function public.is_meccanico() returns boolean
language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.membri where user_id = auth.uid() and ruolo = 'meccanico');
$$;

-- tabelle
create table if not exists public.officina (id uuid primary key default gen_random_uuid(), data jsonb not null default '{}', created_at timestamptz not null default now());
create table if not exists public.storico_riparazioni (id uuid primary key default gen_random_uuid(), data jsonb not null default '{}', created_at timestamptz not null default now());
create table if not exists public.impostazioni (chiave text primary key, valore jsonb);
alter table public.officina enable row level security;
alter table public.storico_riparazioni enable row level security;
alter table public.impostazioni enable row level security;
drop policy if exists garage_admin on public.officina;
create policy garage_admin on public.officina for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists garage_admin on public.storico_riparazioni;
create policy garage_admin on public.storico_riparazioni for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists garage_admin on public.impostazioni;
create policy garage_admin on public.impostazioni for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.officina, public.storico_riparazioni, public.impostazioni to authenticated;
do $$ begin alter publication supabase_realtime add table public.officina; exception when duplicate_object then null; end $$;

create or replace function private.chi() returns text language sql stable security definer set search_path to '' as $$
  select email::text from auth.users where id = auth.uid();
$$;
create or replace function private.adesso() returns text language sql stable as $$ select to_char(now() at time zone 'Europe/Rome', 'YYYY-MM-DD"T"HH24:MI:SS') $$;
create or replace function private.oggi() returns text language sql stable as $$ select to_char(now() at time zone 'Europe/Rome', 'YYYY-MM-DD') $$;

-- 1) manda in officina (admin / responsabile)
create or replace function public.officina_invia(p_moto uuid, p_problemi text[], p_priorita text, p_nota text)
returns uuid language plpgsql security definer set search_path to '' as $$
declare v_moto jsonb; v_job uuid; v_jd jsonb; v_prob jsonb; p jsonb;
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  select data into v_moto from public.moto where id = p_moto for update;
  if v_moto is null then raise exception 'moto non trovata'; end if;
  select coalesce(jsonb_agg(x), '[]') into v_prob from jsonb_array_elements(coalesce(v_moto->'problemi', '[]')) x where x->>'id' = any(coalesce(p_problemi, '{}'));
  if jsonb_array_length(v_prob) = 0 and coalesce(trim(p_nota), '') = '' then raise exception 'scegli almeno un problema o scrivi cosa fare'; end if;
  if coalesce(p_priorita, '') not in ('alta', 'normale', 'bassa') then p_priorita := 'normale'; end if;

  select id, data into v_job, v_jd from public.officina where id = nullif(v_moto->>'officinaId', '')::uuid and data->>'stato' not in ('chiusa', 'annullata') for update;
  if v_job is not null then -- già in officina: aggiungo i problemi nuovi al lavoro aperto
    for p in select * from jsonb_array_elements(v_prob) loop
      if not exists (select 1 from jsonb_array_elements(v_jd->'problemi') y where y->>'id' = p->>'id') then
        v_jd := jsonb_set(v_jd, '{problemi}', (v_jd->'problemi') || jsonb_build_array(p));
      end if;
    end loop;
    v_jd := v_jd || jsonb_build_object('priorita', p_priorita);
    if coalesce(trim(p_nota), '') <> '' then v_jd := v_jd || jsonb_build_object('nota', trim(concat_ws(E'\n', nullif(v_jd->>'nota', ''), trim(p_nota)))); end if;
    update public.officina set data = v_jd where id = v_job;
    return v_job;
  end if;

  v_job := gen_random_uuid();
  insert into public.officina (id, data) values (v_job, jsonb_build_object(
    'motoId', p_moto::text, 'sede', v_moto->>'sede', 'stato', 'da_fare', 'priorita', p_priorita, 'nota', coalesce(trim(p_nota), ''),
    'problemi', v_prob, 'aggiunti', '[]'::jsonb, 'pezzi', '[]'::jsonb, 'richieste', '[]'::jsonb, 'ore', null, 'noteMeccanico', '',
    'inviato', jsonb_build_object('chi', private.chi(), 'data', private.adesso()),
    'stati', jsonb_build_array(jsonb_build_object('stato', 'da_fare', 'data', private.adesso(), 'chi', private.chi()))));
  update public.moto set data = data || jsonb_build_object('officinaId', v_job::text) where id = p_moto;
  return v_job;
end $$;

-- 2) dati per il meccanico: lavori aperti, le loro moto (senza problemi) e il magazzino (senza prezzi e fornitori)
create or replace function public.officina_dati() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  return jsonb_build_object(
    'officina', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'data', o.data) order by o.created_at) from public.officina o
                  where o.data->>'stato' not in ('chiusa', 'annullata') or (o.data->'chiusa'->>'data') >= to_char(now() - interval '7 days', 'YYYY-MM-DD')), '[]'),
    'moto', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'data', jsonb_build_object('numero', m.data->'numero', 'marca', m.data->'marca', 'modello', m.data->'modello',
                  'targa', m.data->'targa', 'telaio', m.data->'telaio', 'anno', m.data->'anno', 'km', m.data->'km', 'sede', m.data->'sede', 'ultimoTagliando', m.data->'ultimoTagliando', 'officinaId', m.data->'officinaId')))
                  from public.moto m where exists (select 1 from public.officina o where o.data->>'motoId' = m.id::text)), '[]'),
    'ricambi', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'data', jsonb_build_object('nome', r.data->'nome', 'descrizione', r.data->'descrizione', 'codice', r.data->'codice', 'quantita', r.data->'quantita'))
                  order by coalesce(r.data->>'nome', r.data->>'descrizione')) from public.ricambi r), '[]'));
end $$;

-- 3) storico per i pezzi suggeriti: interventi già fatti + storico caricato da Excel (senza prezzi)
create or replace function public.officina_storico() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  return coalesce((select jsonb_agg(x) from (
    select jsonb_build_object('modello', concat_ws(' ', m.data->>'marca', m.data->>'modello'), 'testo', concat_ws(' ', i.data->>'tipo', i.data->>'descrizione'),
      'pezzi', (select coalesce(jsonb_agg(jsonb_build_object('nome', p->>'nome', 'codice', p->>'codice', 'qta', p->'qta')), '[]') from jsonb_array_elements(coalesce(i.data->'ricambi', '[]')) p)) x
    from public.interventi i left join public.moto m on m.id::text = i.data->>'motoId'
    where jsonb_array_length(coalesce(i.data->'ricambi', '[]')) > 0
    union all
    select jsonb_build_object('modello', s.data->>'modello', 'testo', concat_ws(' ', s.data->>'problema', s.data->>'lavoro'), 'pezzi', coalesce(s.data->'pezzi', '[]')) from public.storico_riparazioni s
  ) t), '[]');
end $$;

-- 4) il meccanico lavora: stato, ore, note (non può chiudere)
create or replace function public.officina_lavora(p_id uuid, p_stato text, p_ore numeric, p_note text)
returns void language plpgsql security definer set search_path to '' as $$
declare v jsonb;
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  select data into v from public.officina where id = p_id for update;
  if v is null or v->>'stato' in ('chiusa', 'annullata') then raise exception 'lavoro non più aperto'; end if;
  if p_stato is not null and p_stato not in ('da_fare', 'in_lavorazione', 'attesa_pezzi', 'pronta') then raise exception 'stato non valido'; end if;
  if p_stato is not null and p_stato <> v->>'stato' then
    v := v || jsonb_build_object('stato', p_stato, 'stati', coalesce(v->'stati', '[]') || jsonb_build_array(jsonb_build_object('stato', p_stato, 'data', private.adesso(), 'chi', private.chi())));
    if p_stato = 'pronta' then v := v || jsonb_build_object('pronta', jsonb_build_object('data', private.adesso(), 'chi', private.chi())); end if;
  end if;
  if p_ore is not null then v := v || jsonb_build_object('ore', greatest(0, p_ore)); end if;
  if p_note is not null then v := v || jsonb_build_object('noteMeccanico', p_note); end if;
  update public.officina set data = v where id = p_id;
end $$;

-- 5) pezzi usati: il magazzino si muove subito, per differenza
create or replace function public.officina_pezzi(p_id uuid, p_pezzi jsonb)
returns void language plpgsql security definer set search_path to '' as $$
declare v jsonb; r record; v_disp numeric; v_nuovi jsonb := '[]';
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  select data into v from public.officina where id = p_id for update;
  if v is null or v->>'stato' in ('chiusa', 'annullata') then raise exception 'lavoro non più aperto'; end if;
  for r in
    with nuovi as (select x->>'id' as id, sum(greatest(0, coalesce((x->>'qta')::numeric, 0))) as qta from jsonb_array_elements(coalesce(p_pezzi, '[]')) x group by 1),
         vecchi as (select x->>'id' as id, sum(coalesce((x->>'qta')::numeric, 0)) as qta from jsonb_array_elements(coalesce(v->'pezzi', '[]')) x group by 1)
    select coalesce(n.id, o.id) as id, coalesce(n.qta, 0) as nq, coalesce(n.qta, 0) - coalesce(o.qta, 0) as delta
    from nuovi n full join vecchi o on o.id = n.id
  loop
    if r.delta > 0 then
      select coalesce((data->>'quantita')::numeric, 0) into v_disp from public.ricambi where id = r.id::uuid for update;
      if v_disp is null then raise exception 'ricambio non trovato'; end if;
      if v_disp < r.delta then
        raise exception 'Di "%" ne restano solo % in magazzino', (select coalesce(data->>'nome', data->>'descrizione') from public.ricambi where id = r.id::uuid), v_disp;
      end if;
    end if;
    if r.delta <> 0 then
      update public.ricambi set data = jsonb_set(data, '{quantita}', to_jsonb(greatest(0, coalesce((data->>'quantita')::numeric, 0) - r.delta))) where id = r.id::uuid;
    end if;
    if r.nq > 0 then
      v_nuovi := v_nuovi || coalesce((select jsonb_build_array(jsonb_build_object('id', rc.id, 'nome', coalesce(rc.data->>'nome', rc.data->>'descrizione'), 'codice', rc.data->>'codice', 'qta', r.nq))
                             from public.ricambi rc where rc.id = r.id::uuid), '[]'::jsonb);
    end if;
  end loop;
  update public.officina set data = jsonb_set(v, '{pezzi}', coalesce(v_nuovi, '[]')) where id = p_id;
end $$;

-- 6) problema trovato dal meccanico
create or replace function public.officina_aggiungi_problema(p_id uuid, p_voce text, p_nota text)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  if coalesce(trim(p_voce), '') = '' then raise exception 'scrivi il problema'; end if;
  update public.officina set data = jsonb_set(data, '{aggiunti}', coalesce(data->'aggiunti', '[]') || jsonb_build_array(jsonb_build_object(
    'id', gen_random_uuid()::text, 'voce', trim(p_voce), 'nota', coalesce(trim(p_nota), ''), 'data', private.oggi(), 'chi', private.chi())))
  where id = p_id and data->>'stato' not in ('chiusa', 'annullata');
  if not found then raise exception 'lavoro non più aperto'; end if;
end $$;

-- 7) richiesta di un pezzo che manca
create or replace function public.officina_richiedi(p_id uuid, p_nome text, p_qta numeric, p_nota text)
returns void language plpgsql security definer set search_path to '' as $$
declare v jsonb;
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  if coalesce(trim(p_nome), '') = '' then raise exception 'scrivi il pezzo che serve'; end if;
  select data into v from public.officina where id = p_id for update;
  if v is null or v->>'stato' in ('chiusa', 'annullata') then raise exception 'lavoro non più aperto'; end if;
  v := jsonb_set(v, '{richieste}', coalesce(v->'richieste', '[]') || jsonb_build_array(jsonb_build_object(
    'id', gen_random_uuid()::text, 'nome', trim(p_nome), 'qta', greatest(1, coalesce(p_qta, 1)), 'nota', coalesce(trim(p_nota), ''), 'data', private.adesso(), 'chi', private.chi(), 'stato', 'richiesto')));
  if v->>'stato' <> 'attesa_pezzi' then
    v := v || jsonb_build_object('stato', 'attesa_pezzi', 'stati', coalesce(v->'stati', '[]') || jsonb_build_array(jsonb_build_object('stato', 'attesa_pezzi', 'data', private.adesso(), 'chi', private.chi())));
  end if;
  update public.officina set data = v where id = p_id;
end $$;

-- 8) admin: richiesta ordinata / arrivata
create or replace function public.officina_richiesta(p_id uuid, p_rid text, p_stato text)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  if p_stato not in ('richiesto', 'ordinato', 'arrivato') then raise exception 'stato non valido'; end if;
  update public.officina set data = jsonb_set(data, '{richieste}', coalesce((select jsonb_agg(case when x->>'id' = p_rid then x || jsonb_build_object('stato', p_stato, 'aggiornato', private.adesso()) else x end)
    from jsonb_array_elements(coalesce(data->'richieste', '[]')) x), '[]')) where id = p_id;
end $$;

-- 9) admin conferma: chiude i problemi, crea l'intervento con il costo, la moto torna disponibile
create or replace function public.officina_chiudi(p_id uuid)
returns uuid language plpgsql security definer set search_path to '' as $$
declare v jsonb; v_moto jsonb; v_int uuid := gen_random_uuid(); v_ric jsonb; v_cric numeric; v_corario numeric; v_core numeric; v_desc text;
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  select data into v from public.officina where id = p_id for update;
  if v is null or v->>'stato' in ('chiusa', 'annullata') then raise exception 'lavoro non più aperto'; end if;
  select data into v_moto from public.moto where id = (v->>'motoId')::uuid for update;
  select coalesce(jsonb_agg(p || jsonb_build_object('prezzo', rc.data->'prezzo')), '[]'), coalesce(sum(coalesce(nullif(rc.data->>'prezzo', '')::numeric, 0) * (p->>'qta')::numeric), 0)
    into v_ric, v_cric from jsonb_array_elements(coalesce(v->'pezzi', '[]')) p left join public.ricambi rc on rc.id::text = p->>'id';
  select (valore #>> '{}')::numeric into v_corario from public.impostazioni where chiave = 'costo_orario';
  v_core := round(coalesce((v->>'ore')::numeric, 0) * coalesce(v_corario, 0), 2);
  select string_agg(concat(x->>'voce', case when coalesce(x->>'nota', '') <> '' then ' (' || (x->>'nota') || ')' end), '; ') into v_desc
    from jsonb_array_elements(coalesce(v->'problemi', '[]') || coalesce(v->'aggiunti', '[]')) x;
  v_desc := concat_ws(' · ', nullif(v_desc, ''), nullif(v->>'nota', ''), nullif(v->>'noteMeccanico', ''));
  insert into public.interventi (id, data) values (v_int, jsonb_strip_nulls(jsonb_build_object(
    'motoId', v->>'motoId', 'data', private.oggi(), 'tipo', 'Officina', 'descrizione', v_desc, 'ricambi', v_ric,
    'ore', (v->>'ore')::numeric, 'costoOrario', v_corario, 'costoOre', nullif(v_core, 0), 'costo', round(v_cric + v_core, 2),
    'km', v_moto->'km', 'officina', 'Officina interna', 'lavoroId', p_id::text, 'creato', private.adesso())));
  -- chiudo solo i problemi mandati in officina con questo lavoro
  if v_moto is not null then
    update public.moto set data = (data - 'officinaId') || jsonb_build_object('problemi', coalesce((select jsonb_agg(x) from jsonb_array_elements(coalesce(data->'problemi', '[]')) x
      where not exists (select 1 from jsonb_array_elements(coalesce(v->'problemi', '[]')) y where y->>'id' = x->>'id')), '[]'))
    where id = (v->>'motoId')::uuid;
  end if;
  update public.officina set data = v || jsonb_build_object('stato', 'chiusa', 'interventoId', v_int::text, 'chiusa', jsonb_build_object('data', private.adesso(), 'chi', private.chi()),
    'stati', coalesce(v->'stati', '[]') || jsonb_build_array(jsonb_build_object('stato', 'chiusa', 'data', private.adesso(), 'chi', private.chi())))
  where id = p_id;
  return v_int;
end $$;

-- 10) admin annulla: i pezzi tornano in magazzino, i problemi restano aperti sulla moto
create or replace function public.officina_annulla(p_id uuid)
returns void language plpgsql security definer set search_path to '' as $$
declare v jsonb; p jsonb;
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  select data into v from public.officina where id = p_id for update;
  if v is null or v->>'stato' in ('chiusa', 'annullata') then raise exception 'lavoro non più aperto'; end if;
  for p in select * from jsonb_array_elements(coalesce(v->'pezzi', '[]')) loop
    update public.ricambi set data = jsonb_set(data, '{quantita}', to_jsonb(coalesce((data->>'quantita')::numeric, 0) + coalesce((p->>'qta')::numeric, 0))) where id::text = p->>'id';
  end loop;
  update public.moto set data = data - 'officinaId' where id = (v->>'motoId')::uuid and data->>'officinaId' = p_id::text;
  update public.officina set data = v || jsonb_build_object('stato', 'annullata', 'pezzi', '[]'::jsonb, 'annullata', jsonb_build_object('data', private.adesso(), 'chi', private.chi())) where id = p_id;
end $$;

-- 11) costo orario
create or replace function public.imposta_costo_orario(p_euro numeric)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  insert into public.impostazioni (chiave, valore) values ('costo_orario', to_jsonb(greatest(0, coalesce(p_euro, 0))))
  on conflict (chiave) do update set valore = excluded.valore;
end $$;

do $$ declare f text; begin
  foreach f in array array['public.officina_invia(uuid, text[], text, text)', 'public.officina_dati()', 'public.officina_storico()', 'public.officina_lavora(uuid, text, numeric, text)',
    'public.officina_pezzi(uuid, jsonb)', 'public.officina_aggiungi_problema(uuid, text, text)', 'public.officina_richiedi(uuid, text, numeric, text)',
    'public.officina_richiesta(uuid, text, text)', 'public.officina_chiudi(uuid)', 'public.officina_annulla(uuid)', 'public.imposta_costo_orario(numeric)', 'public.is_meccanico()'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
revoke all on function private.chi(), private.adesso(), private.oggi() from public, anon, authenticated;

-- gestore: la moto in officina non va controllata (gestore_dati lascia passare officinaId)
-- Garage → Utenti e Permessi: ruolo meccanico
create or replace function private.allinea_garage(p_user uuid, p_garage boolean, p_sede text, p_ruolo text default null) returns void
language plpgsql security definer set search_path to '' as $$
declare v_ruolo text;
begin
  -- senza ruolo indicato tengo quello che ha già (amministratore o meccanico)
  if p_ruolo is null then select ruolo into p_ruolo from public.membri where user_id = p_user; end if;
  v_ruolo := case when p_sede is not null then 'gestore' when p_ruolo = 'meccanico' then 'meccanico' else 'admin' end;
  if (not p_garage or v_ruolo <> 'admin') and exists (select 1 from public.membri where user_id = p_user and ruolo = 'admin')
     and (select count(*) from public.membri where ruolo = 'admin' and user_id <> p_user) = 0 then
    raise exception 'Garage deve avere almeno un amministratore';
  end if;
  if not p_garage then
    delete from public.membri where user_id = p_user;
  else
    insert into public.membri (user_id, ruolo, sede) values (p_user, v_ruolo, p_sede)
    on conflict (user_id) do update set ruolo = excluded.ruolo, sede = excluded.sede;
    delete from private.utenti_categoria where user_id = p_user;
  end if;
end $$;
drop function if exists private.allinea_garage(uuid, boolean, text);
revoke all on function private.allinea_garage(uuid, boolean, text, text) from public, anon, authenticated;

drop function if exists public.hub_imposta(uuid, boolean, text[], text);
create function public.hub_imposta(p_user uuid, p_approvato boolean, p_apps text[], p_sede text, p_ruolo_garage text default null)
returns void language plpgsql security definer set search_path to '' as $$
declare v_apps text[]; v_admin boolean;
begin
  if not public.hub_is_admin() then raise exception 'non autorizzato'; end if;
  if p_user = auth.uid() and not p_approvato then raise exception 'non puoi togliere l''accesso a te stesso'; end if;
  if p_sede is not null and p_sede not in ('BO','EP','PE','RU','SB') then raise exception 'punto vendita non valido'; end if;
  select coalesce(admin, false) into v_admin from private.hub_permessi where user_id = p_user;
  if coalesce(v_admin, false) then p_sede := null; p_ruolo_garage := 'admin'; end if;
  select coalesce(array_agg(distinct a), '{}') into v_apps from unnest(coalesce(p_apps, '{}')) a where a in ('garage','prenotazioni','giornate','budget');
  if not p_approvato then v_apps := '{}'; end if;
  insert into private.hub_permessi (user_id, approvato, apps, sede, aggiornato) values (p_user, p_approvato, v_apps, p_sede, now())
  on conflict (user_id) do update set approvato = excluded.approvato, apps = excluded.apps, sede = excluded.sede, aggiornato = now();
  perform private.allinea_garage(p_user, 'garage' = any(v_apps), p_sede, p_ruolo_garage);
end $$;
revoke all on function public.hub_imposta(uuid, boolean, text[], text, text) from public, anon;
grant execute on function public.hub_imposta(uuid, boolean, text[], text, text) to authenticated;

create or replace function public.imposta_ruolo(p_user uuid, p_ruolo text, p_sede text)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  if p_ruolo not in ('admin', 'gestore', 'meccanico', 'nessuno', 'famiglia') then raise exception 'ruolo non valido'; end if;
  if p_ruolo = 'gestore' and coalesce(p_sede, '') not in ('BO','EP','PE','RU','SB') then raise exception 'manca il punto vendita'; end if;
  perform private.allinea_garage(p_user, p_ruolo in ('admin', 'gestore', 'meccanico'), case when p_ruolo = 'gestore' then p_sede end, p_ruolo);
  if p_ruolo in ('admin', 'gestore', 'meccanico') then
    insert into private.hub_permessi (user_id, approvato, apps, sede) values (p_user, true, array['garage'], case when p_ruolo = 'gestore' then p_sede end)
    on conflict (user_id) do update set approvato = true, sede = case when private.hub_permessi.admin then null else excluded.sede end,
      apps = (select array_agg(distinct a) from unnest(private.hub_permessi.apps || array['garage']) a), aggiornato = now();
  else
    update private.hub_permessi set apps = array_remove(apps, 'garage'), aggiornato = now() where user_id = p_user;
    if p_ruolo = 'famiglia' then insert into private.utenti_categoria (user_id, categoria) values (p_user, 'famiglia') on conflict do nothing; end if;
  end if;
end $$;

-- NOTIFICHE PERMESSI: chi si registra senza invito → avviso agli amministratori di "Le mie app"
create or replace function public.push_iscrizioni_hub()
returns table(endpoint text, sub jsonb) language sql stable security definer set search_path to '' as $$
  select p.endpoint, p.sub from private.push_iscrizioni p
  join private.hub_permessi h on h.user_id = p.user_id and h.admin and h.approvato;
$$;
revoke all on function public.push_iscrizioni_hub() from public, anon, authenticated;
grant execute on function public.push_iscrizioni_hub() to service_role;
-- private.nuovo_utente(): se non c'è invito chiama net.http_post verso /functions/v1/notifiche
-- con { nuovoUtente: { email } } e l'intestazione x-cron-secret (letta da private.push_config).
