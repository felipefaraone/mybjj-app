-- ============================================================================
-- 192 ROLLBACK — the three functions back to their exact live texts; drop
-- classes_with_history and the two helpers; drop classes.ends_on LAST
-- ============================================================================
-- Preflight: each body is the 192 text or already the live one:
--   _classes_on_day        347289cbe6def37d4b21a7fd4422f612 <- a7b735b12907b8d2c3fe9684e3c87385
--   _class_challenge_for   29bfef218577731a71157f4cf449cd08 <- 1285d5349dfff5f7c2523eea1e093474
--   class_challenge_save   5338ef2954d6868facd9946b26dff72e <- 1f85b534258796af6a0359e1110a0bd3
-- Owner, ACL, security, volatility, search_path and signature unchanged
-- (checked). Dropping ends_on drops the backfill with it; active is not
-- touched (192 never changed it).
-- public_timetable: CREATE OR REPLACE VIEW cannot drop a column, so the view is
-- DROPPED and created again from the live text (md5 3e2c3a9610478c799d75f767204aefa2), then
-- its owner, options and the exact ACL are restored (checked against a snapshot
-- taken before the drop). It refuses to drop when anything else depends on the
-- view (pg_depend; nothing did on the local stub). Preflight: the view is 192's
-- (6fae4a1a0c4d6a0040875b0dc1bf955e) or already the live one (then it is left alone).
-- ============================================================================

begin;

do $$
declare r record; v text;
begin
  for r in select * from (values ('public._classes_on_day(uuid, date)', '347289cbe6def37d4b21a7fd4422f612', 'a7b735b12907b8d2c3fe9684e3c87385'), ('public._class_challenge_for(uuid, date)', '29bfef218577731a71157f4cf449cd08', '1285d5349dfff5f7c2523eea1e093474'), ('public.class_challenge_save(uuid, text, date)', '5338ef2954d6868facd9946b26dff72e', '1f85b534258796af6a0359e1110a0bd3')) x(sig, live, new) loop
    v := md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure(r.sig)), ''));
    if v = r.live then
      raise notice '192 rollback preflight: % is already the live text', r.sig;
    elsif v <> r.new then
      raise exception '192 rollback preflight: % body md5 is %, neither 192 (%) nor live (%); stop and compare', r.sig, v, r.new, r.live;
    end if;
  end loop;
  v := md5(pg_get_viewdef('public.public_timetable'::regclass));
  if v = '3e2c3a9610478c799d75f767204aefa2' then
    raise notice '192 rollback preflight: public_timetable is already the live view';
  elsif v <> '6fae4a1a0c4d6a0040875b0dc1bf955e' then
    raise exception '192 rollback preflight: public_timetable viewdef md5 is %, neither 192 (6fae4a1a0c4d6a0040875b0dc1bf955e) nor live (3e2c3a9610478c799d75f767204aefa2); stop and compare', v;
  elsif (select count(*) from pg_depend d
           where d.refclassid = 'pg_class'::regclass and d.refobjid = 'public.public_timetable'::regclass
             and d.deptype not in ('i', 'a')
             and not (d.classid = 'pg_rewrite'::regclass
                      and (select rw.ev_class from pg_rewrite rw where rw.oid = d.objid) = 'public.public_timetable'::regclass)) > 0 then
    raise exception '192 rollback preflight: other objects depend on public_timetable; dropping it would drop or break them';
  end if;
end $$;

create temp table acl192r on commit drop as
  select p.oid::regprocedure::text as sig, p.proowner, p.proacl::text as acl, p.prosecdef, p.provolatile,
         p.proconfig::text as cfg, p.prolang, p.proisstrict, p.proleakproof, p.proparallel, p.proretset,
         pg_get_function_result(p.oid) as res, pg_get_function_identity_arguments(p.oid) as args
    from pg_proc p
   where p.oid in (to_regprocedure('public._classes_on_day(uuid, date)'), to_regprocedure('public._class_challenge_for(uuid, date)'), to_regprocedure('public.class_challenge_save(uuid, text, date)'));

CREATE OR REPLACE FUNCTION public._classes_on_day(p_unit uuid, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_exc jsonb := '[]'::jsonb;
  v_c   jsonb;
begin
  -- 158's query (from _tv_payload), unchanged, plus two keys at the end of each
  -- row: legacy (the id the app's class-instance key and doCI's class_legacy_id
  -- use: classes.legacy_id, else the class id; a one-off's
  -- "<date>_<HH:MM>_oneoff_<exception id>") and ex_id (a one-off's exception).
  -- uniform / level / class_exceptions live outside the repo's migrations: read
  -- defensively.
  if to_regclass('public.class_exceptions') is not null then
    execute 'select coalesce(jsonb_agg(to_jsonb(e)), ''[]''::jsonb) from public.class_exceptions e
              where e.unit_id = $1 and e.exception_date = $2'
       into v_exc using p_unit, p_day;
  end if;
  select coalesce(jsonb_agg(to_jsonb(q)), '[]'::jsonb) into v_c from (
    select k.id as class_id, k.time as t, coalesce(k.duration_minutes, 60) as dur,
           nullif(to_jsonb(k) ->> 'uniform', '') as uni, nullif(to_jsonb(k) ->> 'level', '') as lvl,
           k.type::text as typ, coalesce(nullif(k.audience, ''), 'Adults') as aud,
           coalesce(nullif(to_jsonb(k) ->> 'legacy_id', ''), k.id::text) as legacy, null::text as ex_id
      from public.classes k
     where k.unit_id = p_unit
       and k.day_of_week = extract(dow from p_day)::integer
       and k.active is not false
       and not exists (select 1 from jsonb_array_elements(v_exc) x where x ->> 'kind' = 'closed')
       and not exists (select 1 from jsonb_array_elements(v_exc) x
                        where x ->> 'kind' = 'cancelled' and x ->> 'class_id' = k.id::text)
    union all
    select null, (x ->> 'oneoff_time')::time, coalesce((x ->> 'oneoff_duration_minutes')::integer, 60),
           nullif(x ->> 'oneoff_uniform', ''), nullif(x ->> 'oneoff_level', ''), null,
           coalesce(nullif(x ->> 'oneoff_audience', ''), 'Adults'),
           to_char(p_day, 'YYYY-MM-DD') || '_' || to_char((x ->> 'oneoff_time')::time, 'HH24:MI') || '_oneoff_' || (x ->> 'id'),
           x ->> 'id'
      from jsonb_array_elements(v_exc) x
     where x ->> 'kind' = 'oneoff' and nullif(x ->> 'oneoff_time', '') is not null
  ) q;
  return v_c;
end;
$function$
;

CREATE OR REPLACE FUNCTION public._class_challenge_for(p_class uuid, p_date date)
 RETURNS TABLE(id uuid, text text, points numeric, competition_id uuid, kind text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with k as (
    select c.id, c.unit_id from public.classes c
     where c.id = p_class and c.active is not false
       and c.day_of_week = extract(dow from p_date)::integer
  ), ev as (
    -- the active event covering the date in the class's unit (competition_for_date's
    -- choice: latest start), only with class_challenge enabled and points > 0
    select e.id, r.points
      from k
      join public.competitions e on e.kind = 'event' and e.status = 'active'
                                and p_date between e.starts_on and e.ends_on
      join public.competition_rules r on r.competition_id = e.id and r.rule_key = 'class_challenge'
                                     and r.enabled and r.points > 0
     where exists (select 1 from public.competition_divisions d where d.competition_id = e.id and d.unit_id = k.unit_id)
     order by e.starts_on desc, e.created_at desc
     limit 1
  )
  select x.id, x.text, ev.points, x.competition_id, x.kind
    from ev
    cross join lateral (
      select cc.id, cc.text, cc.competition_id, case when cc.on_date is null then 'weekly' else 'date' end as kind
        from public.class_challenges cc
       where cc.class_id = p_class
         and ((cc.on_date = p_date and cc.competition_id = ev.id) or (cc.on_date is null and cc.competition_id = ev.id))
       order by cc.on_date is null, cc.updated_at desc
       limit 1) x
$function$
;

CREATE OR REPLACE FUNCTION public.class_challenge_save(p_class uuid, p_text text, p_date date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_text  text := btrim(coalesce(p_text, ''));
  v_unit  uuid;
  v_dow   integer;
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  v_comp  uuid;
  v_id    uuid;
begin
  -- competition_award_add's rule for class_challenge (staff or admin)
  if not public._competition_award_allowed('class_challenge') then
    raise exception 'not allowed' using errcode = 'insufficient_privilege';
  end if;
  if char_length(v_text) not between 3 and 120 then
    raise exception 'the challenge needs 3 to 120 characters' using errcode = 'invalid_parameter_value';
  end if;
  select c.unit_id, c.day_of_week into v_unit, v_dow from public.classes c where c.id = p_class and c.active is not false;
  if not found then
    raise exception 'class % not found', p_class using errcode = 'no_data_found';
  end if;

  if p_date is null then
    -- weekly: the active event running today in the class's unit, else the next
    -- one that has not started; class_challenge enabled with points
    select e.id into v_comp
      from public.competitions e
      join public.competition_rules r on r.competition_id = e.id and r.rule_key = 'class_challenge'
                                     and r.enabled and r.points > 0
     where e.kind = 'event' and e.status = 'active' and e.ends_on >= v_today
       and exists (select 1 from public.competition_divisions d where d.competition_id = e.id and d.unit_id = v_unit)
     order by (e.starts_on <= v_today) desc,                                 -- running first
              case when e.starts_on <= v_today then e.starts_on end desc,   -- the latest running one
              e.starts_on, e.created_at desc                                 -- else the next to start
     limit 1;
    if v_comp is null then
      raise exception 'no challenge with class challenges in this unit' using errcode = 'check_violation';
    end if;
    insert into public.class_challenges as cc (class_id, competition_id, on_date, text, created_by)
    values (p_class, v_comp, null, v_text, auth.uid())
    on conflict (class_id, competition_id) where on_date is null
      do update set text = excluded.text, updated_at = now()
    returning cc.id into v_id;
  else
    if v_dow <> extract(dow from p_date)::integer then
      raise exception 'the class does not run on %', p_date using errcode = 'invalid_parameter_value';
    end if;
    select e.id into v_comp
      from public.competitions e
      join public.competition_rules r on r.competition_id = e.id and r.rule_key = 'class_challenge'
                                     and r.enabled and r.points > 0
     where e.kind = 'event' and e.status = 'active' and p_date between e.starts_on and e.ends_on
       and exists (select 1 from public.competition_divisions d where d.competition_id = e.id and d.unit_id = v_unit)
     order by e.starts_on desc, e.created_at desc
     limit 1;
    if v_comp is null then
      raise exception 'no challenge with class challenges on %', p_date using errcode = 'check_violation';
    end if;
    insert into public.class_challenges as cc (class_id, competition_id, on_date, text, created_by)
    values (p_class, v_comp, p_date, v_text, auth.uid())
    on conflict (class_id, on_date) where on_date is not null
      do update set text = excluded.text, competition_id = excluded.competition_id, updated_at = now()
    returning cc.id into v_id;
  end if;
  return v_id;
end;
$function$
;

-- public_timetable back to the live text (drop + create: a column goes)
create temp table view192r on commit drop as
  select c.relowner, c.relacl::text as acl, c.reloptions as opts, obj_description(c.oid, 'pg_class') as cmt,
         md5(pg_get_viewdef('public.public_timetable'::regclass)) = '6fae4a1a0c4d6a0040875b0dc1bf955e' as is192
    from pg_class c where c.oid = 'public.public_timetable'::regclass;

do $$
declare s record;
begin
  select * into s from view192r;
  if not s.is192 then
    return;                                  -- already the live view: leave it alone
  end if;
  drop view public.public_timetable;
  execute $v$create view public.public_timetable as
 SELECT c.unit_id,
    u.name AS unit_name,
    c.day_of_week,
        CASE c.day_of_week
            WHEN 0 THEN 'Sunday'::text
            WHEN 1 THEN 'Monday'::text
            WHEN 2 THEN 'Tuesday'::text
            WHEN 3 THEN 'Wednesday'::text
            WHEN 4 THEN 'Thursday'::text
            WHEN 5 THEN 'Friday'::text
            WHEN 6 THEN 'Saturday'::text
            ELSE NULL::text
        END AS day_name,
    to_char((c."time")::interval, 'HH12:MI AM'::text) AS start_time,
    c."time" AS start_time_raw,
    c.duration_minutes,
    c.audience,
    c.type AS type_code,
        CASE
            WHEN (c.uniform IS NULL) THEN
            CASE lower(c.type)
                WHEN 'nogi'::text THEN 'No-Gi'::text
                WHEN 'gi'::text THEN 'Gi'::text
                WHEN 'alev'::text THEN 'All Levels'::text
                WHEN 'beg'::text THEN 'Beginners'::text
                WHEN 'adv'::text THEN 'Advanced'::text
                WHEN 'fund'::text THEN 'Fundamentals'::text
                WHEN 'mma'::text THEN 'MMA'::text
                WHEN 'jmma'::text THEN 'Junior MMA'::text
                WHEN 'jun'::text THEN 'Juniors'::text
                WHEN 'mini'::text THEN 'Mini Champs'::text
                WHEN 'omat'::text THEN 'Open Mat'::text
                ELSE initcap(c.type)
            END
            WHEN (c.uniform = 'Mixed'::text) THEN COALESCE(c.level, 'Open Mat'::text)
            WHEN ((c.level IS NULL) OR (c.level = c.uniform)) THEN c.uniform
            ELSE ((c.uniform || ' · '::text) || c.level)
        END AS type_label,
    c.id AS class_id,
    c.uniform,
    c.level
   FROM (classes c
     JOIN units u ON ((u.id = c.unit_id)))
  WHERE (c.active IS TRUE)
  ORDER BY c.day_of_week, c."time"$v$;
  execute format('alter view public.public_timetable owner to %I', pg_get_userbyid(s.relowner));
  if s.opts is not null then
    execute format('alter view public.public_timetable set (%s)', array_to_string(s.opts, ', '));
  end if;
  if s.cmt is not null then
    execute format('comment on view public.public_timetable is %L', s.cmt);
  end if;
  -- the live ACL, in its order: {postgres=arwdDxtm/postgres,authenticated=arwdDxtm/postgres,service_role=arwdDxtm/postgres,anon=r/postgres}
  revoke all on public.public_timetable from public, anon, authenticated, service_role;
  grant all on public.public_timetable to authenticated;
  grant all on public.public_timetable to service_role;
  grant select on public.public_timetable to anon;
  if (select relacl::text from pg_class where oid = 'public.public_timetable'::regclass) is distinct from s.acl then
    raise exception '192 rollback: public_timetable ACL is %, not % as before the drop',
      (select relacl::text from pg_class where oid = 'public.public_timetable'::regclass), s.acl;
  end if;
end $$;

drop function if exists public.classes_with_history(uuid);
drop function if exists public._class_next_on(public.classes, date);
drop function if exists public._class_runs_on(public.classes, date);
alter table public.classes drop column if exists ends_on;

do $$
declare r record; v text;
begin
  for r in select * from (values ('public._classes_on_day(uuid, date)', '347289cbe6def37d4b21a7fd4422f612'), ('public._class_challenge_for(uuid, date)', '29bfef218577731a71157f4cf449cd08'), ('public.class_challenge_save(uuid, text, date)', '5338ef2954d6868facd9946b26dff72e')) x(sig, want) loop
    v := md5((select prosrc from pg_proc where oid = to_regprocedure(r.sig)));
    if v is distinct from r.want then
      raise exception '192 rollback: % body md5 is %, not %', r.sig, v, r.want;
    end if;
  end loop;
  if (select count(*) from acl192r) <> 3 or exists (
      select 1 from acl192r a
       where not exists (select 1 from pg_proc p
                          where p.oid = to_regprocedure(a.sig)
                            and p.proowner = a.proowner and p.proacl::text is not distinct from a.acl
                            and p.prosecdef = a.prosecdef and p.provolatile = a.provolatile
                            and p.proconfig::text is not distinct from a.cfg
                            and p.prolang = a.prolang and p.proisstrict = a.proisstrict
                            and p.proleakproof = a.proleakproof and p.proparallel = a.proparallel
                            and p.proretset = a.proretset
                            and pg_get_function_result(p.oid) = a.res
                            and pg_get_function_identity_arguments(p.oid) = a.args)) then
    raise exception '192 rollback: owner, grants, security, volatility, search_path, language or signature of a function changed';
  end if;
  raise notice '192 rollback: _classes_on_day %, _class_challenge_for %, class_challenge_save %; owner / ACL / security / volatility / search_path / signature unchanged',
    md5((select prosrc from pg_proc where oid = to_regprocedure('public._classes_on_day(uuid, date)'))),
    md5((select prosrc from pg_proc where oid = to_regprocedure('public._class_challenge_for(uuid, date)'))),
    md5((select prosrc from pg_proc where oid = to_regprocedure('public.class_challenge_save(uuid, text, date)')));
end $$;

do $$
begin
  if md5(pg_get_viewdef('public.public_timetable'::regclass)) is distinct from '3e2c3a9610478c799d75f767204aefa2' then
    raise exception '192 rollback: public_timetable viewdef md5 is %, not the live 3e2c3a9610478c799d75f767204aefa2', md5(pg_get_viewdef('public.public_timetable'::regclass));
  end if;
  if (select string_agg(attname || ' ' || format_type(atttypid, atttypmod), ', ' order by attnum) from pg_attribute where attrelid = 'public.public_timetable'::regclass and attnum > 0 and not attisdropped) is distinct from 'unit_id uuid, unit_name text, day_of_week smallint, day_name text, start_time text, start_time_raw time without time zone, duration_minutes integer, audience text, type_code text, type_label text, class_id uuid, uniform text, level text' then
    raise exception '192 rollback: public_timetable columns are %', (select string_agg(attname || ' ' || format_type(atttypid, atttypmod), ', ' order by attnum) from pg_attribute where attrelid = 'public.public_timetable'::regclass and attnum > 0 and not attisdropped);
  end if;
  if (select relacl::text from pg_class where oid = 'public.public_timetable'::regclass) is distinct from '{postgres=arwdDxtm/postgres,authenticated=arwdDxtm/postgres,service_role=arwdDxtm/postgres,anon=r/postgres}' then
    raise exception '192 rollback: public_timetable ACL is %', (select relacl::text from pg_class where oid = 'public.public_timetable'::regclass);
  end if;
  raise notice '192 rollback: public_timetable viewdef md5 %, 13 columns, ACL %', md5(pg_get_viewdef('public.public_timetable'::regclass)),
    (select relacl::text from pg_class where oid = 'public.public_timetable'::regclass);
end $$;

commit;
