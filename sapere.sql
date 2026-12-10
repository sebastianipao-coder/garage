-- SAPERE DELL'OFFICINA: cosa legge l'AI oltre allo storico
-- 1) causa trovata: il meccanico la scrive quando segna la moto Pronta, finisce nell'intervento
-- 2) trucchi e schede tecniche (tabella conoscenze): li scrivono admin e meccanico
-- 3) manuali PDF: il testo di ogni pagina, con ricerca a parole per passare all'AI solo le pagine utili

-- 1) causa trovata
create or replace function public.officina_causa(p_id uuid, p_causa text)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  if coalesce(trim(p_causa), '') = '' then return; end if;
  update public.officina set data = data || jsonb_build_object('causa', jsonb_build_object('testo', left(trim(p_causa), 1000), 'data', private.adesso(), 'chi', private.chi()))
  where id = p_id and data->>'stato' not in ('chiusa', 'annullata');
end $$;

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
  v_desc := concat_ws(' · ', nullif(v_desc, ''), nullif(v->>'nota', ''), case when coalesce(v->'causa'->>'testo', '') <> '' then 'Causa: ' || (v->'causa'->>'testo') end, nullif(v->>'noteMeccanico', ''));
  insert into public.interventi (id, data) values (v_int, jsonb_strip_nulls(jsonb_build_object(
    'motoId', v->>'motoId', 'data', private.oggi(), 'tipo', 'Officina', 'descrizione', v_desc, 'causa', v->'causa'->>'testo', 'ricambi', v_ric,
    'ore', (v->>'ore')::numeric, 'costoOrario', v_corario, 'costoOre', nullif(v_core, 0), 'costo', round(v_cric + v_core, 2),
    'km', v_moto->'km', 'officina', 'Officina interna', 'lavoroId', p_id::text, 'creato', private.adesso())));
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

-- 2) trucchi e schede tecniche
create table if not exists public.conoscenze (id uuid primary key default gen_random_uuid(), data jsonb not null default '{}', created_at timestamptz not null default now());
alter table public.conoscenze enable row level security;
drop policy if exists garage_admin on public.conoscenze;
create policy garage_admin on public.conoscenze for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.conoscenze to authenticated;

create or replace function public.conoscenze_lista() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'data', c.data) order by c.created_at) from public.conoscenze c), '[]');
end $$;

create or replace function public.conoscenze_salva(p_id uuid, p_data jsonb) returns uuid
language plpgsql security definer set search_path to '' as $$
declare v_id uuid := coalesce(p_id, gen_random_uuid()); v jsonb;
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  if coalesce(trim(p_data->>'testo'), '') = '' then raise exception 'scrivi il trucco'; end if;
  v := jsonb_strip_nulls(jsonb_build_object('testo', left(p_data->>'testo', 4000), 'titolo', left(p_data->>'titolo', 160), 'modello', left(p_data->>'modello', 80),
         'categoria', left(p_data->>'categoria', 60), 'tipo', case when p_data->>'tipo' = 'scheda' then 'scheda' else 'trucco' end, 'fonte', left(p_data->>'fonte', 400)));
  insert into public.conoscenze (id, data) values (v_id, v || jsonb_build_object('chi', private.chi(), 'creato', private.adesso()))
    on conflict (id) do update set data = public.conoscenze.data || v || jsonb_build_object('aggiornato', private.adesso(), 'aggiornatoDa', private.chi());
  return v_id;
end $$;

create or replace function public.conoscenze_elimina(p_id uuid) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  delete from public.conoscenze where id = p_id;
end $$;

-- 3) manuali
create table if not exists public.manuali (id uuid primary key default gen_random_uuid(), data jsonb not null default '{}', created_at timestamptz not null default now());
create table if not exists public.manuali_pagine (
  id bigserial primary key,
  manuale uuid not null references public.manuali(id) on delete cascade,
  pagina int not null,
  testo text not null,
  tsv tsvector generated always as (to_tsvector('simple', testo)) stored
);
create index if not exists manuali_pagine_tsv on public.manuali_pagine using gin (tsv);
create index if not exists manuali_pagine_man on public.manuali_pagine (manuale, pagina);
alter table public.manuali enable row level security;
alter table public.manuali_pagine enable row level security;
drop policy if exists garage_admin on public.manuali;
create policy garage_admin on public.manuali for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists garage_admin on public.manuali_pagine;
create policy garage_admin on public.manuali_pagine for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.manuali, public.manuali_pagine to authenticated;
grant usage on sequence public.manuali_pagine_id_seq to authenticated;

-- l'elenco dei manuali (anche per il meccanico, senza il testo)
create or replace function public.manuali_lista() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'data', m.data) order by m.created_at desc) from public.manuali m), '[]');
end $$;

-- le pagine più utili per un problema: parole (anche iniziali) in OR, il modello giusto conta di più
create or replace function public.manuali_cerca(p_parole text[], p_modello text default null, p_max int default 6)
returns table(titolo text, modello text, pagina int, testo text, rank real)
language plpgsql stable security definer set search_path to '' as $$
declare q tsquery; v_q text;
begin
  if not (public.is_meccanico() or public.is_admin()) then raise exception 'non autorizzato'; end if;
  select string_agg(w || ':*', ' | ') into v_q
    from (select distinct regexp_replace(lower(x), '[^a-z0-9]', '', 'g') w from unnest(coalesce(p_parole, '{}')) x) t where length(w) >= 3;
  if v_q is null then return; end if;
  q := to_tsquery('simple', v_q);
  return query
    select m.data->>'titolo', m.data->>'modello', p.pagina, left(p.testo, 2500),
      (ts_rank(p.tsv, q) * case when p_modello is not null and coalesce(m.data->>'modello', '') <> '' and lower(p_modello) like '%' || lower(m.data->>'modello') || '%' then 2 else 1 end)::real as r
    from public.manuali_pagine p join public.manuali m on m.id = p.manuale
    where p.tsv @@ q
    order by r desc limit least(greatest(coalesce(p_max, 6), 1), 10);
end $$;

-- file PDF dei manuali: li carica e li apre solo chi gestisce il garage (admin)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('manuali', 'manuali', false, 52428800, array['application/pdf'])
on conflict (id) do nothing;
drop policy if exists manuali_admin on storage.objects;
create policy manuali_admin on storage.objects for all to authenticated
  using (bucket_id = 'manuali' and public.is_admin()) with check (bucket_id = 'manuali' and public.is_admin());

do $$ declare f text; begin
  foreach f in array array['public.officina_causa(uuid, text)', 'public.officina_chiudi(uuid)', 'public.conoscenze_lista()', 'public.conoscenze_salva(uuid, jsonb)',
    'public.conoscenze_elimina(uuid)', 'public.manuali_lista()', 'public.manuali_cerca(text[], text, int)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
