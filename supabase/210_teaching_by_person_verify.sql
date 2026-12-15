-- 210_teaching_by_person_verify.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/210_teaching_by_person_verify.sql
-- Run AFTER 210. One transaction ending in ROLLBACK: nothing persists. Every check prints
-- "PASS ..." (NOTICE); the first failure stops with "FAIL ...". INFO lines print the fixtures
-- chosen. Fixtures are real rows picked by SELECT on the facts each check needs, never by name.
--
-- The pre-210 definitions are recreated below as pg_temp.old_teaching_* (bodies verbatim from
-- 128 / 115 / 116, only the name changed) so V3 can compare old and new in this transaction.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v210 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v210 (line) values (p_line);
  raise notice '%', p_line;
end $f$;
-- a query as a signed-in user (role authenticated + JWT sub): its text result, or "ERR <sqlstate> <message>"
create function pg_temp.as_val(u uuid, q text) returns text language plpgsql as $f$
declare v text;
begin
  begin
    perform set_config('request.jwt.claims', json_build_object('sub', u::text, 'role', 'authenticated')::text, true);
    execute 'set local role authenticated';
    execute q into v;
    execute 'reset role';
    perform set_config('request.jwt.claims', '', true);
    return v;
  exception when others then
    execute 'reset role';
    perform set_config('request.jwt.claims', '', true);
    return 'ERR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
-- the same, keeping this session's role (for the pg_temp copies, which only the session can see)
create function pg_temp.as_sub(u uuid, q text) returns text language plpgsql as $f$
declare v text;
begin
  begin
    perform set_config('request.jwt.claims', json_build_object('sub', u::text, 'role', 'authenticated')::text, true);
    execute q into v;
    perform set_config('request.jwt.claims', '', true);
    return v;
  exception when others then
    perform set_config('request.jwt.claims', '', true);
    return 'ERR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
create function pg_temp.expect(tag text, got text, want text) returns void language plpgsql as $f$
begin
  if got is distinct from want then
    raise exception 'FAIL %: expected %, got %', tag, want, got;
  end if;
  perform pg_temp.ok('PASS ' || tag || '  [' || left(coalesce(got, 'null'), 80) || ']');
end $f$;
-- one function call as text, rows in the order the function returns them
create function pg_temp.q(f text, sid uuid, since date) returns text language sql as $f$
  select case f
    when 'stats'  then format('select coalesce(string_agg(t::text, %L), %L) from %s(%L, %L) t', ';', '', '{s}teaching_stats', sid, since)
    when 'recent' then format('select coalesce(string_agg(t::text, %L order by o), %L) from %s(%L, 20) with ordinality t(d, tm, u, o)', ';', '', '{s}teaching_recent', sid)
    when 'all'    then format('select coalesce(string_agg(t::text, %L order by o), %L) from %s(%L, %L) with ordinality t(d, tm, u, o)', ';', '', '{s}teaching_all', sid, since)
  end
$f$;

-- ---------------------------------------------------------------- the pre-210 definitions
create function pg_temp.old_teaching_stats(p_staff_id uuid, p_since date)
 returns table(taught integer, gi integer, nogi integer, mixed integer,
               weeks numeric, weekly numeric)
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
begin
  if p_staff_id is null
     or p_staff_id <> (select s.id from public.staff s where s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these teaching stats' using errcode = '42501';
  end if;

  return query
  with aulas as (
    -- Scheduled to teach it, and nobody else covered that day.
    select distinct a.class_date, a.class_id, c.uniform
    from public.attendance a
    join public.classes c on c.id = a.class_id
    where c.instructor_id = p_staff_id
      and a.class_date >= p_since
      and not exists (
        select 1 from public.class_exceptions e
         where e.kind = 'instructor_override'
           and e.class_id = a.class_id
           and e.exception_date = a.class_date
           and e.substitute_instructor_id is distinct from p_staff_id)

    union

    -- Covered someone else's class. UNION, not UNION ALL: being both the
    -- template instructor and the recorded substitute on the same day is one
    -- class, not two.
    select distinct e.exception_date as class_date, e.class_id, c.uniform
    from public.class_exceptions e
    join public.classes c on c.id = e.class_id
    where e.kind = 'instructor_override'
      and e.substitute_instructor_id = p_staff_id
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

create function pg_temp.old_teaching_recent(p_staff_id uuid, p_limit int default 20)
returns table(class_date date, class_time text, uniform text)
language plpgsql stable security definer set search_path to 'public'
as $function$
begin
  if p_staff_id is null
     or p_staff_id <> (select s.id from public.staff s where s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these taught classes' using errcode = '42501';
  end if;
  return query
  select distinct a.class_date, a.class_time, c.uniform
  from public.attendance a
  join public.classes c on c.id = a.class_id
  where c.instructor_id = p_staff_id
  order by a.class_date desc, a.class_time desc
  limit greatest(p_limit, 1);
end;
$function$;

create function pg_temp.old_teaching_all(p_staff_id uuid, p_since date default null)
returns table(class_date date, class_time text, uniform text)
language plpgsql stable security definer set search_path to 'public'
as $function$
begin
  if p_staff_id is null
     or p_staff_id <> (select s.id from public.staff s where s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these taught classes' using errcode = '42501';
  end if;
  return query
  select distinct a.class_date, a.class_time, c.uniform
  from public.attendance a
  join public.classes c on c.id = a.class_id
  where c.instructor_id = p_staff_id
    and (p_since is null or a.class_date >= p_since)
  order by a.class_date desc, a.class_time desc
  limit 500;
end;
$function$;

do $$
declare
  v_since date := current_date - 730;                 -- two years: wider than any card window
  f text;
  sid uuid;
  mu uuid; mu_ids uuid[];                            -- a user with more than one staff row
  other_sid uuid;                                    -- a staff row of another user
  stu uuid;                                          -- a user with no staff row
  v_res text[]; v_old text; v_new text;
  v_n bigint; v_m bigint;
  r record;
  fns text[] := array['public.teaching_stats(uuid, date)', 'public.teaching_recent(uuid, integer)',
                      'public.teaching_all(uuid, date)', 'public._staff_persons()'];
begin
  -- ================================================================ fixtures
  select s.user_id into mu
    from public.staff s
   where s.user_id is not null
   group by s.user_id
  having count(*) > 1
   order by min(s.created_at), s.user_id
   limit 1;
  if mu is null then
    raise exception 'FAIL setup: no user has more than one staff row (V1, V2, V4 need one)';
  end if;
  select array_agg(s.id order by s.created_at, s.id) into mu_ids from public.staff s where s.user_id = mu;
  perform pg_temp.ok(format('INFO multi-row user %s, staff rows %s', mu, mu_ids));

  select s.id into other_sid from public.staff s
   where s.user_id is distinct from mu
   order by s.created_at, s.id limit 1;
  select u.id into stu from public.users u
   where not exists (select 1 from public.staff s where s.user_id = u.id)
   order by u.created_at, u.id limit 1;
  perform pg_temp.ok(format('INFO V4 other staff row %s; user with no staff row %s', other_sid, stu));

  -- the bug, on the old definition
  perform pg_temp.ok('INFO old teaching_stats as the multi-row user: '
    || left(pg_temp.as_sub(mu, replace(pg_temp.q('stats', mu_ids[1], v_since), '{s}', 'pg_temp.old_')), 90));

  -- ================================================================ V1 multi-row user, every staff id
  foreach f in array array['stats', 'recent', 'all'] loop
    v_res := array[]::text[];
    foreach sid in array mu_ids loop
      v_new := pg_temp.as_val(mu, replace(pg_temp.q(f, sid, v_since), '{s}', 'public.'));
      if v_new like 'ERR%' then
        raise exception 'FAIL V1 %: staff id % as its user: %', f, sid, v_new;
      end if;
      v_res := v_res || v_new;
    end loop;
    if exists (select 1 from unnest(v_res) x where x is distinct from v_res[1]) then
      raise exception 'FAIL V1 %: the staff ids give different results: %', f, v_res;
    end if;
    perform pg_temp.ok(format('PASS V1 %s: %s staff ids, no error, identical results  [%s]',
      f, array_length(mu_ids, 1), left(v_res[1], 60)));
  end loop;

  -- ================================================================ V2 taught, counted independently
  select count(*) into v_n
    from (select a.class_id, a.class_date
            from public.attendance a
            join public.classes c on c.id = a.class_id
           where c.instructor_id = any(mu_ids)
             and a.class_date >= v_since
             and not exists (select 1 from public.class_exceptions e
                              where e.kind = 'instructor_override'
                                and e.class_id = a.class_id and e.exception_date = a.class_date
                                and (e.substitute_instructor_id is null
                                     or e.substitute_instructor_id <> all(mu_ids)))
          union
          select e.class_id, e.exception_date
            from public.class_exceptions e
            join public.classes c on c.id = e.class_id
           where e.kind = 'instructor_override'
             and e.substitute_instructor_id = any(mu_ids)
             and e.exception_date >= v_since) x;
  v_m := pg_temp.as_val(mu, format('select taught::text from public.teaching_stats(%L, %L)', mu_ids[1], v_since))::bigint;
  perform pg_temp.expect('V2 multi-row user teaching_stats.taught = independent count', v_m::text, v_n::text);

  -- ================================================================ V3 single-row staff: old = new
  v_n := 0;
  for r in
    select s.id, s.user_id
      from public.staff s
     where s.user_id is not null
       and (select count(*) from public.staff s2 where s2.user_id = s.user_id) = 1      -- one staff row
       and (exists (select 1 from public.classes c join public.attendance a on a.class_id = c.id
                     where c.instructor_id = s.id)                                     -- taught (scheduled)
            or exists (select 1 from public.class_exceptions e
                        where e.kind = 'instructor_override' and e.substitute_instructor_id = s.id))
     order by s.created_at, s.id
     limit 5
  loop
    foreach f in array array['stats', 'recent', 'all'] loop
      v_old := pg_temp.as_sub(r.user_id, replace(pg_temp.q(f, r.id, v_since), '{s}', 'pg_temp.old_'));
      v_new := pg_temp.as_sub(r.user_id, replace(pg_temp.q(f, r.id, v_since), '{s}', 'public.'));
      if v_old is distinct from v_new or v_new like 'ERR%' then
        raise exception 'FAIL V3 % staff %: old [%] new [%]', f, r.id, left(v_old, 200), left(v_new, 200);
      end if;
      -- a shorter window too (the card's), for teaching_stats and teaching_all
      if f <> 'recent' then
        v_old := pg_temp.as_sub(r.user_id, replace(pg_temp.q(f, r.id, current_date - 30), '{s}', 'pg_temp.old_'));
        v_new := pg_temp.as_sub(r.user_id, replace(pg_temp.q(f, r.id, current_date - 30), '{s}', 'public.'));
        if v_old is distinct from v_new then
          raise exception 'FAIL V3 % staff % (30 days): old [%] new [%]', f, r.id, left(v_old, 200), left(v_new, 200);
        end if;
      end if;
    end loop;
    v_n := v_n + 1;
    perform pg_temp.ok(format('INFO V3 staff %s: stats [%s]', r.id,
      left(pg_temp.as_sub(r.user_id, replace(pg_temp.q('stats', r.id, v_since), '{s}', 'public.')), 50)));
  end loop;
  if v_n = 0 then
    raise exception 'FAIL V3 setup: no single-row staff member who taught';
  end if;
  perform pg_temp.ok(format('PASS V3 %s single-row staff: the three functions return exactly what they did', v_n));

  -- ================================================================ V4 someone else's staff id
  foreach f in array array['stats', 'recent', 'all'] loop
    v_new := pg_temp.as_val(mu, replace(pg_temp.q(f, other_sid, v_since), '{s}', 'public.'));
    if v_new not like 'ERR 42501%' then
      raise exception 'FAIL V4 %: the multi-row user read staff % : %', f, other_sid, left(v_new, 120);
    end if;
    if stu is not null then
      v_new := pg_temp.as_val(stu, replace(pg_temp.q(f, other_sid, v_since), '{s}', 'public.'));
      if v_new not like 'ERR 42501%' then
        raise exception 'FAIL V4 %: a user with no staff row read staff % : %', f, other_sid, left(v_new, 120);
      end if;
      perform pg_temp.ok(format('INFO V4 %s before 210, user with no staff row reading staff %s: %s', f, other_sid,
        left(pg_temp.as_sub(stu, replace(pg_temp.q(f, other_sid, v_since), '{s}', 'pg_temp.old_')), 60)));
    end if;
  end loop;
  perform pg_temp.ok('PASS V4 another person''s staff id (and a caller with no staff row) gets 42501 from each function');

  -- ================================================================ V5 anon
  foreach f in array fns loop
    if has_function_privilege('anon', f, 'EXECUTE') then
      raise exception 'FAIL V5: anon can execute %', f;
    end if;
    if exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
                where p.oid = f::regprocedure and x.grantee = 0 and x.privilege_type = 'EXECUTE') then
      raise exception 'FAIL V5: PUBLIC can execute %', f;
    end if;
  end loop;
  if has_function_privilege('authenticated', 'public._staff_persons()', 'EXECUTE') then
    raise exception 'FAIL V5: authenticated can call the internal helper';
  end if;
  perform pg_temp.ok('PASS V5 anon and PUBLIC have no EXECUTE on the three functions or the helper');
end $$;

select n, line from v210 order by n;

rollback;
