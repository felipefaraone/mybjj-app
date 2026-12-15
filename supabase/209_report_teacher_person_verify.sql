-- 209_report_teacher_person_verify.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/209_report_teacher_person_verify.sql
-- Run AFTER 209. One transaction ending in ROLLBACK: nothing persists (the grant/revoke in V6
-- is rolled back with it). Every check prints "PASS ..." (NOTICE); the first failure stops with
-- "FAIL ...". INFO lines print the fixtures chosen and the V9 figures. Fixtures are real rows
-- picked by SELECT on the facts each check needs (stated in the query), never by name.
--
-- After 209, 208's verify V5 (covers counted from override rows against classes.instructor_id)
-- no longer matches by design: a person covering their own class through their other staff row
-- is not a cover. V5 below checks the new rule and prints the old count beside it.
--
-- The person rule is recomputed here independently (CTE "pp", not public._staff_persons()):
-- same non-null user_id = same person; key = earliest staff row (created_at, id).

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v209 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v209 (line) values (p_line);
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
  own uuid; own_email text;                 -- an owner (unit_owners row)
  sm_staff uuid; sm uuid; sm_email text;    -- V8: a non-owner staff member, not a report viewer
  mu uuid; mu_email text; mu_ids uuid[];    -- V4/V6: a user with more than one staff row
  mu_key uuid; mu_other uuid; mu_owner boolean;
  v_txt text;
  v_p   jsonb;
  v_from date; v_to date;
  v_n bigint; v_m bigint; v_k bigint;
  v_bad text;
  v_got text;
  r record;
  fns text[] := array['public.report_access_list()', 'public.report_access_set(uuid, boolean)',
                      'public.report_attendance(date, date)', 'public._staff_persons()'];
  f text;
begin
  -- ================================================================ fixtures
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
   order by s.created_at, s.id
   limit 1;
  if sm_staff is null then
    raise exception 'FAIL setup: no live, approved, non-owner staff member without report access';
  end if;
  perform pg_temp.ok('INFO V8 non-viewer staff ' || sm_staff || ' (user ' || sm || ')');

  -- a user with more than one staff row (the earliest such user)
  select s.user_id into mu
    from public.staff s
   where s.user_id is not null
   group by s.user_id
  having count(*) > 1
   order by min(s.created_at), s.user_id
   limit 1;
  if mu is not null then
    select array_agg(s.id order by s.created_at, s.id) into mu_ids from public.staff s where s.user_id = mu;
    mu_key := mu_ids[1];
    mu_other := mu_ids[2];
    select u.email into mu_email from public.users u where u.id = mu;
    mu_owner := exists (select 1 from public.unit_owners uo where uo.user_id = mu)
             or exists (select 1 from public.units un where un.owner_user_id = mu);
    perform pg_temp.ok(format('INFO V4 multi-row user %s, staff rows %s (key %s)', mu, mu_ids, mu_key));
  end if;

  -- the owner's payload
  v_txt := pg_temp.as_val(own, own_email, 'select public.report_attendance(null, null)::text');
  if v_txt is null or v_txt like 'ERR%' then
    raise exception 'FAIL setup: owner report_attendance: %', v_txt;
  end if;
  v_p := v_txt::jsonb;
  v_from := (v_p ->> 'from')::date; v_to := (v_p ->> 'to')::date;
  if v_p -> 'sessions_cols' <> '["date", "class_id", "present", "taught_by", "cover"]'::jsonb then
    raise exception 'FAIL setup: sessions_cols is %', v_p -> 'sessions_cols';
  end if;

  create temp table p_staff on commit drop as
    select (e ->> 'id')::uuid as id, e ->> 'full_name' as full_name from jsonb_array_elements(v_p -> 'staff') e;
  create temp table p_sess on commit drop as
    select (e ->> 0)::date as d, (e ->> 1)::uuid as cid, (e ->> 2)::integer as n,
           (e ->> 3)::uuid as taught_by, (e ->> 4)::boolean as cover
      from jsonb_array_elements(v_p -> 'sessions') e;
  create temp table p_cls on commit drop as
    select (e ->> 'id')::uuid as id, (e ->> 'instructor_id')::uuid as instructor_id
      from jsonb_array_elements(v_p -> 'classes') e;
  -- the person rule, recomputed independently of public._staff_persons()
  create temp table pp on commit drop as
    select s.id as staff_id, s.user_id,
           first_value(s.id) over (partition by s.user_id, case when s.user_id is null then s.id end
                                   order by s.created_at, s.id) as person_id
      from public.staff s;
  -- every session in range, straight from attendance, with _who_taught
  create temp table t_sess on commit drop as
    select x.class_id, x.class_date, public._who_taught(x.class_id, x.class_date) as taught_row
      from (select distinct a.class_id, a.class_date from public.attendance a
             where a.status = 'present' and a.class_id is not null
               and a.class_date between v_from and v_to) x;

  -- ================================================================ V1 one staff entry per user
  select string_agg(x.user_id::text, ', ') into v_bad
    from (select s.user_id
            from p_staff ps
            join public.staff s on s.id = ps.id
           where s.user_id is not null
           group by s.user_id
          having count(*) > 1) x;
  if v_bad is not null then
    raise exception 'FAIL V1: users with more than one staff entry in the payload: %', v_bad;
  end if;
  if exists (select 1 from p_staff ps where not exists (select 1 from pp where pp.person_id = ps.id)) then
    raise exception 'FAIL V1: a staff entry is not a person key';
  end if;
  perform pg_temp.ok(format('PASS V1 %s staff entries, each a person key, no user twice', (select count(*) from p_staff)));

  -- ================================================================ V2 every teacher id is listed
  select count(*) into v_n from p_sess s
   where s.taught_by is not null and not exists (select 1 from p_staff ps where ps.id = s.taught_by);
  select count(*) into v_m from p_cls c
   where c.instructor_id is not null and not exists (select 1 from p_staff ps where ps.id = c.instructor_id);
  if v_n + v_m <> 0 then
    raise exception 'FAIL V2: % sessions.taught_by and % classes.instructor_id not in the staff list', v_n, v_m;
  end if;
  perform pg_temp.ok('PASS V2 every taught_by and instructor_id is in the staff list');

  -- ================================================================ V3 reconcile, exactly
  select coalesce(sum(n), 0), count(*) into v_n, v_k from p_sess;
  select coalesce(sum((e ->> 'count')::bigint), 0) into v_m from jsonb_array_elements(v_p -> 'loose') e;
  if v_n + v_m <> (select count(*) from public.attendance a
                    where a.status = 'present' and a.class_date between v_from and v_to) then
    raise exception 'FAIL V3a: sessions % + loose % does not equal the present rows from % to %', v_n, v_m, v_from, v_to;
  end if;
  if v_k <> (select count(*) from t_sess) then
    raise exception 'FAIL V3b: % sessions in the payload, % distinct class/date with a present row', v_k, (select count(*) from t_sess);
  end if;
  perform pg_temp.ok(format('PASS V3 sessions %s + loose %s = present rows; %s sessions = distinct class/dates', v_n, v_m, v_k));

  -- ================================================================ V4 the multi-row person
  if mu is null then
    perform pg_temp.ok('PASS V4 SKIP: no user has more than one staff row');
  else
    select count(*) into v_n from p_staff ps where ps.id = any(mu_ids);
    perform pg_temp.expect('V4a one staff entry for the multi-row user', v_n::text, '1');
    perform pg_temp.expect('V4b that entry is the key (earliest row)',
      (select ps.id::text from p_staff ps where ps.id = any(mu_ids)), mu_key::text);
    select count(*) into v_n from p_sess s where s.taught_by = mu_key;
    select count(*) into v_m from t_sess t where t.taught_row = any(mu_ids);
    perform pg_temp.ok(format('INFO V4 sessions taught per staff row: %s',
      (select string_agg(x.id || '=' || (select count(*) from t_sess t where t.taught_row = x.id), ', ')
         from unnest(mu_ids) x(id))));
    if v_n <> v_m then
      raise exception 'FAIL V4c: payload credits % sessions to the person, _who_taught gives % on their staff rows', v_n, v_m;
    end if;
    perform pg_temp.ok(format('PASS V4c %s sessions credited to the person = _who_taught on any of their rows', v_n));
  end if;

  -- ================================================================ V5 covers
  select count(*) into v_n from p_sess s where s.cover;
  select count(*) into v_m
    from t_sess t
    join public.classes c on c.id = t.class_id
    left join pp tp on tp.staff_id = t.taught_row
    left join pp sp on sp.staff_id = c.instructor_id
   where t.taught_row is not null
     and coalesce(tp.person_id, t.taught_row) is distinct from coalesce(sp.person_id, c.instructor_id);
  -- 208's rule, for comparison
  select count(distinct (e.class_id, e.exception_date)) into v_k
    from public.class_exceptions e
    join public.classes c on c.id = e.class_id
   where e.kind = 'instructor_override'
     and e.exception_date between v_from and v_to
     and e.substitute_instructor_id is not null
     and e.substitute_instructor_id is distinct from c.instructor_id
     and exists (select 1 from public.attendance a
                  where a.status = 'present' and a.class_id = e.class_id and a.class_date = e.exception_date);
  perform pg_temp.ok(format('INFO V5 covers: payload %s, by person (this script) %s, under 208''s rule %s', v_n, v_m, v_k));
  if v_n <> v_m then
    raise exception 'FAIL V5: payload has % covers, the person rule gives %', v_n, v_m;
  end if;
  perform pg_temp.ok(format('PASS V5 covers %s (208''s rule would give %s)', v_n, v_k));

  -- ================================================================ V6 access by person
  if mu is null then
    perform pg_temp.ok('PASS V6 SKIP: no user has more than one staff row');
  elsif mu_owner then
    perform pg_temp.ok('PASS V6 SKIP: the multi-row user ' || mu || ' is an owner (always sees the report)');
  elsif mu_email is null then
    perform pg_temp.ok('PASS V6 SKIP: the multi-row user ' || mu || ' has no users row');
  else
    perform pg_temp.ok(format('INFO V6 viewer rows of the person before: %s',
      (select count(*) from public.report_viewers rv where rv.staff_id = any(mu_ids))));
    perform pg_temp.expect('V6a owner grants through the second staff row',
      pg_temp.as_val(own, own_email, format('select public.report_access_set(%L, true)::text', mu_other)), 'true');
    perform pg_temp.expect('V6b access list: one row for the person',
      pg_temp.as_val(own, own_email, format('select count(*)::text from public.report_access_list() where staff_id = any(%L::uuid[])', mu_ids)), '1');
    perform pg_temp.expect('V6c that row is the person key and can_view',
      pg_temp.as_val(own, own_email, format('select staff_id || '' '' || can_view from public.report_access_list() where staff_id = any(%L::uuid[])', mu_ids)),
      mu_key || ' true');
    perform pg_temp.expect('V6d the person''s login passes report_can_view',
      pg_temp.as_val(mu, mu_email, 'select public.report_can_view()::text'), 'true');
    perform pg_temp.expect('V6e owner revokes through the OTHER staff row (the key)',
      pg_temp.as_val(own, own_email, format('select public.report_access_set(%L, false)::text', mu_key)), 'false');
    perform pg_temp.expect('V6f no viewer row of the person remains',
      (select count(*)::text from public.report_viewers rv where rv.staff_id = any(mu_ids)), '0');
  end if;

  -- ================================================================ V7 single-row staff unaffected
  v_n := 0;
  for r in
    select t.taught_row as id, count(*) as want
      from t_sess t
     where t.taught_row is not null
       and (select count(*) from public.staff s2
             where s2.id = t.taught_row
                or (s2.user_id is not null
                    and s2.user_id = (select s3.user_id from public.staff s3 where s3.id = t.taught_row))) = 1
     group by t.taught_row
     order by count(*) desc, t.taught_row
     limit 5
  loop
    select count(*) into v_m from p_sess s where s.taught_by = r.id;
    if v_m <> r.want then
      raise exception 'FAIL V7: staff % taught % sessions (_who_taught), payload %', r.id, r.want, v_m;
    end if;
    v_n := v_n + 1;
    perform pg_temp.ok(format('INFO V7 staff %s: %s sessions', r.id, r.want));
  end loop;
  if v_n = 0 then
    raise exception 'FAIL V7 setup: no single-row staff member taught in range';
  end if;
  perform pg_temp.ok(format('PASS V7 %s single-row teachers: payload sessions = _who_taught', v_n));

  -- ================================================================ V8 no access for a non-viewer, none for anon
  perform pg_temp.expect_like('V8a non-viewer staff report_attendance',
    pg_temp.as_val(sm, sm_email, 'select public.report_attendance(null, null)::text'), 'ERR 42501%');
  perform pg_temp.expect_like('V8b non-viewer staff report_access_list',
    pg_temp.as_val(sm, sm_email, 'select count(*)::text from public.report_access_list()'), 'ERR 42501%');
  foreach f in array fns loop
    if has_function_privilege('anon', f, 'EXECUTE') then
      raise exception 'FAIL V8c: anon can execute %', f;
    end if;
  end loop;
  if has_function_privilege('authenticated', 'public._staff_persons()', 'EXECUTE') then
    raise exception 'FAIL V8c: authenticated can call the internal helper';
  end if;
  begin
    execute 'set local role anon';
    execute 'select public.report_attendance(null, null)::text' into v_got;
    execute 'reset role';
    raise exception 'FAIL V8d: anon called report_attendance';
  exception when insufficient_privilege then
    execute 'reset role';
  end;
  perform pg_temp.ok('PASS V8 non-viewer gets 42501; anon has no EXECUTE; the helper is internal');

  -- ================================================================ V9 information
  perform pg_temp.ok(format('INFO V9 people in the staff list %s, standing for %s staff rows; payload %s bytes',
    (select count(*) from p_staff),
    (select count(*) from pp where pp.person_id in (select id from p_staff)),
    octet_length(v_p::text)));
end $$;

select n, line from v209 order by n;

rollback;
