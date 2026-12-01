-- 194_users_privileged_guard_verify.sql
--
-- Run AFTER 194, with psql:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/194_users_privileged_guard_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every test prints
-- "PASS ..." (NOTICE, and the rows selected at the end); the first failure stops
-- the script with "FAIL ...".
--
-- Real people, picked by SELECT (no hardcoded ids or emails):
--   st  an approved, active adult student (users.role = 'student', not an owner)
--   ow  an owner (unit_owners, else the legacy units.owner_user_id)
--   ux  an active unit that is neither st's unit_id nor st's active_unit_id
-- Fixtures (rolled back): nu = a new auth user with no profile;
--   pw = a pending profile with a whitelist row (example.invalid emails).

begin;

create temp table v194 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v194 (line) values (p_line);
  raise notice '%', p_line;
end $f$;
create function pg_temp.v_as(p uuid, e text) returns void language plpgsql as $f$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', p::text, 'role', 'authenticated', 'email', e)::text, true);
  execute 'set local role authenticated';
end $f$;
-- a statement as a user: rows affected, or "ERR <sqlstate> <message>"
create function pg_temp.as_exec(u uuid, e text, q text) returns text language plpgsql as $f$
declare n integer;
begin
  begin
    perform pg_temp.v_as(u, e);
    execute q;
    get diagnostics n = row_count;
    execute 'reset role';
    perform set_config('request.jwt.claims', '', true);
    return n::text;
  exception when others then
    return 'ERR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
create function pg_temp.expect_ok(tag text, r text, want text default '1') returns void language plpgsql as $f$
begin
  if r is distinct from want then
    raise exception 'FAIL %: expected % row(s), got %', tag, want, r;
  end if;
  perform pg_temp.ok('PASS ' || tag);
end $f$;
create function pg_temp.expect_42501(tag text, r text) returns void language plpgsql as $f$
begin
  if r is null or r not like 'ERR 42501 %' then
    raise exception 'FAIL %: expected 42501, got %', tag, r;
  end if;
  perform pg_temp.ok('PASS ' || tag || '  [' || r || ']');
end $f$;

do $$
declare
  st uuid; st_email text; st_unit uuid; st_active uuid; st_role text; st_status text;
  ow uuid; ow_email text;
  ux uuid;
  nu uuid := gen_random_uuid(); nu_email text := 'zz194-nu-' || gen_random_uuid() || '@example.invalid';
  pw uuid := gen_random_uuid(); pw_email text := 'zz194-pw-' || gen_random_uuid() || '@example.invalid';
  r text; rec public.users;
begin
  -- 0. the guard is installed ------------------------------------------------
  if not exists (select 1 from pg_trigger
                  where tgrelid = 'public.users'::regclass and tgname = 'trg_users_guard_privileged'
                    and tgenabled = 'O') then
    raise exception 'FAIL 0: trg_users_guard_privileged missing or disabled (apply 194 first)';
  end if;
  if to_regprocedure('public.set_active_unit(uuid)') is null then
    raise exception 'FAIL 0: public.set_active_unit(uuid) not found';
  end if;
  perform pg_temp.ok('PASS 0 trigger installed and enabled; set_active_unit(uuid) exists');

  -- pick real people -----------------------------------------------------------
  select u.id, u.email, u.unit_id, u.active_unit_id, u.role, u.status
    into st, st_email, st_unit, st_active, st_role, st_status
    from public.users u
    join public.students s on s.user_id = u.id
   where u.role = 'student' and u.status = 'approved' and u.email is not null
     and s.prog = 'adult' and s.active
     and not exists (select 1 from public.unit_owners o where o.user_id = u.id)
     and not exists (select 1 from public.units x where x.owner_user_id = u.id)
   order by s.created_at
   limit 1;
  if st is null then raise exception 'FAIL setup: no approved active adult student found'; end if;

  select u.id, u.email into ow, ow_email
    from public.unit_owners o join public.users u on u.id = o.user_id
   where u.id <> st
   limit 1;
  if ow is null then
    select u.id, u.email into ow, ow_email
      from public.units x join public.users u on u.id = x.owner_user_id
     where u.id <> st
     limit 1;
  end if;
  if ow is null then raise exception 'FAIL setup: no owner found'; end if;

  select x.id into ux from public.units x
   where x.active and x.id is distinct from st_unit and x.id is distinct from st_active
   order by x.name limit 1;
  if ux is null then raise exception 'FAIL setup: no second active unit found'; end if;
  perform pg_temp.ok('INFO student ' || st || ', owner ' || ow || ', other unit ' || ux);

  -- fixtures (rolled back) ---------------------------------------------------
  insert into auth.users (id, email) values (nu, nu_email), (pw, pw_email);
  -- written as postgres: the guard passes (current_user is not authenticated)
  insert into public.users (id, email, role, status, full_name)
  values (pw, pw_email, 'student', 'pending', 'Zz194 Pending');
  insert into public.whitelist (email, role, unit_id) values (pw_email, 'student', st_unit);

  -- (a) own first_name + phone ---------------------------------------------------
  r := pg_temp.as_exec(st, st_email,
        format('update public.users set first_name = %L, phone = %L where id = %L', 'Zz194First', '0400000194', st));
  perform pg_temp.expect_ok('a  student updates own first_name + phone', r);
  if (select first_name from public.users where id = st) <> 'Zz194First' then
    raise exception 'FAIL a: first_name not written';
  end if;

  -- (a2) no-op on guarded columns is not a change --------------------------------
  r := pg_temp.as_exec(st, st_email,
        format('update public.users set role = role, status = status, unit_id = unit_id, active_unit_id = active_unit_id, email = email, last_name = %L where id = %L', 'Zz194Last', st));
  perform pg_temp.expect_ok('a2 student rewrites guarded columns to their own values', r);

  -- (b) role -> instructor ---------------------------------------------------------
  r := pg_temp.as_exec(st, st_email, format('update public.users set role = %L where id = %L', 'instructor', st));
  perform pg_temp.expect_42501('b  student sets own role = instructor', r);
  if (select role from public.users where id = st) is distinct from st_role then
    raise exception 'FAIL b: role changed';
  end if;

  -- (c) status, unit_id, email, active_unit_id, id --------------------------------
  r := pg_temp.as_exec(st, st_email, format('update public.users set status = %L where id = %L', 'pending', st));
  perform pg_temp.expect_42501('c1 student changes own status', r);
  r := pg_temp.as_exec(st, st_email, format('update public.users set unit_id = %L where id = %L', ux, st));
  perform pg_temp.expect_42501('c2 student changes own unit_id', r);
  r := pg_temp.as_exec(st, st_email, format('update public.users set email = %L where id = %L', 'zz194-hijack@example.invalid', st));
  perform pg_temp.expect_42501('c3 student changes own email', r);
  r := pg_temp.as_exec(st, st_email, format('update public.users set active_unit_id = %L where id = %L', ux, st));
  perform pg_temp.expect_42501('c4 student changes own active_unit_id directly', r);
  r := pg_temp.as_exec(st, st_email, format('update public.users set id = %L where id = %L', nu, st));
  perform pg_temp.expect_42501('c5 student changes own id', r);
  r := pg_temp.as_exec(st, st_email, format('update public.users set phone = %L, role = %L where id = %L', '0400000195', 'instructor', st));
  perform pg_temp.expect_42501('c6 allowed + guarded column in one statement', r);
  select * into rec from public.users where id = st;
  if rec.status is distinct from st_status or rec.unit_id is distinct from st_unit
     or rec.email is distinct from st_email or rec.active_unit_id is distinct from st_active
     or rec.phone = '0400000195' then
    raise exception 'FAIL c: a guarded column (or the c6 phone) changed';
  end if;
  perform pg_temp.ok('PASS c7 row unchanged after c1-c6');

  -- (d) set_active_unit -------------------------------------------------------------
  r := pg_temp.as_exec(st, st_email, format('select public.set_active_unit(%L)', ux));
  if r like 'ERR%' then raise exception 'FAIL d: set_active_unit raised %', r; end if;
  if (select active_unit_id from public.users where id = st) is distinct from ux then
    raise exception 'FAIL d: active_unit_id not switched by set_active_unit';
  end if;
  perform pg_temp.ok('PASS d  student switches gym via set_active_unit');

  -- (e) notification_preferences + photo_url ----------------------------------------
  r := pg_temp.as_exec(st, st_email,
        format('update public.users set notification_preferences = coalesce(notification_preferences, %L::jsonb) || %L::jsonb where id = %L', '{}', '{"zz194":true}', st));
  perform pg_temp.expect_ok('e1 student updates own notification_preferences', r);
  r := pg_temp.as_exec(st, st_email, format('update public.users set photo_url = %L where id = %L', 'zz194/photo.jpg', st));
  perform pg_temp.expect_ok('e2 student updates own photo_url', r);

  -- (f) direct INSERT by a non-owner ------------------------------------------------
  r := pg_temp.as_exec(nu, nu_email,
        format('insert into public.users (id, email, role, status) values (%L, %L, %L, %L)', nu, nu_email, 'instructor', 'approved'));
  perform pg_temp.expect_42501('f1 new user inserts own profile as instructor', r);
  r := pg_temp.as_exec(nu, nu_email,
        format('insert into public.users (id, email, role, status) values (%L, %L, %L, %L)', nu, nu_email, 'student', 'pending'));
  perform pg_temp.expect_42501('f2 new user inserts own profile as pending student', r);
  r := pg_temp.as_exec(st, st_email,
        format('insert into public.users (id, email) values (%L, %L) on conflict (id) do update set role = %L', st, st_email, 'instructor'));
  perform pg_temp.expect_42501('f3 student upserts own row to instructor', r);
  if exists (select 1 from public.users where id = nu) then raise exception 'FAIL f: nu row exists'; end if;

  -- (g) owner changes another user's role -------------------------------------------
  r := pg_temp.as_exec(ow, ow_email, format('update public.users set role = %L where id = %L', 'instructor', st));
  perform pg_temp.expect_ok('g  owner sets another user''s role', r);
  if (select role from public.users where id = st) <> 'instructor' then
    raise exception 'FAIL g: owner update did not land';
  end if;
  update public.users set role = st_role where id = st;   -- as postgres: put st back for (h)

  -- (h) claim_profile ---------------------------------------------------------------
  r := pg_temp.as_exec(st, st_email, 'select public.claim_profile()');
  perform pg_temp.expect_ok('h1 claim_profile() for an existing member', r);
  if (select role from public.users where id = st) is distinct from st_role then
    raise exception 'FAIL h1: role changed';
  end if;
  r := pg_temp.as_exec(nu, nu_email, 'select public.claim_profile()');
  perform pg_temp.expect_ok('h2 claim_profile() creates a new profile (definer INSERT passes)', r);
  if not exists (select 1 from public.users where id = nu and role = 'student' and status = 'pending') then
    raise exception 'FAIL h2: profile not created as pending student';
  end if;
  r := pg_temp.as_exec(pw, pw_email, 'select public.claim_profile()');
  perform pg_temp.expect_ok('h3 claim_profile() approves a whitelisted pending user (definer UPDATE of status passes)', r);
  if not exists (select 1 from public.users where id = pw and status = 'approved' and unit_id = st_unit) then
    raise exception 'FAIL h3: pending user not approved by claim_profile';
  end if;

  perform pg_temp.ok('ALL PASS');
end $$;

select line from v194 order by n;

rollback;
