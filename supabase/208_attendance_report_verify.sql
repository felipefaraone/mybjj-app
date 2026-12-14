-- 208_attendance_report_verify.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/208_attendance_report_verify.sql
-- Run AFTER 208. One transaction ending in ROLLBACK: nothing persists (the grant/revoke in V8
-- is rolled back with it). Every check prints "PASS ..." (NOTICE); the first failure stops
-- with "FAIL ...". INFO lines print the fixtures chosen and the V9 figures.
-- Fixtures are real rows picked by SELECT on the facts each check needs (stated in the query),
-- never by name.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v208 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v208 (line) values (p_line);
  raise notice '%', p_line;
end $f$;
create function pg_temp.v_as(p uuid, e text) returns void language plpgsql as $f$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', p::text, 'role', 'authenticated', 'email', e)::text, true);
  execute 'set local role authenticated';
end $f$;
create function pg_temp.v_reset() returns void language plpgsql as $f$
begin
  execute 'reset role';
  perform set_config('request.jwt.claims', '', true);
end $f$;
-- a query as a user: its single text result, or "ERR <sqlstate> <message>"
create function pg_temp.as_val(u uuid, e text, q text) returns text language plpgsql as $f$
declare v text;
begin
  begin
    perform pg_temp.v_as(u, e);
    execute q into v;
    perform pg_temp.v_reset();
    return v;
  exception when others then
    perform pg_temp.v_reset();
    return 'ERR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
create function pg_temp.expect(tag text, got text, want text) returns void language plpgsql as $f$
begin
  if got is distinct from want then
    raise exception 'FAIL %: expected %, got %', tag, want, got;
  end if;
  perform pg_temp.ok('PASS ' || tag || '  [' || coalesce(got, 'null') || ']');
end $f$;
create function pg_temp.expect_like(tag text, got text, pat text) returns void language plpgsql as $f$
begin
  if got is null or got not like pat then
    raise exception 'FAIL %: expected %, got %', tag, pat, left(coalesce(got, 'null'), 300);
  end if;
  perform pg_temp.ok('PASS ' || tag || '  [' || left(got, 80) || ']');
end $f$;

do $$
declare
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  fns     text[] := array['public.report_can_view()', 'public.report_access_list()',
                          'public.report_access_set(uuid, boolean)', 'public._who_taught(uuid, date)',
                          'public.report_attendance(date, date)'];
  f       text;
  -- fixtures
  stu uuid; stu_email text;                 -- V1: a student, no staff row, owns nothing
  own uuid; own_email text;                 -- V2..: an owner (unit_owners row)
  sm_staff uuid; sm uuid; sm_email text;    -- V8: a non-owner staff member, not a report viewer
  -- payload
  v_txt  text;
  v_p    jsonb;
  v_from date; v_to date; v_floor date;
  v_got  text;
  v_n    bigint; v_m bigint; v_k bigint;
  v_ids  text[];
  v_bad  text;
  r      record;
  v_month date;
begin
  -- ================================================================ fixtures
  select u.id, u.email into stu, stu_email
    from public.users u
   where u.role = 'student' and u.status = 'approved'
     and not exists (select 1 from public.staff s where s.user_id = u.id)            -- not staff
     and not exists (select 1 from public.unit_owners uo where uo.user_id = u.id)    -- owns nothing
     and not exists (select 1 from public.units un where un.owner_user_id = u.id)    -- (legacy owner column)
   order by u.created_at, u.id
   limit 1;
  if stu is null then
    raise exception 'FAIL setup: no approved student without a staff row and without ownership';
  end if;
  perform pg_temp.ok('INFO V1 student user ' || stu);

  select u.id, u.email into own, own_email
    from public.users u
   where exists (select 1 from public.unit_owners uo where uo.user_id = u.id)        -- owns a unit
   order by u.created_at, u.id
   limit 1;
  if own is null then
    raise exception 'FAIL setup: no user with a unit_owners row';
  end if;
  perform pg_temp.ok('INFO owner user ' || own);

  select s.id, u.id, u.email into sm_staff, sm, sm_email
    from public.staff s
    join public.users u on u.id = s.user_id
   where s.active is not false                                                      -- live staff row
     and u.status = 'approved'
     and not exists (select 1 from public.unit_owners uo where uo.user_id = u.id)    -- not an owner
     and not exists (select 1 from public.units un where un.owner_user_id = u.id)
     and not exists (select 1 from public.report_viewers rv                          -- no viewer row on
                       join public.staff s2 on s2.id = rv.staff_id                   -- any staff row of
                      where s2.user_id = u.id)                                       -- this login
     and (select count(*) from public.staff s3 where s3.user_id = u.id) = 1          -- one staff row
   order by s.created_at, s.id
   limit 1;
  if sm_staff is null then
    raise exception 'FAIL setup: no live, approved, non-owner staff member with one staff row and no report access';
  end if;
  perform pg_temp.ok('INFO V8 staff ' || sm_staff || ' (user ' || sm || ')');

  -- ================================================================ V1 a student: no access; anon: no EXECUTE
  perform pg_temp.expect('V1a student report_can_view',
    pg_temp.as_val(stu, stu_email, 'select public.report_can_view()::text'), 'false');
  perform pg_temp.expect_like('V1b student report_attendance',
    pg_temp.as_val(stu, stu_email, 'select public.report_attendance(null, null)::text'), 'ERR 42501%');
  perform pg_temp.expect_like('V1c student report_access_list',
    pg_temp.as_val(stu, stu_email, 'select count(*)::text from public.report_access_list()'), 'ERR 42501%');
  perform pg_temp.expect_like('V1d student report_access_set',
    pg_temp.as_val(stu, stu_email, format('select public.report_access_set(%L, true)::text', sm_staff)), 'ERR 42501%');
  foreach f in array fns loop
    if has_function_privilege('anon', f, 'EXECUTE') then
      raise exception 'FAIL V1e: anon can execute %', f;
    end if;
    if exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
                where p.oid = f::regprocedure and x.grantee = 0 and x.privilege_type = 'EXECUTE') then
      raise exception 'FAIL V1e: PUBLIC can execute %', f;
    end if;
  end loop;
  begin
    execute 'set local role anon';
    execute 'select public.report_attendance(null, null)::text' into v_got;
    execute 'reset role';
    raise exception 'FAIL V1e: anon called report_attendance';
  exception when insufficient_privilege then
    execute 'reset role';
  end;
  perform pg_temp.ok('PASS V1e anon has no EXECUTE on the 5 functions, PUBLIC none');

  -- ================================================================ V2 owner payload, every key
  perform pg_temp.expect('V2a owner report_can_view',
    pg_temp.as_val(own, own_email, 'select public.report_can_view()::text'), 'true');
  v_txt := pg_temp.as_val(own, own_email, 'select public.report_attendance(null, null)::text');
  if v_txt is null or v_txt like 'ERR%' then
    raise exception 'FAIL V2: owner report_attendance: %', v_txt;
  end if;
  v_p := v_txt::jsonb;
  select string_agg(k, ', ') into v_bad
    from unnest(array['from', 'to', 'floor', 'today', 'units', 'classes', 'staff', 'sessions',
                      'sessions_cols', 'loose', 'gaps', 'people']) k
   where not (v_p ? k);
  if v_bad is not null then
    raise exception 'FAIL V2: payload is missing key(s): %', v_bad;
  end if;
  if not (v_p -> 'people' ? 'week' and v_p -> 'people' ? 'month' and v_p -> 'people' ? 'quarter') then
    raise exception 'FAIL V2: people is missing week / month / quarter';
  end if;
  if v_p -> 'sessions_cols' <> '["date", "class_id", "present", "taught_by", "cover"]'::jsonb then
    raise exception 'FAIL V2: sessions_cols is %', v_p -> 'sessions_cols';
  end if;
  v_from := (v_p ->> 'from')::date; v_to := (v_p ->> 'to')::date; v_floor := (v_p ->> 'floor')::date;
  if (v_p ->> 'today')::date <> v_today or v_to <> v_today or v_from <> v_floor
     or extract(isodow from v_floor) <> 1 then
    raise exception 'FAIL V2: dates from % to % floor % today % (Sydney today %)',
      v_from, v_to, v_floor, v_p ->> 'today', v_today;
  end if;
  perform pg_temp.ok('PASS V2 owner payload has every key; from = floor (a Monday), to = today');

  -- floor and today clamp a wider request
  v_txt := pg_temp.as_val(own, own_email,
    format('select public.report_attendance(%L, %L)::text', v_floor - 400, v_today + 30));
  if v_txt is null or v_txt like 'ERR%' then
    raise exception 'FAIL V2b: owner report_attendance(floor - 400, today + 30): %', v_txt;
  end if;
  perform pg_temp.expect('V2b clamped request',
    (v_txt::jsonb ->> 'from') || ' ' || (v_txt::jsonb ->> 'to'), v_floor || ' ' || v_today);

  -- ================================================================ V3 reconcile, exactly
  select coalesce(sum((e ->> 2)::bigint), 0) into v_n from jsonb_array_elements(v_p -> 'sessions') e;
  select coalesce(sum((e ->> 'count')::bigint), 0) into v_m from jsonb_array_elements(v_p -> 'loose') e;
  select count(*) into v_k from public.attendance a
   where a.status = 'present' and a.class_date between v_from and v_to;
  if v_n + v_m <> v_k then
    raise exception 'FAIL V3: sessions % + loose % = %, present rows % (from % to %)', v_n, v_m, v_n + v_m, v_k, v_from, v_to;
  end if;
  perform pg_temp.ok(format('PASS V3 sessions %s + loose %s = present rows %s', v_n, v_m, v_k));
  -- nothing dated after today
  if exists (select 1 from jsonb_array_elements(v_p -> 'sessions') e where (e ->> 0)::date > v_today)
     or exists (select 1 from jsonb_array_elements(v_p -> 'loose') e where (e ->> 'date')::date > v_today)
     or exists (select 1 from jsonb_array_elements(v_p -> 'gaps') e where (e ->> 1)::date > v_today)
     or exists (select 1 from jsonb_array_elements(v_p -> 'classes') e where (e ->> 'first_marked')::date > v_today) then
    raise exception 'FAIL V3b: a date after today is in the payload';
  end if;
  perform pg_temp.ok('PASS V3b no date after today');

  -- ================================================================ V4 no student identifier
  select array_agg(x.sid) into v_ids
    from (select distinct a.student_id::text as sid
            from public.attendance a
           where a.status = 'present' and a.class_date between v_from and v_to
           order by 1 limit 50) x;
  if coalesce(array_length(v_ids, 1), 0) = 0 then
    raise exception 'FAIL V4 setup: no present rows in range';
  end if;
  v_txt := v_p::text;
  select count(*) into v_n from unnest(v_ids) s where position(s in v_txt) > 0;
  if v_n <> 0 then
    raise exception 'FAIL V4: % of % sampled student ids appear in the payload', v_n, array_length(v_ids, 1);
  end if;
  if v_txt ~* '"[^"]*student[^"]*"\s*:' then
    raise exception 'FAIL V4: the payload has a key named like student';
  end if;
  perform pg_temp.ok(format('PASS V4 none of %s sampled student ids, no student key', array_length(v_ids, 1)));

  -- ================================================================ V5 covers
  select count(*) into v_n from jsonb_array_elements(v_p -> 'sessions') e where (e ->> 4)::boolean;
  select count(distinct (e.class_id, e.exception_date)), count(*) into v_m, v_k
    from public.class_exceptions e
    join public.classes c on c.id = e.class_id
   where e.kind = 'instructor_override'
     and e.exception_date between v_from and v_to
     and e.substitute_instructor_id is not null
     and e.substitute_instructor_id is distinct from c.instructor_id
     and exists (select 1 from public.attendance a
                  where a.status = 'present' and a.class_id = e.class_id and a.class_date = e.exception_date);
  perform pg_temp.ok(format('INFO V5 override rows %s, distinct class/date %s', v_k, v_m));
  if v_n <> v_m then
    raise exception 'FAIL V5a: % sessions with cover, % override class/dates with a different substitute and a present row', v_n, v_m;
  end if;
  perform pg_temp.ok(format('PASS V5a covers %s', v_n));

  select e.class_id, e.exception_date, e.substitute_instructor_id into r
    from public.class_exceptions e
    join public.classes c on c.id = e.class_id
   where e.kind = 'instructor_override'
     and e.exception_date between v_from and v_to
     and e.substitute_instructor_id is not null
     and e.substitute_instructor_id is distinct from c.instructor_id                 -- a real cover
     and exists (select 1 from public.attendance a                                   -- that was marked
                  where a.status = 'present' and a.class_id = e.class_id and a.class_date = e.exception_date)
     and (select count(*) from public.class_exceptions e2                            -- the only override
           where e2.kind = 'instructor_override'                                     -- that class/date
             and e2.class_id = e.class_id and e2.exception_date = e.exception_date) = 1
   order by e.exception_date desc, e.class_id
   limit 1;
  if not found then
    raise exception 'FAIL V5b setup: no single instructor_override with a different substitute and a present row in range';
  end if;
  perform pg_temp.ok('INFO V5b override class ' || r.class_id || ' on ' || r.exception_date);
  select e ->> 3 into v_got from jsonb_array_elements(v_p -> 'sessions') e
   where e ->> 1 = r.class_id::text and (e ->> 0)::date = r.exception_date;
  perform pg_temp.expect('V5b taught_by is the substitute', v_got, r.substitute_instructor_id::text);

  -- ================================================================ V6 gaps
  with g as (
    select (e ->> 0)::uuid as cid, (e ->> 1)::date as d from jsonb_array_elements(v_p -> 'gaps') e
  ), k as (
    select (x ->> 'id')::uuid as id, (x ->> 'first_marked')::date as fm, (x ->> 'ends_on')::date as eo,
           (x ->> 'day_of_week')::integer as dow
      from jsonb_array_elements(v_p -> 'classes') x
  ), s as (
    select (e ->> 1)::uuid as cid, (e ->> 0)::date as d from jsonb_array_elements(v_p -> 'sessions') e
  )
  select count(*)                                                                   as total,
         count(*) filter (where exists (select 1 from s where s.cid = g.cid and s.d = g.d))  as on_session,
         count(*) filter (where exists (select 1 from public.attendance a
                                         where a.status = 'present' and a.class_id = g.cid and a.class_date = g.d)) as has_present,
         count(*) filter (where exists (select 1 from public.class_exceptions e
                                         where e.kind = 'cancelled' and e.class_id = g.cid and e.exception_date = g.d)) as cancelled,
         count(*) filter (where exists (select 1 from public.class_exceptions e join public.classes c on c.id = g.cid
                                         where e.kind = 'closed' and e.unit_id = c.unit_id and e.exception_date = g.d)) as closed,
         count(*) filter (where k.id is null or k.fm is null or g.d < k.fm)          as before_first,
         count(*) filter (where k.eo is not null and g.d > k.eo)                     as after_end,
         count(*) filter (where g.d > v_today)                                       as after_today,
         count(*) filter (where g.d < v_from or g.d > v_to)                          as out_of_range,
         count(*) filter (where extract(dow from g.d)::integer <> k.dow)             as wrong_day
    into r
    from g left join k on k.id = g.cid;
  if r.on_session + r.has_present + r.cancelled + r.closed + r.before_first + r.after_end
     + r.after_today + r.out_of_range + r.wrong_day <> 0 then
    raise exception 'FAIL V6: gaps % — on a session %, with a present row %, cancelled %, closed day %, before first_marked %, after ends_on %, after today %, out of range %, wrong weekday %',
      r.total, r.on_session, r.has_present, r.cancelled, r.closed, r.before_first, r.after_end,
      r.after_today, r.out_of_range, r.wrong_day;
  end if;
  perform pg_temp.ok(format('PASS V6 %s gaps, none on a session, cancelled or closed day, none outside first_marked..ends_on/today', r.total));

  -- ================================================================ V7 people, one full month
  select m::date into v_month
    from generate_series(date_trunc('month', v_from::timestamp), v_to::timestamp, interval '1 month') m
   where m::date >= v_from
     and (m + interval '1 month' - interval '1 day')::date <= v_to
   order by m
   limit 1;
  if v_month is null then
    raise exception 'FAIL V7 setup: no full calendar month between % and %', v_from, v_to;
  end if;
  select count(distinct a.student_id) into v_n
    from public.attendance a
   where a.status = 'present'
     and a.class_date between v_month and (v_month + interval '1 month' - interval '1 day')::date;
  select (e ->> 3)::bigint into v_m
    from jsonb_array_elements(v_p -> 'people' -> 'month') e
   where e ->> 0 = v_month::text and jsonb_typeof(e -> 1) = 'null' and e ->> 2 = 'everyone';
  if v_m is distinct from v_n then
    raise exception 'FAIL V7: % everyone/both units: payload %, distinct present students %', v_month, v_m, v_n;
  end if;
  perform pg_temp.ok(format('PASS V7 %s everyone, both units: %s people', to_char(v_month, 'YYYY-MM'), v_n));

  -- ================================================================ V8 access grant / revoke
  perform pg_temp.expect_like('V8a staff before grant: report_attendance',
    pg_temp.as_val(sm, sm_email, 'select public.report_attendance(null, null)::text'), 'ERR 42501%');
  perform pg_temp.expect('V8b owner grants',
    pg_temp.as_val(own, own_email, format('select public.report_access_set(%L, true)::text', sm_staff)), 'true');
  perform pg_temp.expect('V8c owner grants again (idempotent)',
    pg_temp.as_val(own, own_email, format('select public.report_access_set(%L, true)::text', sm_staff)), 'true');
  perform pg_temp.expect('V8d one viewer row',
    (select count(*)::text from public.report_viewers where staff_id = sm_staff), '1');
  perform pg_temp.expect('V8e access list shows the grant',
    pg_temp.as_val(own, own_email, format('select can_view::text from public.report_access_list() where staff_id = %L', sm_staff)), 'true');
  perform pg_temp.expect('V8f staff report_can_view after grant',
    pg_temp.as_val(sm, sm_email, 'select public.report_can_view()::text'), 'true');
  perform pg_temp.expect_like('V8g staff report_attendance after grant',
    pg_temp.as_val(sm, sm_email, 'select (public.report_attendance(null, null) ->> ''floor'')'), '____-__-__');
  perform pg_temp.expect_like('V8h viewer cannot manage access (set)',
    pg_temp.as_val(sm, sm_email, format('select public.report_access_set(%L, true)::text', sm_staff)), 'ERR 42501%');
  perform pg_temp.expect_like('V8i viewer cannot manage access (list)',
    pg_temp.as_val(sm, sm_email, 'select count(*)::text from public.report_access_list()'), 'ERR 42501%');
  perform pg_temp.expect('V8j owner revokes',
    pg_temp.as_val(own, own_email, format('select public.report_access_set(%L, false)::text', sm_staff)), 'false');
  perform pg_temp.expect('V8k owner revokes again (idempotent)',
    pg_temp.as_val(own, own_email, format('select public.report_access_set(%L, false)::text', sm_staff)), 'false');
  perform pg_temp.expect('V8l staff report_can_view after revoke',
    pg_temp.as_val(sm, sm_email, 'select public.report_can_view()::text'), 'false');
  perform pg_temp.expect_like('V8m staff report_attendance after revoke',
    pg_temp.as_val(sm, sm_email, 'select public.report_attendance(null, null)::text'), 'ERR 42501%');
  perform pg_temp.expect_like('V8n non-owner staff report_access_set',
    pg_temp.as_val(sm, sm_email, format('select public.report_access_set(%L, true)::text', sm_staff)), 'ERR 42501%');

  -- ================================================================ V9 information
  perform pg_temp.ok(format('INFO V9 floor %s, today %s, sessions %s, gaps %s, loose rows %s, payload %s bytes',
    v_floor, v_today,
    jsonb_array_length(v_p -> 'sessions'), jsonb_array_length(v_p -> 'gaps'),
    jsonb_array_length(v_p -> 'loose'), octet_length(v_p::text)));
end $$;

select n, line from v208 order by n;

rollback;
