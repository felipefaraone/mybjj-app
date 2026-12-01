-- ============================================================================
-- 192 — Class end dates, Phase A (database only)
-- ============================================================================
--
-- WHY (John, head instructor, 1 Dec 2026)
-- Camperdown's 11am Beginner class (Mon / Wed / Fri) stopped. A class with
-- attendance cannot be deleted (attendance, belt counts and Cup points hang on
-- it), so on 1 Dec the three rows were switched off (classes.active = false;
-- backup public._bak_classes_cd_beginner_20261201). active = false also hides
-- the PAST sessions, so late attendance (Camperdown enters it up to 3 days
-- later) cannot be entered. A class needs a last day instead: shown up to it,
-- gone after it. This also covers "this class stops from January".
--
-- WHAT
--   1. public.classes.ends_on date, nullable: the LAST day the class runs,
--      inclusive. null = no end. active stays as it is ("hidden everywhere").
--   2. One rule for "the class runs on day d":
--        public._class_runs_on(k public.classes, d date) -> boolean
--          active is not false, weekday = day_of_week, and (ends_on is null or d <= ends_on)
--        public._class_next_on(k public.classes, p_from date) -> date
--          its next session on or after p_from, built on _class_runs_on; null = none left
--      Pure SQL on their arguments (no table read): IMMUTABLE, SECURITY INVOKER,
--      no SET clause so the planner inlines them (a SET clause prevents that;
--      the bodies name nothing but their arguments and public.-qualified
--      _class_runs_on). EXECUTE granted to anon and authenticated: anon reads
--      public_timetable, which will call _class_next_on (see NOT HERE).
--   3. The readers switch to it (each body otherwise byte-for-byte the live text):
--        _classes_on_day       weekday + active filter -> _class_runs_on(k, p_day).
--                              Every caller follows: _classes_in_window, _checkin,
--                              checkin_preview / checkin_arrive, _tv_payload,
--                              class_challenges_for_range.
--        _class_challenge_for  weekday + active filter -> _class_runs_on(c, p_date).
--        class_challenge_save  a dated challenge needs _class_runs_on(c, p_date)
--                              (weekday and ends_on; same message as before); a
--                              weekly one needs a session left from Sydney today
--                              (_class_next_on), else 'class % has no session left'.
--                              The "class not found" lookup (active is not false)
--                              is unchanged.
--   4. public.classes_with_history(p_unit uuid) returns setof uuid: the unit's
--      classes with any attendance, trial booking or trial session (the rows
--      that block a delete). The app offers Delete only for the others.
--      Allowed: is_admin(), or is_staff() and p_unit = current_unit() (the
--      classes_write policy); anyone else: 'not allowed'. SECURITY DEFINER,
--      STABLE, search_path public; EXECUTE revoked from public and anon,
--      granted to authenticated. trial_sessions is a live table the repo does
--      not rebuild: it is read only when it exists with a class_id column.
--   5. Backfill: ends_on = 2026-11-30 on the three Camperdown 11am Beginner
--      rows; aborts unless exactly those 3 rows are updated. active is NOT
--      touched: the live app does not read ends_on, so an active row with an
--      ends_on would show on every future Mon / Wed / Fri. active goes back to
--      true in a later step, once the app that reads ends_on is live.
--
--   6. public.public_timetable (trial.html, the WordPress embed): the live
--      definition (pg_get_viewdef md5 3e2c3a96..., read 1 Dec on 17.6) with two
--      changes only: WHERE also needs a session left from Sydney today
--      (_class_next_on(c, Sydney today) is not null), and ends_on is appended as
--      the LAST column. Every other column, expression, alias and the order are
--      the live text's; owner, ACL and options unchanged (checked). The view
--      runs as its owner, so anon reads it as before; anon calls _class_next_on
--      (a function in a view is called with the caller's rights), hence its grant.
--
-- Preflight: function body md5 is the live text or already this 192 text:
--   _classes_on_day        347289cbe6def37d4b21a7fd4422f612 -> a7b735b12907b8d2c3fe9684e3c87385
--   _class_challenge_for   29bfef218577731a71157f4cf449cd08 -> 1285d5349dfff5f7c2523eea1e093474
--   class_challenge_save   5338ef2954d6868facd9946b26dff72e -> 1f85b534258796af6a0359e1110a0bd3
--   public_timetable   3e2c3a9610478c799d75f767204aefa2 -> 6fae4a1a0c4d6a0040875b0dc1bf955e (pg_get_viewdef)
--   ends_on, if present, is a date; the three backfill ids all exist.
-- After: the md5s on the right; public_timetable's columns = the 13 live ones + ends_on; owner, ACL, SECURITY DEFINER, volatility,
--   search_path, language and signature of each unchanged (checked).
-- Re-running it changes nothing.
--
-- Rollback: 192_class_end_date_rollback.sql. Checks: 192_class_end_date_verify.sql.
-- ============================================================================

begin;

do $$
declare r record; v text;
begin
  for r in select * from (values ('public._classes_on_day(uuid, date)', '347289cbe6def37d4b21a7fd4422f612', 'a7b735b12907b8d2c3fe9684e3c87385'), ('public._class_challenge_for(uuid, date)', '29bfef218577731a71157f4cf449cd08', '1285d5349dfff5f7c2523eea1e093474'), ('public.class_challenge_save(uuid, text, date)', '5338ef2954d6868facd9946b26dff72e', '1f85b534258796af6a0359e1110a0bd3')) x(sig, live, new) loop
    v := md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure(r.sig)), ''));
    if v = r.new then
      raise notice '192 preflight: % is already the 192 text', r.sig;
    elsif v <> r.live then
      raise exception '192 preflight: % body md5 is %, not the live % (nor 192''s %); stop and compare', r.sig, v, r.live, r.new;
    end if;
  end loop;
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'classes' and column_name = 'ends_on' and data_type <> 'date') then
    raise exception '192 preflight: classes.ends_on exists and is not a date';
  end if;
  if (select count(*) from public.classes where id in ('fb78364d-0de4-4550-abaf-6b51cbccb611', '3b49597d-c678-4341-8875-2eef6057ef8d', 'eec92fbf-0ce5-45ae-b5af-d031f77ea296')) <> 3 then
    raise exception '192 preflight: the three Camperdown 11am Beginner classes are not all there';
  end if;
  v := md5(pg_get_viewdef('public.public_timetable'::regclass));
  if v = '6fae4a1a0c4d6a0040875b0dc1bf955e' then
    raise notice '192 preflight: public_timetable is already the 192 view';
  elsif v <> '3e2c3a9610478c799d75f767204aefa2' then
    raise exception '192 preflight: public_timetable viewdef md5 is %, not the live 3e2c3a9610478c799d75f767204aefa2 (nor 192''s 6fae4a1a0c4d6a0040875b0dc1bf955e); stop and compare', v;
  end if;
end $$;

create temp table acl192 on commit drop as
  select p.oid::regprocedure::text as sig, p.proowner, p.proacl::text as acl, p.prosecdef, p.provolatile,
         p.proconfig::text as cfg, p.prolang, p.proisstrict, p.proleakproof, p.proparallel, p.proretset,
         pg_get_function_result(p.oid) as res, pg_get_function_identity_arguments(p.oid) as args
    from pg_proc p
   where p.oid in (to_regprocedure('public._classes_on_day(uuid, date)'), to_regprocedure('public._class_challenge_for(uuid, date)'), to_regprocedure('public.class_challenge_save(uuid, text, date)'));

-- 1. the column
alter table public.classes add column if not exists ends_on date;
comment on column public.classes.ends_on is
  'Last day the class runs, inclusive; null = no end. Shown on and before it (late attendance), gone after it. 192.';

-- 2. the rule
create or replace function public._class_runs_on(k public.classes, d date)
returns boolean
language sql
immutable
as $$
  -- 192: THE rule for "class k runs on day d". d is a calendar date (callers
  -- pass the Sydney date). Not hidden, on its weekday, not after its last day.
  select k.active is not false
     and k.day_of_week = extract(dow from d)::integer
     and (k.ends_on is null or d <= k.ends_on)
$$;

create or replace function public._class_next_on(k public.classes, p_from date)
returns date
language sql
immutable
as $$
  -- 192: the first day on or after p_from with a session of k (the first day
  -- on its weekday, if _class_runs_on holds there); null = no session left.
  select case when public._class_runs_on(k, n.d) then n.d end
    from (select p_from + ((k.day_of_week - extract(dow from p_from)::integer + 7) % 7) as d) n
$$;

grant execute on function public._class_runs_on(public.classes, date) to anon, authenticated;
grant execute on function public._class_next_on(public.classes, date) to anon, authenticated;

-- 3. the readers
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
       and public._class_runs_on(k, p_day)                       -- 192: weekday, active, ends_on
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
     where c.id = p_class
       and public._class_runs_on(c, p_date)                      -- 192: weekday, active, ends_on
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
  v_next  date;      -- 192: the class's next session from today (null: none left)
  v_runs  boolean;   -- 192: the class runs on p_date
begin
  -- competition_award_add's rule for class_challenge (staff or admin)
  if not public._competition_award_allowed('class_challenge') then
    raise exception 'not allowed' using errcode = 'insufficient_privilege';
  end if;
  if char_length(v_text) not between 3 and 120 then
    raise exception 'the challenge needs 3 to 120 characters' using errcode = 'invalid_parameter_value';
  end if;
  select c.unit_id, c.day_of_week, public._class_next_on(c, v_today), public._class_runs_on(c, p_date)
    into v_unit, v_dow, v_next, v_runs
    from public.classes c where c.id = p_class and c.active is not false;
  if not found then
    raise exception 'class % not found', p_class using errcode = 'no_data_found';
  end if;

  if p_date is null then
    if v_next is null then                                         -- 192: ended, nothing left to challenge
      raise exception 'class % has no session left', p_class using errcode = 'check_violation';
    end if;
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
    if not coalesce(v_runs, false) then                             -- 192: weekday and ends_on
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

-- 4. which classes have history (Delete only for the others)
create or replace function public.classes_with_history(p_unit uuid)
returns setof uuid
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_ts boolean;
begin
  -- the classes_write policy's rule
  if not (coalesce(public.is_admin(), false)
          or (coalesce(public.is_staff(), false) and p_unit = public.current_unit())) then
    raise exception 'not allowed' using errcode = 'insufficient_privilege';
  end if;
  -- trial_sessions lives outside the repo's migrations: read only if it has class_id
  v_ts := exists (select 1 from information_schema.columns
                   where table_schema = 'public' and table_name = 'trial_sessions' and column_name = 'class_id');
  return query
    select c.id from public.classes c
     where c.unit_id = p_unit
       and (exists (select 1 from public.attendance a where a.class_id = c.id)
            or exists (select 1 from public.trial_bookings b where b.class_id = c.id));
  if v_ts then
    return query execute
      'select c.id from public.classes c
        where c.unit_id = $1
          and not exists (select 1 from public.attendance a where a.class_id = c.id)
          and not exists (select 1 from public.trial_bookings b where b.class_id = c.id)
          and exists (select 1 from public.trial_sessions s where s.class_id = c.id)'
      using p_unit;
  end if;
end;
$$;

revoke all on function public.classes_with_history(uuid) from public, anon;
grant execute on function public.classes_with_history(uuid) to authenticated;

-- 5. backfill: the three Camperdown 11am Beginner rows end on Mon 30 Nov (active untouched)
do $$
declare n integer;
begin
  update public.classes set ends_on = date '2026-11-30'
   where id in ('fb78364d-0de4-4550-abaf-6b51cbccb611', '3b49597d-c678-4341-8875-2eef6057ef8d', 'eec92fbf-0ce5-45ae-b5af-d031f77ea296');
  get diagnostics n = row_count;
  if n <> 3 then
    raise exception '192 backfill: % rows updated, not 3', n;
  end if;
  raise notice '192 backfill: ends_on 2026-11-30 on % rows; active: %', n,
    (select string_agg(id::text || '=' || coalesce(active::text, 'null'), ', ' order by day_of_week)
       from public.classes where id in ('fb78364d-0de4-4550-abaf-6b51cbccb611', '3b49597d-c678-4341-8875-2eef6057ef8d', 'eec92fbf-0ce5-45ae-b5af-d031f77ea296'));
end $$;

-- 6. public_timetable: the live text, plus the session-left filter and ends_on last
create temp table view192 on commit drop as
  select c.relowner, c.relacl::text as acl, c.reloptions::text as opts from pg_class c where c.oid = 'public.public_timetable'::regclass;

create or replace view public.public_timetable as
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
    c.level,
    c.ends_on
   FROM (classes c
     JOIN units u ON ((u.id = c.unit_id)))
  WHERE (c.active IS TRUE) AND (public._class_next_on(c, (now() AT TIME ZONE 'Australia/Sydney'::text)::date) IS NOT NULL)
  ORDER BY c.day_of_week, c."time";

do $$
declare r record; v text;
begin
  for r in select * from (values ('public._classes_on_day(uuid, date)', 'a7b735b12907b8d2c3fe9684e3c87385'), ('public._class_challenge_for(uuid, date)', '1285d5349dfff5f7c2523eea1e093474'), ('public.class_challenge_save(uuid, text, date)', '1f85b534258796af6a0359e1110a0bd3')) x(sig, want) loop
    v := md5((select prosrc from pg_proc where oid = to_regprocedure(r.sig)));
    if v is distinct from r.want then
      raise exception '192: % body md5 is %, not %', r.sig, v, r.want;
    end if;
  end loop;
  if (select count(*) from acl192) <> 3 or exists (
      select 1 from acl192 a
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
    raise exception '192: owner, grants, security, volatility, search_path, language or signature of a function changed';
  end if;
  raise notice '192: _classes_on_day %, _class_challenge_for %, class_challenge_save %; owner / ACL / security / volatility / search_path / signature unchanged',
    md5((select prosrc from pg_proc where oid = to_regprocedure('public._classes_on_day(uuid, date)'))),
    md5((select prosrc from pg_proc where oid = to_regprocedure('public._class_challenge_for(uuid, date)'))),
    md5((select prosrc from pg_proc where oid = to_regprocedure('public.class_challenge_save(uuid, text, date)')));
end $$;

do $$
begin
  if md5(pg_get_viewdef('public.public_timetable'::regclass)) is distinct from '6fae4a1a0c4d6a0040875b0dc1bf955e' then
    raise exception '192: public_timetable viewdef md5 is %, not 6fae4a1a0c4d6a0040875b0dc1bf955e', md5(pg_get_viewdef('public.public_timetable'::regclass));
  end if;
  if (select string_agg(attname || ' ' || format_type(atttypid, atttypmod), ', ' order by attnum) from pg_attribute where attrelid = 'public.public_timetable'::regclass and attnum > 0 and not attisdropped) is distinct from 'unit_id uuid, unit_name text, day_of_week smallint, day_name text, start_time text, start_time_raw time without time zone, duration_minutes integer, audience text, type_code text, type_label text, class_id uuid, uniform text, level text, ends_on date' then
    raise exception '192: public_timetable columns are %', (select string_agg(attname || ' ' || format_type(atttypid, atttypmod), ', ' order by attnum) from pg_attribute where attrelid = 'public.public_timetable'::regclass and attnum > 0 and not attisdropped);
  end if;
  if not exists (select 1 from pg_class c, view192 s where c.oid = 'public.public_timetable'::regclass
                  and c.relowner = s.relowner and c.relacl::text is not distinct from s.acl
                  and c.reloptions::text is not distinct from s.opts) then
    raise exception '192: public_timetable owner, ACL or options changed';
  end if;
  raise notice '192: public_timetable viewdef md5 %; 14 columns (ends_on last); owner / ACL / options unchanged: %',
    md5(pg_get_viewdef('public.public_timetable'::regclass)), (select relacl::text from pg_class where oid = 'public.public_timetable'::regclass);
  if (select data_type from information_schema.columns
       where table_schema = 'public' and table_name = 'classes' and column_name = 'ends_on') is distinct from 'date' then
    raise exception '192: classes.ends_on missing';
  end if;
  if not (has_function_privilege('anon', 'public._class_runs_on(public.classes, date)', 'execute')
          and has_function_privilege('anon', 'public._class_next_on(public.classes, date)', 'execute')
          and has_function_privilege('authenticated', 'public.classes_with_history(uuid)', 'execute')
          and not has_function_privilege('anon', 'public.classes_with_history(uuid)', 'execute')) then
    raise exception '192: helper / classes_with_history grants are not as intended';
  end if;
end $$;

commit;
