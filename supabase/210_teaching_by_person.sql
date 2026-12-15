-- 210_teaching_by_person.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/210_teaching_by_person.sql
--
-- teaching_stats / teaching_recent / teaching_all for a person with more than one staff row.
--
-- Why: add_staff_member inserts a second public.staff row when a person is added as staff in a
-- second unit (same user_id). The three functions guarded the caller with
--   p_staff_id <> (select s.id from public.staff s where s.user_id = auth.uid())
-- a scalar subquery that fails with "more than one row returned by a subquery used as an
-- expression" for such a person, so their teaching card has errored since their second row was
-- created. The same guard also let through a caller with NO staff row: the subquery is then
-- null, "p_staff_id <> null" is null, and the IF does not raise.
--
-- Changed (same signatures, return columns, SECURITY DEFINER and search_path):
--   Guard: the caller may read p_staff_id when it is one of the caller's own staff rows
--     (a staff row with that id and user_id = auth.uid()); otherwise the same 42501 and message.
--   Person: each function counts every staff row of the same person as p_staff_id, through
--     public._staff_persons() (209's one rule: same non-null user_id). For a person with one
--     staff row the result is exactly what it was.
--   teaching_stats keeps 128's rule (scheduled unless an override names someone else; a cover
--     counts with nobody marked present; UNION, so one class/date is one class) and 127's weeks
--     divisor. "Someone else" now means someone who is not this person: a class one of the
--     person's rows was scheduled for and their other row covered counts once.
--   teaching_recent / teaching_all keep their own rule, which is the SCHEDULED instructor only
--     (attendance joined to classes.instructor_id; overrides are not read), and their shapes.
--     Only "which instructor" becomes "any of the person's rows". Their rule is not 128's and is
--     deliberately left as it is here.
--   Grants: EXECUTE for authenticated only (the app calls these signed in). They were never
--     granted explicitly (114-116, 127, 128 have no GRANT), so they carried Supabase's default
--     privileges, which include anon; this takes anon and PUBLIC away.
--
-- Unchanged: public._staff_persons (stays internal; these SECURITY DEFINER functions run as its
-- owner), public._who_taught, the report functions, every row of every table. No data is
-- inserted, updated or deleted.
--
-- Current definitions replaced (no later file redefines them): teaching_stats from
-- 128_teaching_stats_who_taught.sql, teaching_recent from 115_teaching_recent.sql,
-- teaching_all from 116_teaching_all.sql. The app passes meStaffDbId(), a staff id
-- (index.html _loadTeachingStats / _loadTeachingRecent / the all-classes history).
-- Columns read: staff.id, staff.user_id (01_schema.sql); classes.id, classes.instructor_id,
-- classes.uniform; attendance.class_id, class_date, class_time (24_phase8_attendance.sql);
-- class_exceptions.kind, class_id, exception_date, substitute_instructor_id. The preflight
-- checks every one.
-- One transaction. Re-runnable (a second run changes nothing).

begin;
set local search_path = public, pg_catalog;

-- ---------------------------------------------------------------- preflight
do $$
declare
  v_missing text;
begin
  select string_agg(want.t || '.' || want.c, ', ') into v_missing
    from (values
      ('staff', 'id'), ('staff', 'user_id'), ('staff', 'created_at'),
      ('classes', 'id'), ('classes', 'instructor_id'), ('classes', 'uniform'),
      ('attendance', 'class_id'), ('attendance', 'class_date'), ('attendance', 'class_time'),
      ('class_exceptions', 'kind'), ('class_exceptions', 'class_id'),
      ('class_exceptions', 'exception_date'), ('class_exceptions', 'substitute_instructor_id')
    ) want(t, c)
   where not exists (select 1 from information_schema.columns ic
                      where ic.table_schema = 'public' and ic.table_name = want.t and ic.column_name = want.c);
  if v_missing is not null then
    raise exception '210 preflight: missing column(s): %. Nothing changed.', v_missing;
  end if;

  if to_regprocedure('public._staff_persons()') is null then
    raise exception '210 preflight: public._staff_persons() not found (209 not applied). Nothing changed.';
  end if;

  -- the three functions exist with the signatures and return shapes being replaced, no overloads
  if to_regprocedure('public.teaching_stats(uuid, date)') is null
     or to_regprocedure('public.teaching_recent(uuid, integer)') is null
     or to_regprocedure('public.teaching_all(uuid, date)') is null then
    raise exception '210 preflight: a teaching function is missing. Nothing changed.';
  end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace
               and p.proname in ('teaching_stats', 'teaching_recent', 'teaching_all')
               and p.oid not in ('public.teaching_stats(uuid, date)'::regprocedure,
                                 'public.teaching_recent(uuid, integer)'::regprocedure,
                                 'public.teaching_all(uuid, date)'::regprocedure)) then
    raise exception '210 preflight: a teaching function has another overload. Nothing changed.';
  end if;
  if pg_get_function_result('public.teaching_stats(uuid, date)'::regprocedure)
       <> 'TABLE(taught integer, gi integer, nogi integer, mixed integer, weeks numeric, weekly numeric)'
     or pg_get_function_result('public.teaching_recent(uuid, integer)'::regprocedure)
       <> 'TABLE(class_date date, class_time text, uniform text)'
     or pg_get_function_result('public.teaching_all(uuid, date)'::regprocedure)
       <> 'TABLE(class_date date, class_time text, uniform text)' then
    raise exception '210 preflight: a teaching function returns another shape than 115/116/128. Nothing changed.';
  end if;
end $$;

-- ---------------------------------------------------------------- 1. teaching_stats (128 + person)
create or replace function public.teaching_stats(p_staff_id uuid, p_since date)
 returns table(taught integer, gi integer, nogi integer, mixed integer,
               weeks numeric, weekly numeric)
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare
  v_ids uuid[];   -- every staff row of the person p_staff_id belongs to
begin
  if p_staff_id is null
     or not exists (select 1 from public.staff s where s.id = p_staff_id and s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these teaching stats' using errcode = '42501';
  end if;
  select array_agg(p.staff_id) into v_ids
    from public._staff_persons() p
    join public._staff_persons() me on me.person_id = p.person_id
   where me.staff_id = p_staff_id;

  return query
  with aulas as (
    -- Scheduled to teach it (any of the person's rows), and nobody else covered that day.
    select distinct a.class_date, a.class_id, c.uniform
    from public.attendance a
    join public.classes c on c.id = a.class_id
    where c.instructor_id = any(v_ids)
      and a.class_date >= p_since
      and not exists (
        select 1 from public.class_exceptions e
         where e.kind = 'instructor_override'
           and e.class_id = a.class_id
           and e.exception_date = a.class_date
           and not coalesce(e.substitute_instructor_id = any(v_ids), false))   -- someone else (or nobody)

    union

    -- Covered a class (any of the person's rows). UNION, not UNION ALL: being both the
    -- template instructor and the recorded substitute on the same day is one class, not two.
    select distinct e.exception_date as class_date, e.class_id, c.uniform
    from public.class_exceptions e
    join public.classes c on c.id = e.class_id
    where e.kind = 'instructor_override'
      and e.substitute_instructor_id = any(v_ids)
      and e.exception_date >= p_since
  ),
  agg as (
    select
      count(*)::int as taught,
      count(*) filter (where uniform='Gi')::int as gi,
      count(*) filter (where uniform='No-Gi')::int as nogi,
      count(*) filter (where uniform not in ('Gi','No-Gi') or uniform is null)::int as mixed,
      -- Divisor anchored on the first class inside the window (migration 127).
      greatest(
        (current_date - coalesce(min(class_date), p_since))::numeric / 7.0,
        1
      ) as weeks
    from aulas
  )
  select a.taught, a.gi, a.nogi, a.mixed, round(a.weeks,1), round(a.taught / a.weeks, 1)
  from agg a;
end;
$function$;

-- ---------------------------------------------------------------- 2. teaching_recent (115 + person)
create or replace function public.teaching_recent(p_staff_id uuid, p_limit int default 20)
returns table(class_date date, class_time text, uniform text)
language plpgsql stable security definer set search_path to 'public'
as $function$
declare
  v_ids uuid[];   -- every staff row of the person p_staff_id belongs to
begin
  if p_staff_id is null
     or not exists (select 1 from public.staff s where s.id = p_staff_id and s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these taught classes' using errcode = '42501';
  end if;
  select array_agg(p.staff_id) into v_ids
    from public._staff_persons() p
    join public._staff_persons() me on me.person_id = p.person_id
   where me.staff_id = p_staff_id;
  -- 115's rule, unchanged: classes the person is SCHEDULED for (classes.instructor_id) that have
  -- an attendance row; overrides are not read here.
  return query
  select distinct a.class_date, a.class_time, c.uniform
  from public.attendance a
  join public.classes c on c.id = a.class_id
  where c.instructor_id = any(v_ids)
  order by a.class_date desc, a.class_time desc
  limit greatest(p_limit, 1);
end;
$function$;

-- ---------------------------------------------------------------- 3. teaching_all (116 + person)
create or replace function public.teaching_all(p_staff_id uuid, p_since date default null)
returns table(class_date date, class_time text, uniform text)
language plpgsql stable security definer set search_path to 'public'
as $function$
declare
  v_ids uuid[];   -- every staff row of the person p_staff_id belongs to
begin
  if p_staff_id is null
     or not exists (select 1 from public.staff s where s.id = p_staff_id and s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these taught classes' using errcode = '42501';
  end if;
  select array_agg(p.staff_id) into v_ids
    from public._staff_persons() p
    join public._staff_persons() me on me.person_id = p.person_id
   where me.staff_id = p_staff_id;
  -- 116's rule, unchanged: as teaching_recent, with an optional date floor and a 500-row cap.
  return query
  select distinct a.class_date, a.class_time, c.uniform
  from public.attendance a
  join public.classes c on c.id = a.class_id
  where c.instructor_id = any(v_ids)
    and (p_since is null or a.class_date >= p_since)
  order by a.class_date desc, a.class_time desc
  limit 500;
end;
$function$;

-- ---------------------------------------------------------------- grants
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.teaching_stats(uuid, date)',
    'public.teaching_recent(uuid, integer)',
    'public.teaching_all(uuid, date)'] loop
    execute format('revoke all on function %s from public', f);
    execute format('revoke all on function %s from anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- ---------------------------------------------------------------- postflight
do $$
declare
  v_bad text;
begin
  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
    from pg_proc p
   where p.oid in ('public.teaching_stats(uuid, date)'::regprocedure,
                   'public.teaching_recent(uuid, integer)'::regprocedure,
                   'public.teaching_all(uuid, date)'::regprocedure)
     and (has_function_privilege('anon', p.oid, 'EXECUTE')
          or not has_function_privilege('authenticated', p.oid, 'EXECUTE')
          or exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
                      where x.grantee = 0 and x.privilege_type = 'EXECUTE')
          or not p.prosecdef
          or p.proconfig is distinct from array['search_path=public']
          or pg_get_functiondef(p.oid) like '%where s.user_id = auth.uid())%');
  if v_bad is not null then
    raise exception '210 postflight: grants, SECURITY DEFINER, search_path or the old guard wrong on: %', v_bad;
  end if;

  if has_function_privilege('anon', 'public._staff_persons()', 'EXECUTE')
     or has_function_privilege('authenticated', 'public._staff_persons()', 'EXECUTE') then
    raise exception '210 postflight: public._staff_persons() must stay internal';
  end if;

  raise notice '210 applied (Sydney date %)', (now() at time zone 'Australia/Sydney')::date;
end $$;

commit;
