-- Punto vendita sulla persona + regole che impediscono ai dati di sovrascriversi.
-- Una persona ha un punto vendita (BO, EP, PE, RU, SB) oppure "tutti" (null).
-- Gestore = persona con un punto vendita: in ogni app vede e modifica solo quello.

alter table private.hub_permessi add column if not exists sede text;
alter table private.hub_permessi drop constraint if exists hub_permessi_sede_ok;
alter table private.hub_permessi add constraint hub_permessi_sede_ok check (sede is null or sede in ('BO','EP','PE','RU','SB'));

-- da ora Garage è un'app come le altre nella lista delle app della persona
update private.hub_permessi p set sede = m.sede,
  apps = (select array_agg(distinct a) from unnest(p.apps || array['garage']) a)
  from public.membri m where m.user_id = p.user_id;

-- punto vendita della persona collegata (null = tutti)
create or replace function public.mio_pv() returns text
language sql stable security definer set search_path to '' as $$
  select coalesce((select sede from private.hub_permessi where user_id = auth.uid() and approvato),
                  (select sede from public.membri where user_id = auth.uid()));
$$;
-- regola per le app future: può toccare i dati di questo punto vendita?
create or replace function public.pv_ok(p_sede text) returns boolean
language sql stable security definer set search_path to '' as $$
  select exists (select 1 from private.hub_permessi where user_id = auth.uid() and approvato and (sede is null or sede = p_sede))
      or public.is_admin() or (p_sede is not null and p_sede = public.mia_sede());
$$;

create or replace function public.hub_io() returns jsonb
language sql stable security definer set search_path to '' as $$
  select jsonb_build_object(
    'email', (select email from auth.users where id = auth.uid()),
    'approvato', coalesce(p.approvato, false) or m.user_id is not null,
    'admin', coalesce(p.admin and p.approvato, false),
    'sede', coalesce(p.sede, m.sede),
    'apps', (select coalesce(array_agg(distinct a), '{}') from unnest(
              case when coalesce(p.approvato, false) then case when p.admin then array['prenotazioni','giornate','budget'] else p.apps end else '{}'::text[] end
              || case when m.user_id is not null then array['garage'] else '{}'::text[] end) a
              where a <> 'garage' or m.user_id is not null),
    'garage', case when m.user_id is null then null else jsonb_build_object('ruolo', m.ruolo, 'sede', m.sede) end)
  from (select auth.uid() as uid) x
  left join private.hub_permessi p on p.user_id = x.uid
  left join public.membri m on m.user_id = x.uid
  where x.uid is not null;
$$;

drop function if exists public.hub_lista();
create function public.hub_lista()
returns table(id uuid, email text, creato timestamptz, ultimo_accesso timestamptz, approvato boolean, admin boolean, apps text[], sede text, garage text)
language plpgsql stable security definer set search_path to '' as $$
begin
  if not public.hub_is_admin() then raise exception 'non autorizzato'; end if;
  return query select u.id, u.email::text, u.created_at, u.last_sign_in_at,
      coalesce(p.approvato, false) or m.user_id is not null, coalesce(p.admin, false),
      (select coalesce(array_agg(distinct a), '{}') from unnest(coalesce(p.apps, '{}') || case when m.user_id is not null then array['garage'] else '{}'::text[] end) a
        where a <> 'garage' or m.user_id is not null),
      coalesce(p.sede, m.sede), m.ruolo
    from auth.users u left join private.hub_permessi p on p.user_id = u.id left join public.membri m on m.user_id = u.id
    order by (coalesce(p.approvato, false) or m.user_id is not null), u.created_at desc;
end $$;

-- Garage segue la persona: con "tutti" è amministratore, con un punto vendita è gestore di quello
create or replace function private.allinea_garage(p_user uuid, p_garage boolean, p_sede text) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not p_garage then
    if exists (select 1 from public.membri where user_id = p_user and ruolo = 'admin')
       and (select count(*) from public.membri where ruolo = 'admin' and user_id <> p_user) = 0 then
      raise exception 'Garage deve avere almeno un amministratore';
    end if;
    delete from public.membri where user_id = p_user;
  else
    if p_sede is not null and exists (select 1 from public.membri where user_id = p_user and ruolo = 'admin')
       and (select count(*) from public.membri where ruolo = 'admin' and user_id <> p_user) = 0 then
      raise exception 'Garage deve avere almeno un amministratore';
    end if;
    insert into public.membri (user_id, ruolo, sede) values (p_user, case when p_sede is null then 'admin' else 'gestore' end, p_sede)
    on conflict (user_id) do update set ruolo = excluded.ruolo, sede = excluded.sede;
    delete from private.utenti_categoria where user_id = p_user;
  end if;
end $$;
revoke all on function private.allinea_garage(uuid, boolean, text) from public, anon, authenticated;

drop function if exists public.hub_imposta(uuid, boolean, text[], text, text);
create function public.hub_imposta(p_user uuid, p_approvato boolean, p_apps text[], p_sede text)
returns void language plpgsql security definer set search_path to '' as $$
declare v_apps text[]; v_admin boolean;
begin
  if not public.hub_is_admin() then raise exception 'non autorizzato'; end if;
  if p_user = auth.uid() and not p_approvato then raise exception 'non puoi togliere l''accesso a te stesso'; end if;
  if p_sede is not null and p_sede not in ('BO','EP','PE','RU','SB') then raise exception 'punto vendita non valido'; end if;
  select coalesce(admin, false) into v_admin from private.hub_permessi where user_id = p_user;
  if coalesce(v_admin, false) then p_sede := null; end if; -- gli amministratori vedono sempre tutto
  select coalesce(array_agg(distinct a), '{}') into v_apps from unnest(coalesce(p_apps, '{}')) a where a in ('garage','prenotazioni','giornate','budget');
  if not p_approvato then v_apps := '{}'; end if;
  insert into private.hub_permessi (user_id, approvato, apps, sede, aggiornato) values (p_user, p_approvato, v_apps, p_sede, now())
  on conflict (user_id) do update set approvato = excluded.approvato, apps = excluded.apps, sede = excluded.sede, aggiornato = now();
  perform private.allinea_garage(p_user, 'garage' = any(v_apps), p_sede);
end $$;
revoke all on function public.hub_imposta(uuid, boolean, text[], text) from public, anon;
grant execute on function public.hub_lista(), public.hub_imposta(uuid, boolean, text[], text), public.mio_pv(), public.pv_ok(text) to authenticated;
revoke all on function public.mio_pv(), public.pv_ok(text) from anon;

-- Garage → Utenti (usato dal responsabile) tiene allineata anche la persona
create or replace function public.imposta_ruolo(p_user uuid, p_ruolo text, p_sede text)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  if p_ruolo not in ('admin', 'gestore', 'nessuno', 'famiglia') then raise exception 'ruolo non valido'; end if;
  if p_ruolo = 'gestore' and coalesce(p_sede, '') not in ('BO','EP','PE','RU','SB') then raise exception 'manca il punto vendita'; end if;
  perform private.allinea_garage(p_user, p_ruolo in ('admin', 'gestore'), case when p_ruolo = 'gestore' then p_sede end);
  if p_ruolo in ('admin', 'gestore') then
    insert into private.hub_permessi (user_id, approvato, apps, sede) values (p_user, true, array['garage'], case when p_ruolo = 'gestore' then p_sede end)
    on conflict (user_id) do update set approvato = true, sede = case when private.hub_permessi.admin then null else excluded.sede end,
      apps = (select array_agg(distinct a) from unnest(private.hub_permessi.apps || array['garage']) a), aggiornato = now();
  else
    update private.hub_permessi set apps = array_remove(apps, 'garage'), aggiornato = now() where user_id = p_user;
    if p_ruolo = 'famiglia' then insert into private.utenti_categoria (user_id, categoria) values (p_user, 'famiglia') on conflict do nothing; end if;
  end if;
end $$;

-- Chi si registra con un link d'invito entra già accettato, con Garage e il suo punto vendita
create or replace function private.nuovo_utente() returns trigger
language plpgsql security definer set search_path to '' as $$
declare inv record;
begin
  select * into inv from private.inviti where codice = coalesce(new.raw_user_meta_data->>'invito', '');
  if found then
    insert into public.membri (user_id, ruolo, sede) values (new.id, inv.ruolo, inv.sede) on conflict (user_id) do nothing;
    insert into private.hub_permessi (user_id, approvato, apps, sede) values (new.id, true, array['garage'], case when inv.ruolo = 'gestore' then inv.sede end)
    on conflict (user_id) do nothing;
  end if;
  return new;
end $$;

---------------------------------------------------------------------------
-- NIENTE SOVRASCRITTURE
-- 1) le modifiche mandano solo i campi cambiati, che vengono uniti a quelli già salvati
create or replace function public.aggiorna_campi(p_tab text, p_id uuid, p_patch jsonb)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  if p_tab not in ('moto','interventi','documenti','ricambi','spostamenti','controlli') then raise exception 'tabella non valida'; end if;
  -- i problemi aperti hanno funzioni apposite (check e chiudi_problema)
  execute format('update public.%I set data = data || $1 where id = $2', p_tab)
    using (coalesce(p_patch, '{}'::jsonb) - 'problemi'), p_id;
end $$;

-- 2) magazzino: carico/scarico come differenza, così due scarichi contemporanei non si annullano
create or replace function public.muovi_ricambio(p_id uuid, p_delta numeric)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  update public.ricambi set data = jsonb_set(data, '{quantita}',
    to_jsonb(greatest(0, coalesce((data->>'quantita')::numeric, 0) + coalesce(p_delta, 0)))) where id = p_id;
end $$;

-- 3) chiudere un problema toglie solo quel problema
create or replace function public.chiudi_problema(p_moto uuid, p_pid text)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'non autorizzato'; end if;
  update public.moto set data = jsonb_set(data, '{problemi}',
    coalesce((select jsonb_agg(x) from jsonb_array_elements(coalesce(data->'problemi', '[]')) x where x->>'id' is distinct from p_pid), '[]'))
  where id = p_moto;
end $$;

-- 4) check: ogni check è un record nuovo; sulla moto i problemi si aggiungono e non si cancellano,
--    i km e le date possono solo andare avanti (un check vecchio inviato in ritardo non torna indietro)
create or replace function public.salva_check(p_moto uuid, p_controllo jsonb, p_moto_upd jsonb)
returns void language plpgsql security definer set search_path to '' as $$
declare v_sede text; v_data jsonb; v_prob jsonb; v_nuovi jsonb; n jsonb; i int; trovato boolean; v_km numeric;
begin
  select data->>'sede', data into v_sede, v_data from public.moto where id = p_moto for update;
  if v_data is null then raise exception 'moto non trovata'; end if;
  if not (public.is_admin() or (v_sede is not null and v_sede = public.mia_sede())) then raise exception 'non autorizzato'; end if;
  insert into public.controlli (id, data)
    values (coalesce((p_controllo->>'id')::uuid, gen_random_uuid()), (p_controllo - 'id') || jsonb_build_object('motoId', p_moto::text, 'sede', v_sede))
    on conflict (id) do nothing;

  v_prob := coalesce(v_data->'problemi', '[]'::jsonb);
  v_nuovi := coalesce(p_moto_upd->'nuoviProblemi', p_moto_upd->'problemi', '[]'::jsonb);
  for n in select * from jsonb_array_elements(v_nuovi) loop
    trovato := false;
    for i in 0 .. jsonb_array_length(v_prob) - 1 loop
      if v_prob->i->>'id' = n->>'id' or v_prob->i->>'voce' = n->>'voce' then
        if p_moto_upd ? 'nuoviProblemi' then
          v_prob := jsonb_set(v_prob, array[i::text], (v_prob->i) || jsonb_strip_nulls(jsonb_build_object('nota', nullif(n->>'nota', ''), 'data', n->'data', 'chi', n->'chi', 'controlloId', n->'controlloId')));
        end if;
        trovato := true; exit;
      end if;
    end loop;
    if not trovato then v_prob := v_prob || jsonb_build_array(n); end if;
  end loop;
  v_data := jsonb_set(v_data, '{problemi}', v_prob);

  v_km := nullif(p_moto_upd->>'km', '')::numeric;
  if v_km is not null and v_km >= coalesce(nullif(v_data->>'km', '')::numeric, 0) then v_data := jsonb_set(v_data, '{km}', to_jsonb(v_km)); end if;
  if coalesce(p_moto_upd->>'ultimoCheck', '') > coalesce(v_data->>'ultimoCheck', '') then v_data := jsonb_set(v_data, '{ultimoCheck}', p_moto_upd->'ultimoCheck'); end if;
  if coalesce(p_moto_upd->>'ultimoTagliando', '') <> '' and (coalesce(v_data->>'ultimoTagliando', '') !~ '^\d{4}-\d{2}-\d{2}'
      or p_moto_upd->>'ultimoTagliando' > v_data->>'ultimoTagliando') then v_data := jsonb_set(v_data, '{ultimoTagliando}', p_moto_upd->'ultimoTagliando'); end if;
  if p_moto_upd ? 'aggiornato' then v_data := jsonb_set(v_data, '{aggiornato}', p_moto_upd->'aggiornato'); end if;
  update public.moto set data = v_data where id = p_moto;
end $$;

revoke all on function public.aggiorna_campi(text, uuid, jsonb), public.muovi_ricambio(uuid, numeric), public.chiudi_problema(uuid, text) from public, anon;
grant execute on function public.aggiorna_campi(text, uuid, jsonb), public.muovi_ricambio(uuid, numeric), public.chiudi_problema(uuid, text) to authenticated;
