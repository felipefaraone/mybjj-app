-- 209_report_teacher_person.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/209_report_teacher_person.sql
--
-- The attendance report (208) counts PEOPLE, not staff rows.
--
-- Why: add_staff_member inserts a second public.staff row when a person is added as staff in a
-- second unit (same user_id, one row per unit). 208 keyed every teacher by staff.id, so such a
-- person was two teachers in the report (Teachers ranking, compare, covers) and two rows in the
-- access sheet.
--
-- The rule, in one place (public._staff_persons()):
--   Two staff rows are the same person when they share a non-null user_id; a row with a null
--   user_id is its own person. A person's key is the id of their earliest staff row (created_at,
--   then id), active or not, and the person's name is that row's full_name.
--
-- Changed (same signatures, same payload keys and column orders):
--   public._staff_persons()               NEW helper: one row per staff row -> its person
--   public.report_attendance(date, date)  staff = one entry per person; sessions.taught_by and
--                                         classes.instructor_id are person keys; cover = the
--                                         person who taught differs from the person scheduled
--   public.report_access_list()           one row per person (staff_id = the person key)
--   public.report_access_set(uuid, bool)  any staff id of the person; grant adds one row if the
--                                         person has none, revoke removes all of the person's rows
-- Unchanged: public._who_taught (still a staff id), public.report_can_view, public.report_viewers,
-- teaching_stats / teaching_recent / teaching_all (their own migration), every row of every table.
-- This migration inserts, updates or deletes no data.
--
-- 208's verify V5 (covers = override rows whose substitute differs from classes.instructor_id)
-- no longer matches after this migration, by design: a person covering their own class through
-- their other staff row is not a cover any more. 209_report_teacher_person_verify.sql V5 checks
-- the new rule and prints the old count next to it.
--
-- Columns read (all confirmed in supabase/): staff.id / user_id / full_name / created_at
-- (01_schema.sql), staff.active (checked by 208's preflight), report_viewers.staff_id (208), and
-- every column 208's report_attendance reads (208's preflight list, checked again here).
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
      ('staff', 'id'), ('staff', 'user_id'), ('staff', 'full_name'), ('staff', 'active'),
      ('staff', 'created_at'),
      ('report_viewers', 'staff_id'), ('report_viewers', 'granted_by'),
      ('attendance', 'student_id'), ('attendance', 'class_id'), ('attendance', 'class_date'),
      ('attendance', 'status'), ('attendance', 'unit_id'),
      ('classes', 'id'), ('classes', 'unit_id'), ('classes', 'day_of_week'), ('classes', 'time'),
      ('classes', 'type'), ('classes', 'uniform'), ('classes', 'level'), ('classes', 'audience'),
      ('classes', 'active'), ('classes', 'ends_on'), ('classes', 'instructor_id'),
      ('classes', 'duration_minutes'),
      ('class_exceptions', 'id'), ('class_exceptions', 'unit_id'), ('class_exceptions', 'class_id'),
      ('class_exceptions', 'exception_date'), ('class_exceptions', 'kind'),
      ('class_exceptions', 'substitute_instructor_id'), ('class_exceptions', 'created_at'),
      ('units', 'id'), ('units', 'name'), ('units', 'owner_user_id'),
      ('unit_owners', 'user_id')
    ) want(t, c)
   where not exists (select 1 from information_schema.columns ic
                      where ic.table_schema = 'public' and ic.table_name = want.t and ic.column_name = want.c);
  if v_missing is not null then
    raise exception '209 preflight: missing column(s): %. Nothing changed.', v_missing;
  end if;

  -- 208 must be applied: the functions this replaces, and the helpers they call
  if to_regprocedure('public.report_attendance(date, date)') is null
     or to_regprocedure('public.report_access_list()') is null
     or to_regprocedure('public.report_access_set(uuid, boolean)') is null
     or to_regprocedure('public.report_can_view()') is null
     or to_regprocedure('public._who_taught(uuid, date)') is null
     or to_regprocedure('public.is_unit_owner_any()') is null then
    raise exception '209 preflight: 208 is not applied (a report function is missing). Nothing changed.';
  end if;

  -- the new helper's name must be free (or be this migration's own, on a re-run)
  if exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace
               and p.proname = '_staff_persons'
               and p.oid <> coalesce(to_regprocedure('public._staff_persons()'), 0)) then
    raise exception '209 preflight: another public._staff_persons overload exists';
  end if;
end $$;

-- ---------------------------------------------------------------- 1. the person rule
create or replace function public._staff_persons()
returns table(staff_id uuid, person_id uuid, person_name text, user_id uuid)
language sql
stable
set search_path to 'public'
as $$
  -- One row per public.staff row: the person it belongs to. Same person = same non-null
  -- user_id; a null user_id is a person of its own. The person's key and name are those of
  -- their earliest staff row (created_at, then id), whether or not that row is active.
  select s.id,
         first_value(s.id)        over w,
         first_value(s.full_name) over w,
         s.user_id
    from public.staff s
  window w as (partition by s.user_id, case when s.user_id is null then s.id end
               order by s.created_at, s.id)
$$;

-- ---------------------------------------------------------------- 2. access by person
create or replace function public.report_access_list()
returns table(staff_id uuid, full_name text, is_owner boolean, can_view boolean)
language plpgsql
stable
security definer
set search_path to 'public'
as $$
begin
  if not coalesce(public.is_unit_owner_any(), false) then
    raise exception 'Only an owner can manage report access' using errcode = '42501';
  end if;

  -- One row per person: listed when any of their staff rows is live or holds a viewer row;
  -- can_view when they are an owner or any of their staff rows is in report_viewers.
  return query
  select pp.person_id,
         pp.person_name,
         o.is_owner,
         (o.is_owner or pp.viewer)
    from (select p.person_id,
                 min(p.person_name)               as person_name,    -- one name per person
                 (array_agg(p.user_id))[1]        as user_id,        -- one user per person
                 bool_or(rv.staff_id is not null) as viewer,
                 bool_or(s.active is not false)   as any_live
            from public._staff_persons() p
            join public.staff s on s.id = p.staff_id
            left join public.report_viewers rv on rv.staff_id = p.staff_id
           group by p.person_id) pp
    cross join lateral (
      -- the same test as is_unit_owner_any(), for this person's login
      select pp.user_id is not null
             and (exists (select 1 from public.unit_owners uo where uo.user_id = pp.user_id)
                  or exists (select 1 from public.units u where u.owner_user_id = pp.user_id)) as is_owner
    ) o
   where pp.any_live or pp.viewer
   order by pp.person_name, pp.person_id;
end;
$$;

create or replace function public.report_access_set(p_staff_id uuid, p_can boolean)
returns boolean
language plpgsql
volatile
security definer
set search_path to 'public'
as $$
declare
  v_person uuid;
  v_row    uuid;
begin
  if not coalesce(public.is_unit_owner_any(), false) then
    raise exception 'Only an owner can manage report access' using errcode = '42501';
  end if;
  if p_staff_id is null or p_can is null then
    raise exception 'report_access_set: staff id and flag are required' using errcode = '22023';
  end if;
  select p.person_id into v_person from public._staff_persons() p where p.staff_id = p_staff_id;
  if v_person is null then
    raise exception 'report_access_set: no staff member %', p_staff_id using errcode = 'P0002';
  end if;

  if p_can then
    -- One row for the person, only if none of their staff rows has one. The row is the person
    -- key, unless that row is inactive and the person has a live one: report_can_view (unchanged)
    -- only honours a live staff row, so the grant goes on the person's earliest live row then.
    if not exists (select 1 from public.report_viewers rv
                    where rv.staff_id in (select p.staff_id from public._staff_persons() p
                                           where p.person_id = v_person)) then
      select s.id into v_row
        from public._staff_persons() p
        join public.staff s on s.id = p.staff_id
       where p.person_id = v_person
       order by (s.id = v_person and s.active is not false) desc,   -- the key, when live
                (s.active is not false) desc,                         -- else the earliest live row
                (s.id = v_person) desc,                               -- else the key
                s.created_at, s.id
       limit 1;
      insert into public.report_viewers (staff_id, granted_by)
      values (v_row, auth.uid())
      on conflict (staff_id) do nothing;
    end if;
  else
    -- every viewer row of any of the person's staff rows (only this table)
    delete from public.report_viewers rv
     where rv.staff_id in (select p.staff_id from public._staff_persons() p where p.person_id = v_person);
  end if;
  return p_can;
end;
$$;

-- ---------------------------------------------------------------- 3. the payload, by person
create or replace function public.report_attendance(p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  -- The report starts on the Monday of the first week in which the academy marked at least
  -- this many sessions (both units together). Before July 2026 the table holds only test rows
  -- (May/June 2026: 10 rows), which this keeps out of every chart.
  c_floor_min_sessions constant integer := 20;

  v_now     timestamp := now() at time zone 'Australia/Sydney';
  v_today   date      := (now() at time zone 'Australia/Sydney')::date;
  v_now_min numeric;
  v_floor   date;
  v_from    date;
  v_to      date;
  v_out     jsonb;
begin
  if not public.report_can_view() then
    raise exception 'Not authorized to read the attendance report' using errcode = '42501';
  end if;

  v_now_min := extract(epoch from v_now::time) / 60;

  -- Floor: Monday (ISO week) of the first week, up to today, with >= c_floor_min_sessions
  -- sessions (a session = one class_id on one class_date with a present row). No such week yet:
  -- the Monday of the current week.
  select min(w.wk) into v_floor
    from (select s.wk
            from (select distinct a.class_id, a.class_date,
                         a.class_date - (extract(isodow from a.class_date)::integer - 1) as wk
                    from public.attendance a
                   where a.status = 'present'
                     and a.class_id is not null
                     and a.class_date <= v_today) s
           group by s.wk
          having count(*) >= c_floor_min_sessions) w;
  v_floor := coalesce(v_floor, v_today - (extract(isodow from v_today)::integer - 1));

  v_to   := least(coalesce(p_to, v_today), v_today);
  v_from := greatest(coalesce(p_from, v_floor), v_floor);

  with
  -- staff row -> person (209): every teacher id below goes through this
  per as (
    select p.staff_id, p.person_id, p.person_name from public._staff_persons() p
  ),
  -- every present row in the effective range (student_id is only ever counted, never returned)
  pres as (
    select a.student_id, a.class_id, a.class_date, a.unit_id as att_unit
      from public.attendance a
     where a.status = 'present'
       and a.class_date between v_from and v_to
  ),
  sess as (
    select p.class_id, p.class_date, count(*)::integer as n
      from pres p
     where p.class_id is not null
     group by p.class_id, p.class_date
  ),
  sess_who as (
    select s.class_id, s.class_date, s.n,
           public._who_taught(s.class_id, s.class_date) as taught_row
      from sess s
  ),
  sess_full as (
    -- taught_by: the person who taught (a staff id with no staff row stays as it is).
    -- cover: that person is not the person scheduled (classes.instructor_id).
    select w.class_id, w.class_date, w.n,
           coalesce(tp.person_id, w.taught_row) as taught_by,
           (w.taught_row is not null
            and coalesce(tp.person_id, w.taught_row)
                is distinct from coalesce(sp.person_id, c.instructor_id)) as cover
      from sess_who w
      left join public.classes c on c.id = w.class_id
      left join per tp on tp.staff_id = w.taught_row
      left join per sp on sp.staff_id = c.instructor_id
  ),
  -- all time (never past today): first and last date each class had a present row
  marks as (
    select a.class_id, min(a.class_date) as first_marked, max(a.class_date) as last_marked
      from public.attendance a
     where a.status = 'present'
       and a.class_id is not null
       and a.class_date <= v_today
     group by a.class_id
  ),
  cls as (
    select c.id, c.unit_id, c.day_of_week, c.time, c.type, c.uniform, c.level, c.audience,
           c.active, c.ends_on,
           coalesce(ip.person_id, c.instructor_id) as instructor_id,    -- the scheduled person
           coalesce(c.duration_minutes, 60) as dur,
           m.first_marked,
           -- last day a session is expected: the earlier of ends_on and today; a hidden
           -- (inactive) class also stops at its last marked date
           case when c.active is false
                then least(m.last_marked, coalesce(c.ends_on, m.last_marked), v_today)
                else least(coalesce(c.ends_on, v_today), v_today)
           end as expect_to
      from public.classes c
      left join marks m on m.class_id = c.id
      left join per ip on ip.staff_id = c.instructor_id
  ),
  gap_rows as (
    select k.id as class_id, d.day as gap_date
      from cls k
      cross join lateral (
        -- the first date on the class's weekday on/after the start
        select greatest(k.first_marked, v_from) as s0,
               least(k.expect_to, v_to) as s1
      ) b
      cross join lateral (
        select b.s0 + ((k.day_of_week - extract(dow from b.s0)::integer + 7) % 7) as first_day
      ) f
      cross join lateral (
        select f.first_day + 7 * i as day
          from generate_series(0, greatest(-1, (b.s1 - f.first_day) / 7)) i
      ) d
     where k.first_marked is not null
       and d.day <= b.s1
       -- today counts only once the class has finished
       and (d.day < v_today
            or extract(epoch from k.time) / 60 + k.dur <= v_now_min)
       and not exists (select 1 from sess s where s.class_id = k.id and s.class_date = d.day)
       and not exists (select 1 from public.class_exceptions e
                        where e.kind = 'cancelled' and e.class_id = k.id and e.exception_date = d.day)
       and not exists (select 1 from public.class_exceptions e
                        where e.kind = 'closed' and e.unit_id = k.unit_id and e.exception_date = d.day)
  ),
  cls_out as (
    select k.*
      from cls k
     where k.active is not false
        or exists (select 1 from sess s where s.class_id = k.id)
        or exists (select 1 from gap_rows g where g.class_id = k.id)
  ),
  -- one entry per person who is scheduled on a listed class or taught a session
  staff_out as (
    select distinct pr.person_id as id, pr.person_name as full_name
      from per pr
     where pr.person_id in (select instructor_id from cls_out where instructor_id is not null
                            union
                            select taught_by from sess_full where taught_by is not null)
  ),
  loose as (
    select p.class_date, p.att_unit, count(*)::integer as n
      from pres p
     where p.class_id is null
     group by p.class_date, p.att_unit
  ),
  -- distinct people per bucket: unit = the class's unit (the row's own unit_id for one-offs)
  ppl as (
    select p.student_id, p.class_date,
           coalesce(c.unit_id, p.att_unit) as unit_id,
           c.audience
      from pres p
      left join public.classes c on c.id = p.class_id
  ),
  ppl_b as (
    select g.grain, g.b, x.student_id, x.unit_id, x.audience
      from ppl x
      cross join lateral (values
        ('week',    x.class_date - (extract(isodow from x.class_date)::integer - 1)),
        ('month',   date_trunc('month',   x.class_date::timestamp)::date),
        ('quarter', date_trunc('quarter', x.class_date::timestamp)::date)
      ) g(grain, b)
  ),
  ppl_agg as (
    select q.grain, q.b, q.unit_id, grouping(q.unit_id) as all_units,
           count(distinct q.student_id)                                                      as everyone,
           count(distinct q.student_id) filter (where q.audience in ('Adults', 'All'))      as adults,
           count(distinct q.student_id) filter (where q.audience in ('Kids', 'All'))        as kids
      from ppl_b q
     group by grouping sets ((q.grain, q.b, q.unit_id), (q.grain, q.b))
  ),
  ppl_rows as (
    select a.grain, a.b,
           case when a.all_units = 1 then null else a.unit_id end as unit_id,
           v.aud, v.n
      from ppl_agg a
      cross join lateral (values ('everyone', a.everyone), ('adults', a.adults), ('kids', a.kids)) v(aud, n)
     where a.all_units = 1 or a.unit_id is not null      -- rows with no known unit count in "both" only
  )
  select jsonb_build_object(
    'from',  v_from,
    'to',    v_to,
    'floor', v_floor,
    'today', v_today,
    'units', coalesce((select jsonb_agg(jsonb_build_object('id', u.id, 'name', u.name) order by u.name)
                         from public.units u), '[]'::jsonb),
    'classes', coalesce((select jsonb_agg(jsonb_build_object(
                           'id', k.id, 'unit_id', k.unit_id, 'day_of_week', k.day_of_week,
                           'time', left(k.time::text, 5), 'type', k.type,
                           'uniform', k.uniform, 'level', k.level, 'audience', k.audience,
                           'active', k.active, 'ends_on', k.ends_on,
                           'instructor_id', k.instructor_id, 'first_marked', k.first_marked)
                           order by k.unit_id, k.day_of_week, k.time, k.id)
                           from cls_out k), '[]'::jsonb),
    'staff', coalesce((select jsonb_agg(jsonb_build_object('id', st.id, 'full_name', st.full_name)
                                        order by st.full_name, st.id)
                         from staff_out st), '[]'::jsonb),
    -- sessions: one array per (class_id, class_date), in sessions_cols order
    'sessions_cols', jsonb_build_array('date', 'class_id', 'present', 'taught_by', 'cover'),
    'sessions', coalesce((select jsonb_agg(jsonb_build_array(s.class_date, s.class_id, s.n, s.taught_by, s.cover)
                                           order by s.class_date, s.class_id)
                            from sess_full s), '[]'::jsonb),
    'loose', coalesce((select jsonb_agg(jsonb_build_object('date', l.class_date, 'unit_id', l.att_unit, 'count', l.n)
                                        order by l.class_date, l.att_unit)
                         from loose l), '[]'::jsonb),
    -- gaps: [class_id, date]
    'gaps_cols', jsonb_build_array('class_id', 'date'),
    'gaps', coalesce((select jsonb_agg(jsonb_build_array(g.class_id, g.gap_date) order by g.gap_date, g.class_id)
                        from gap_rows g), '[]'::jsonb),
    -- people: distinct students with a present row. Bucket start is the natural Monday / 1st of
    -- the month / 1st of the quarter; only rows between from and to are counted, so the first
    -- and last buckets can be partial. unit_id null = both units. Counts do not add up across
    -- units or audiences.
    'people_cols', jsonb_build_array('start', 'unit_id', 'audience', 'count'),
    'people', jsonb_build_object(
      'week',    coalesce((select jsonb_agg(jsonb_build_array(r.b, r.unit_id, r.aud, r.n) order by r.b, r.unit_id nulls first, r.aud)
                             from ppl_rows r where r.grain = 'week'), '[]'::jsonb),
      'month',   coalesce((select jsonb_agg(jsonb_build_array(r.b, r.unit_id, r.aud, r.n) order by r.b, r.unit_id nulls first, r.aud)
                             from ppl_rows r where r.grain = 'month'), '[]'::jsonb),
      'quarter', coalesce((select jsonb_agg(jsonb_build_array(r.b, r.unit_id, r.aud, r.n) order by r.b, r.unit_id nulls first, r.aud)
                             from ppl_rows r where r.grain = 'quarter'), '[]'::jsonb)
    )
  ) into v_out;

  return v_out;
end;
$$;

-- ---------------------------------------------------------------- grants
-- The three report functions keep 208's grants (authenticated only). The helper is internal:
-- it is called from the security definer functions above (as their owner) and by nobody else.
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.report_access_list()',
    'public.report_access_set(uuid, boolean)',
    'public.report_attendance(date, date)'] loop
    execute format('revoke all on function %s from public', f);
    execute format('revoke all on function %s from anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  revoke all on function public._staff_persons() from public;
  revoke all on function public._staff_persons() from anon;
  revoke all on function public._staff_persons() from authenticated;
end $$;

-- ---------------------------------------------------------------- postflight
do $$
declare
  v_bad  text;
  v_rows bigint;
  v_n    bigint;
  v_p    bigint;
  v_want bigint;
begin
  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
    from pg_proc p
   where p.oid in ('public.report_access_list()'::regprocedure,
                   'public.report_access_set(uuid, boolean)'::regprocedure,
                   'public.report_attendance(date, date)'::regprocedure)
     and (has_function_privilege('anon', p.oid, 'EXECUTE')
          or not has_function_privilege('authenticated', p.oid, 'EXECUTE')
          or exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
                      where x.grantee = 0 and x.privilege_type = 'EXECUTE')
          or not p.prosecdef);
  if v_bad is not null then
    raise exception '209 postflight: grants or SECURITY DEFINER wrong on: %', v_bad;
  end if;

  if has_function_privilege('anon', 'public._staff_persons()', 'EXECUTE')
     or has_function_privilege('authenticated', 'public._staff_persons()', 'EXECUTE') then
    raise exception '209 postflight: public._staff_persons() must not be callable by anon or authenticated';
  end if;

  -- the rule on the live table: one row per staff row; one person per user (and per null-user row)
  select count(*), count(distinct person_id) into v_rows, v_p from public._staff_persons();
  select count(*) into v_n from public.staff;
  select count(distinct s.user_id) + count(*) filter (where s.user_id is null) into v_want from public.staff s;
  if v_rows <> v_n or v_p <> v_want then
    raise exception '209 postflight: _staff_persons() gives % rows / % people; staff has % rows / % people',
      v_rows, v_p, v_n, v_want;
  end if;

  raise notice '209 applied: % staff rows, % people (Sydney date %)', v_n, v_p,
    (now() at time zone 'Australia/Sydney')::date;
end $$;

commit;
