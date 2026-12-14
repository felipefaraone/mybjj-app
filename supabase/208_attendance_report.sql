-- 208_attendance_report.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/208_attendance_report.sql
--
-- Owner-facing attendance report (Manage -> Reports), DATABASE phase only.
-- The frontend reads everything from public.report_attendance(from, to): charts and CSV export
-- both derive from that one payload.
--
-- New objects (nothing existing is changed, no existing row is updated or deleted):
--   public.report_viewers                 who besides the owners may see the report
--   public.report_can_view()              owner/admin, or a staff row in report_viewers
--   public.report_access_list()           roster for the owner's sheet (owners/admin only)
--   public.report_access_set(uuid, bool)  grant / revoke (owners/admin only), idempotent
--   public._who_taught(uuid, date)        128's "who taught class X on date D", as one helper
--   public.report_attendance(date, date)  the payload
--
-- Owner/admin expression: public.is_unit_owner_any(). Since 32, public.is_admin() is
-- `select public.is_unit_owner_any()` (and 90 re-pointed is_unit_owner_any at unit_owners, with
-- the units.owner_user_id fallback), so the two are the same predicate; the admin account passes
-- because it is a row in unit_owners (90's header). users.role = 'admin' / 'owner' grant nothing
-- (90's TRAP note), so the role is deliberately not read here.
--
-- Weekday: classes.day_of_week is 0 = Sunday .. 6 = Saturday, the JS getDay() the app compares
-- with (_clsRunsOn in index.html) and extract(dow ...) in SQL (192's _class_runs_on).
--
-- Closure: a class_exceptions row with kind 'closed' closes EVERY recurring class of its
-- unit_id on its exception_date (index.html dayClosure/getDC: unit-scoped, by date; 192's
-- _classes_on_day: e.unit_id = unit and e.exception_date = day). A 'cancelled' row cancels the
-- one class named by class_id on exception_date.
--
-- class_exceptions, classes.uniform and classes.level are not created by any file in
-- supabase/ (applied live, see 155's header); the preflight checks every column used.
-- Numbering: 205 and 206 are local and not yet applied; 208 does not depend on them.
-- One transaction. Re-runnable (a second run changes nothing).

begin;
set local search_path = public, pg_catalog;

-- ---------------------------------------------------------------- preflight
do $$
declare
  v_missing text;
  v_fn      text;
begin
  -- every table.column this migration reads
  select string_agg(want.t || '.' || want.c, ', ') into v_missing
    from (values
      ('attendance', 'student_id'), ('attendance', 'class_id'), ('attendance', 'class_date'),
      ('attendance', 'status'), ('attendance', 'unit_id'),
      ('classes', 'id'), ('classes', 'unit_id'), ('classes', 'day_of_week'), ('classes', 'time'),
      ('classes', 'type'), ('classes', 'uniform'), ('classes', 'level'), ('classes', 'audience'),
      ('classes', 'active'), ('classes', 'ends_on'), ('classes', 'instructor_id'),
      ('classes', 'duration_minutes'),
      ('class_exceptions', 'id'), ('class_exceptions', 'unit_id'), ('class_exceptions', 'class_id'),
      ('class_exceptions', 'exception_date'), ('class_exceptions', 'kind'),
      ('class_exceptions', 'substitute_instructor_id'), ('class_exceptions', 'created_at'),
      ('staff', 'id'), ('staff', 'user_id'), ('staff', 'full_name'), ('staff', 'active'),
      ('units', 'id'), ('units', 'name'), ('units', 'owner_user_id'),
      ('unit_owners', 'user_id')
    ) want(t, c)
   where not exists (select 1 from information_schema.columns ic
                      where ic.table_schema = 'public' and ic.table_name = want.t and ic.column_name = want.c);
  if v_missing is not null then
    raise exception '208 preflight: missing column(s): %. Nothing changed.', v_missing;
  end if;

  if (select data_type from information_schema.columns
       where table_schema = 'public' and table_name = 'classes' and column_name = 'day_of_week')
     not in ('smallint', 'integer') then
    raise exception '208 preflight: classes.day_of_week is not an integer type';
  end if;

  if to_regprocedure('public.is_unit_owner_any()') is null then
    raise exception '208 preflight: public.is_unit_owner_any() not found';
  end if;

  -- 128's rule must not already live in a shared helper under another name or signature
  if exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace
               and proname = '_who_taught'
               and oid <> coalesce(to_regprocedure('public._who_taught(uuid, date)'), 0)) then
    raise exception '208 preflight: another public._who_taught overload exists';
  end if;
  for v_fn in select unnest(array['report_can_view', 'report_access_list', 'report_access_set', 'report_attendance']) loop
    if exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = v_fn
                 and p.oid not in (coalesce(to_regprocedure('public.report_can_view()'), 0),
                                   coalesce(to_regprocedure('public.report_access_list()'), 0),
                                   coalesce(to_regprocedure('public.report_access_set(uuid, boolean)'), 0),
                                   coalesce(to_regprocedure('public.report_attendance(date, date)'), 0))) then
      raise exception '208 preflight: public.% exists with another signature', v_fn;
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------- 1. who can see the report
create table if not exists public.report_viewers (
  staff_id   uuid primary key references public.staff(id) on delete cascade,
  granted_by uuid,                                   -- auth.uid() (public.users.id) of the owner who granted
  created_at timestamptz not null default now()
);
alter table public.report_viewers enable row level security;
-- No policies: reached only through the security definer functions below.
revoke all on table public.report_viewers from anon, authenticated;

create or replace function public.report_can_view()
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $$
  -- Owners (and the admin account, a unit_owners row) always; otherwise a live staff row of the
  -- caller that an owner put in report_viewers.
  select coalesce(public.is_unit_owner_any(), false)
      or exists (select 1
                   from public.report_viewers rv
                   join public.staff s on s.id = rv.staff_id
                  where s.user_id = auth.uid()
                    and s.active is not false)
$$;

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

  return query
  select s.id,
         s.full_name,
         o.is_owner,
         (o.is_owner or rv.staff_id is not null)
    from public.staff s
    left join public.report_viewers rv on rv.staff_id = s.id
    cross join lateral (
      -- the same test as is_unit_owner_any(), for this staff member's login
      select s.user_id is not null
             and (exists (select 1 from public.unit_owners uo where uo.user_id = s.user_id)
                  or exists (select 1 from public.units u where u.owner_user_id = s.user_id)) as is_owner
    ) o
   where s.active is not false or rv.staff_id is not null
   order by s.full_name, s.id;
end;
$$;

create or replace function public.report_access_set(p_staff_id uuid, p_can boolean)
returns boolean
language plpgsql
volatile
security definer
set search_path to 'public'
as $$
begin
  if not coalesce(public.is_unit_owner_any(), false) then
    raise exception 'Only an owner can manage report access' using errcode = '42501';
  end if;
  if p_staff_id is null or p_can is null then
    raise exception 'report_access_set: staff id and flag are required' using errcode = '22023';
  end if;
  if not exists (select 1 from public.staff s where s.id = p_staff_id) then
    raise exception 'report_access_set: no staff member %', p_staff_id using errcode = 'P0002';
  end if;

  if p_can then
    insert into public.report_viewers (staff_id, granted_by)
    values (p_staff_id, auth.uid())
    on conflict (staff_id) do nothing;          -- already granted: unchanged (keeps the first grant)
  else
    delete from public.report_viewers where staff_id = p_staff_id;   -- only this new table
  end if;
  return p_can;
end;
$$;

-- ---------------------------------------------------------------- 2. who taught (128's rule)
create or replace function public._who_taught(p_class_id uuid, p_date date)
returns uuid
language sql
stable
set search_path to 'public'
as $$
  -- 128 (teaching_stats), as one answer: the class's scheduled instructor (classes.instructor_id)
  -- unless an instructor_override exists for that class on that date, in which case the
  -- override's substitute taught it. An override with no substitute credits nobody in 128, so
  -- it returns null here. Several overrides on one class/date (128 would credit each
  -- substitute): the one with a substitute, latest created, wins. Unknown class -> null.
  select case when o.has_override then o.sub else c.instructor_id end
    from public.classes c
    left join lateral (
      select true as has_override, e.substitute_instructor_id as sub
        from public.class_exceptions e
       where e.kind = 'instructor_override'
         and e.class_id = c.id
         and e.exception_date = p_date
       order by (e.substitute_instructor_id is null), e.created_at desc nulls last, e.id desc
       limit 1
    ) o on true
   where c.id = p_class_id
$$;

-- ---------------------------------------------------------------- 3. the payload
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
  sess_full as (
    select s.class_id, s.class_date, s.n,
           public._who_taught(s.class_id, s.class_date) as taught_by,
           exists (select 1
                     from public.class_exceptions e
                     join public.classes c on c.id = e.class_id
                    where e.kind = 'instructor_override'
                      and e.class_id = s.class_id
                      and e.exception_date = s.class_date
                      and e.substitute_instructor_id is not null
                      and e.substitute_instructor_id is distinct from c.instructor_id) as cover
      from sess s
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
           c.active, c.ends_on, c.instructor_id, coalesce(c.duration_minutes, 60) as dur,
           m.first_marked,
           -- last day a session is expected: the earlier of ends_on and today; a hidden
           -- (inactive) class also stops at its last marked date
           case when c.active is false
                then least(m.last_marked, coalesce(c.ends_on, m.last_marked), v_today)
                else least(coalesce(c.ends_on, v_today), v_today)
           end as expect_to
      from public.classes c
      left join marks m on m.class_id = c.id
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
  staff_out as (
    select st.id, st.full_name
      from public.staff st
     where st.id in (select instructor_id from cls_out where instructor_id is not null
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
do $$
declare
  f text;
begin
  foreach f in array array[
    'public.report_can_view()',
    'public.report_access_list()',
    'public.report_access_set(uuid, boolean)',
    'public._who_taught(uuid, date)',
    'public.report_attendance(date, date)'] loop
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
  if not (select c.relrowsecurity from pg_class c where c.oid = 'public.report_viewers'::regclass)
     or exists (select 1 from pg_policy p where p.polrelid = 'public.report_viewers'::regclass) then
    raise exception '208 postflight: report_viewers must have RLS on and no policies';
  end if;

  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
    from pg_proc p
   where p.oid in ('public.report_can_view()'::regprocedure, 'public.report_access_list()'::regprocedure,
                   'public.report_access_set(uuid, boolean)'::regprocedure, 'public._who_taught(uuid, date)'::regprocedure,
                   'public.report_attendance(date, date)'::regprocedure)
     and (has_function_privilege('anon', p.oid, 'EXECUTE')
          or not has_function_privilege('authenticated', p.oid, 'EXECUTE')
          or exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
                      where x.grantee = 0 and x.privilege_type = 'EXECUTE'));
  if v_bad is not null then
    raise exception '208 postflight: EXECUTE grants wrong on: %', v_bad;
  end if;

  if exists (select 1 from pg_proc p
              where p.oid in ('public.report_can_view()'::regprocedure, 'public.report_access_list()'::regprocedure,
                              'public.report_access_set(uuid, boolean)'::regprocedure,
                              'public.report_attendance(date, date)'::regprocedure)
                and not p.prosecdef) then
    raise exception '208 postflight: a report function is not SECURITY DEFINER';
  end if;

  raise notice '208 applied (Sydney date %)', (now() at time zone 'Australia/Sydney')::date;
end $$;

commit;
