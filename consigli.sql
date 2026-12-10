-- CONSIGLI DI RIPARAZIONE
-- 1) motore interno: lo storico completo delle riparazioni (senza prezzi per il meccanico)
-- 2) "Chiedi all'AI": la funzione consiglio (Edge Function) usa Claude con la chiave ANTHROPIC_API_KEY
--    salvata nei segreti delle Edge Functions; qui solo il controllo di chi può chiedere e un limite giornaliero.

create or replace function public.officina_storico() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
declare v_admin boolean := public.is_admin();
begin
  if not (public.is_meccanico() or v_admin) then raise exception 'non autorizzato'; end if;
  return coalesce((select jsonb_agg(x) from (
    select jsonb_strip_nulls(jsonb_build_object(
      'motoId', i.data->>'motoId', 'numero', m.data->'numero',
      'modello', concat_ws(' ', m.data->>'marca', m.data->>'modello'),
      'data', i.data->>'data', 'tipo', i.data->>'tipo',
      'testo', concat_ws(' ', i.data->>'tipo', i.data->>'descrizione'),
      'km', i.data->'km', 'ore', i.data->'ore',
      'costo', case when v_admin then i.data->'costo' end,
      'pezzi', (select coalesce(jsonb_agg(jsonb_build_object('nome', p->>'nome', 'codice', p->>'codice', 'qta', p->'qta')), '[]')
                from jsonb_array_elements(coalesce(i.data->'ricambi', '[]')) p))) x
    from public.interventi i left join public.moto m on m.id::text = i.data->>'motoId'
    union all
    select jsonb_build_object('modello', s.data->>'modello', 'testo', concat_ws(' ', s.data->>'problema', s.data->>'lavoro'), 'pezzi', coalesce(s.data->'pezzi', '[]'))
    from public.storico_riparazioni s
  ) t), '[]');
end $$;

-- il meccanico vede anche se un pezzo è usato e da dove arriva (sempre senza prezzi)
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
    'ricambi', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'data', jsonb_strip_nulls(jsonb_build_object('nome', r.data->'nome', 'descrizione', r.data->'descrizione', 'codice', r.data->'codice', 'quantita', r.data->'quantita',
                  'usato', r.data->'usato', 'condizione', r.data->'condizione', 'provenienza', r.data->'provenienza')))
                  order by coalesce(r.data->>'nome', r.data->>'descrizione')) from public.ricambi r), '[]'));
end $$;

-- limite di richieste all'AI (per non avere sorprese sui costi)
create table if not exists private.ai_uso (giorno date primary key, n int not null default 0);
revoke all on private.ai_uso from public, anon, authenticated;

create or replace function public.officina_ai_ok() returns text
language plpgsql volatile security definer set search_path to '' as $$
declare v_n int; v_max int := 60;
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  insert into private.ai_uso (giorno, n) values (current_date, 1)
    on conflict (giorno) do update set n = private.ai_uso.n + 1 returning n into v_n;
  if v_n > v_max then raise exception 'limite giornaliero di % richieste raggiunto', v_max; end if;
  return case when public.is_admin() then 'admin' else 'meccanico' end;
end $$;

create or replace function public.officina_salva_consiglio(p_id uuid, p_testo text) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  update public.officina set data = data || jsonb_build_object('aiConsiglio',
    jsonb_build_object('testo', left(p_testo, 6000), 'data', to_char(now() at time zone 'Europe/Rome', 'YYYY-MM-DD"T"HH24:MI:SS'), 'chi', (select email from auth.users where id = auth.uid())))
  where id = p_id;
end $$;

do $$ declare f text; begin
  foreach f in array array['public.officina_storico()', 'public.officina_dati()', 'public.officina_ai_ok()', 'public.officina_salva_consiglio(uuid, text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
