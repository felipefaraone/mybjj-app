-- 196_students_select_drop_peer_verify.sql
--
-- Run AFTER 196 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/196_students_select_drop_peer_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints
-- "PASS ..." (NOTICE, and the rows selected at the end); the first failure stops
-- the script with "FAIL ...". Real people picked by SELECT (anchors as in the
-- 195 scripts); no fixtures.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v196 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v196 (line) values (p_line);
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
-- the 2026-12-02 snapshot students_select predicate (peer branch included), as
-- postgres with a persona's claims: the "before 196" visibility
create function pg_temp.old_students(p uuid) returns text language plpgsql as $f$
declare v text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p::text, 'role', 'authenticated')::text, true);
  select count(*) || ' ' || md5(coalesce(string_agg(s.id::text, ',' order by s.id), '')) into v
    from public.students s
   where public.is_admin() or (public.is_staff() and s.unit_id = public.current_unit())
      or s.user_id = auth.uid() or s.parent_user_id = auth.uid()
      or (s.unit_id = public.current_unit() and s.prog = 'adult' and public.is_adult_peer_here())
      or s.id = any ((select public.guardian_student_ids())::uuid[])
      -- students_write (FOR ALL) also grants SELECT; its USING is a subset of the above
      or public.is_admin() or (public.is_staff() and s.unit_id = public.current_unit());
  perform set_config('request.jwt.claims', '', true);
  return v;
end $f$;

do $$
declare
  st uuid; st_email text; st_sid uuid; st_unit uuid; st_status text;
  jo uuid; jo_email text; pa uuid; pa_email text; pe uuid; pe_email text;
  peer uuid; v text; v_exp text; v_n bigint; r record;
begin
  -- 0. objects ---------------------------------------------------------------------
  select qual into v from pg_policies
   where schemaname = 'public' and tablename = 'students' and policyname = 'students_select'
     and cmd = 'SELECT' and permissive = 'PERMISSIVE' and roles::text = '{public}';
  if v is null or v like '%is_adult_peer_here%' then
    raise exception 'FAIL 0a: students_select missing or still has the peer branch: %', v;
  end if;
  perform pg_temp.ok('PASS 0a students_select (SELECT, PERMISSIVE, {public}) has no adult-peer branch');
  for r in select p.oid::regprocedure::text as f, p.prosecdef, p.proconfig, pg_get_functiondef(p.oid) as def from pg_proc p
            where p.oid in ('public._student_scope(uuid)'::regprocedure, 'public._visible_adults(boolean)'::regprocedure) loop
    if not r.prosecdef or not coalesce('search_path=public, pg_temp' = any (r.proconfig), false)
       or r.def not like '%current_status()%' then
      raise exception 'FAIL 0b: % definer=% config=% approval gate=%', r.f, r.prosecdef, r.proconfig, r.def like '%current_status()%';
    end if;
  end loop;
  perform pg_temp.ok('PASS 0b _student_scope, _visible_adults: definer, search_path pinned, peer branch approval-gated');
  for r in select x.f from unnest(array['public._student_scope(uuid)', 'public._my_student_ids()',
                                        'public._visible_adults(boolean)', 'public.member_peers()']) x(f) loop
    if has_function_privilege('anon', r.f, 'execute') or not has_function_privilege('authenticated', r.f, 'execute') then
      raise exception 'FAIL 0c: grants on %', r.f;
    end if;
  end loop;
  perform pg_temp.ok('PASS 0c EXECUTE on the four 195 helpers: authenticated yes, anon no');

  -- people ---------------------------------------------------------------------------
  select u.id, u.email, u.status into st, st_email, st_status from public.users u
   where u.id = '38109e98-dfde-4ac5-960c-b60613735c40';
  if st is null then raise exception 'FAIL setup: anchor user 38109e98-dfde-4ac5-960c-b60613735c40 not found in public.users'; end if;
  select s.id, s.unit_id into st_sid, st_unit from public.students s
   where s.user_id = st order by (s.prog = 'adult' and s.active) desc, s.id limit 1;
  if st_sid is null then raise exception 'FAIL setup: anchor user % has no students row', st; end if;
  select id, email into jo, jo_email from public.users where lower(email) = 'me@johnluhr.com.au';
  select id, email into pa, pa_email from public.users where lower(email) = 'info@mybjj.com.au';
  if jo is null or pa is null then raise exception 'FAIL setup: John or Patricia not found'; end if;

  perform set_config('request.jwt.claims', json_build_object('sub', st)::text, true);
  -- a peer: another adult of the anchor's current unit, not theirs, no guardianship
  select s.id into peer from public.students s
   where s.prog = 'adult' and s.unit_id = public.current_unit()
     and s.user_id is distinct from st and s.parent_user_id is distinct from st
     and not (s.id = any (public.guardian_student_ids()))
   order by (select count(*) from public.attendance a where a.student_id = s.id) desc, s.id limit 1;
  -- own rows, as postgres
  select count(*) || ' ' || md5(coalesce(string_agg(s.id::text, ',' order by s.id), '')) into v_exp
    from public.students s
   where s.user_id = st or s.parent_user_id = st or s.id = any (public.guardian_student_ids());
  select count(*) into v_n from public.students s
   where public.current_status() = 'approved' and public.is_adult_peer_here()
     and s.unit_id = public.current_unit() and s.prog = 'adult';
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.ok(format('INFO anchor user %s status=%s student %s; own rows %s; unit adults (member_peers expected) %s; peer %s',
    st, st_status, st_sid, split_part(v_exp, ' ', 1), v_n, peer));

  -- 1. the anchor sees only their own rows -------------------------------------------
  v := pg_temp.as_val(st, st_email,
    'select count(*) || '' '' || md5(coalesce(string_agg(id::text, '','' order by id), '''')) from (select * from public.students) x');
  perform pg_temp.expect('1a anchor: select * from students = exactly own rows (user_id / parent_user_id / guardianship)', v, v_exp);
  v := pg_temp.as_val(st, st_email, format(
    'select count(*)::text from public.students s where s.prog = ''adult'' and s.user_id is distinct from %L
       and s.parent_user_id is distinct from %L and not (s.id = any (public.guardian_student_ids()))', st, st));
  perform pg_temp.expect('1b anchor: no row of another adult', v, '0');
  if peer is not null then
    v := pg_temp.as_val(st, st_email, format('select count(*)::text from public.students where id = %L', peer));
    perform pg_temp.expect('1c anchor: the peer''s students row is not readable', v, '0');
  end if;

  -- 2. member_peers still returns the unit's adults -----------------------------------
  v := pg_temp.as_val(st, st_email, 'select count(*)::text from public.member_peers()');
  perform pg_temp.expect('2a anchor: member_peers = adults of the current unit', v, v_n::text);
  if peer is not null and v_n > 0 then
    v := pg_temp.as_val(st, st_email, format('select count(*)::text from public.member_peers() where id = %L', peer));
    perform pg_temp.expect('2b anchor: the peer is in member_peers', v, '1');
  end if;

  -- 3. a peer's class history ----------------------------------------------------------
  v := pg_temp.as_val(st, st_email, format('select jsonb_typeof(public.get_class_history(%L))', st_sid));
  perform pg_temp.expect('3a anchor: own class history', v, 'array');
  if peer is not null and v_n > 0 then
    v := pg_temp.as_val(st, st_email, format('select jsonb_typeof(public.get_class_history(%L))', peer));
    perform pg_temp.expect('3b anchor: a peer''s class history is still an array', v, 'array');
  else
    perform pg_temp.ok('SKIP 3b anchor is not an approved adult peer, or no peer in the unit');
  end if;

  -- 4. peers' going/present attendance -------------------------------------------------
  perform set_config('request.jwt.claims', json_build_object('sub', st)::text, true);
  select count(*) into v_n from public.attendance a join public.students s on s.id = a.student_id
   where a.status in ('going', 'present') and s.prog = 'adult' and s.unit_id = public.current_unit()
     and public.current_status() = 'approved' and public.is_adult_peer_here()
     and s.user_id is distinct from st and s.parent_user_id is distinct from st;
  perform set_config('request.jwt.claims', '', true);
  v := pg_temp.as_val(st, st_email, format(
    'select count(*)::text from public.attendance a where a.status in (''going'', ''present'')
       and a.student_id in (select id from public.member_peers()) and a.student_id not in (select id from public.students where user_id = %L or parent_user_id = %L)', st, st));
  perform pg_temp.expect('4a anchor: peers'' going/present attendance rows still visible (all of them)', v, v_n::text);
  if v_n = 0 then perform pg_temp.ok('INFO 4a no peer going/present rows in the window (count 0 = 0)'); end if;

  -- 5. John and Patricia: same students as before 196 -----------------------------------
  v_exp := pg_temp.old_students(jo);
  v := pg_temp.as_val(jo, jo_email,
    'select count(*) || '' '' || md5(coalesce(string_agg(id::text, '','' order by id), '''')) from public.students');
  perform pg_temp.expect('5a John: students = the pre-196 predicate', v, v_exp);
  v_exp := pg_temp.old_students(pa);
  v := pg_temp.as_val(pa, pa_email,
    'select count(*) || '' '' || md5(coalesce(string_agg(id::text, '','' order by id), '''')) from public.students');
  perform pg_temp.expect('5b Patricia: students = the pre-196 predicate', v, v_exp);

  -- 6. product decision: not approved -> no peer visibility through the helpers ---------
  select u.id, u.email into pe, pe_email from public.users u
   where u.status <> 'approved'
     and exists (select 1 from public.students s where s.user_id = u.id and s.prog = 'adult' and s.active)
   order by u.id limit 1;
  if pe is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', pe)::text, true);
    select s.id into peer from public.students s
     where s.prog = 'adult' and s.unit_id = public.current_unit()
       and s.user_id is distinct from pe and s.parent_user_id is distinct from pe
       and not (s.id = any (public.guardian_student_ids()))
     order by s.id limit 1;
    perform set_config('request.jwt.claims', '', true);
    if peer is not null then
      v := pg_temp.as_val(pe, pe_email, format('select count(*)::text from public._student_scope(%L)', peer));
      perform pg_temp.expect('6a not-approved adult: _student_scope(peer) = no row', v, '0');
      v := pg_temp.as_val(pe, pe_email, format('select (%L::uuid in (select id from public._visible_adults(false)))::text', peer));
      perform pg_temp.expect('6b not-approved adult: peer not in _visible_adults(false)', v, 'false');
      v := pg_temp.as_val(pe, pe_email, format('select public.get_class_history(%L)::text', peer));
      if v not like 'ERR 42501 %' then raise exception 'FAIL 6c: expected ERR 42501, got %', v; end if;
      perform pg_temp.ok('PASS 6c not-approved adult: a peer''s class history is refused (42501)');
    else
      perform pg_temp.ok('SKIP 6 no peer in the not-approved user''s unit');
    end if;
  else
    perform pg_temp.ok('SKIP 6 no not-approved user with an active adult students row');
  end if;

  perform pg_temp.ok('ALL PASS');
end $$;

select line from v196 order by n;

rollback;
