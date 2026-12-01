-- 195_peer_scope_helpers_verify.sql
--
-- Run AFTER 195 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/195_peer_scope_helpers_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints
-- "PASS ..." (NOTICE, and the rows selected at the end); the first failure stops
-- the script with "FAIL ...". Real people picked by SELECT (anchors as in the
-- equivalence script); no fixtures.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v195 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v195 (line) values (p_line);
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
-- the same as anon (no claims)
create function pg_temp.as_anon(q text) returns text language plpgsql as $f$
declare v text;
begin
  begin
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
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
create function pg_temp.expect_like(tag text, got text, pat text) returns void language plpgsql as $f$
begin
  if got is null or got not like pat then
    raise exception 'FAIL %: expected %, got %', tag, pat, got;
  end if;
  perform pg_temp.ok('PASS ' || tag || '  [' || got || ']');
end $f$;

do $$
declare
  st uuid; st_email text; st_sid uuid; st_unit uuid;
  jo uuid; jo_email text;
  pe uuid; pe_email text;
  hidden uuid; hidden_adult uuid; other_unit uuid;
  v text; v_exp bigint; r record;
  forbidden text[] := array['email', 'phone', 'date_of_birth', 'weight_kg', 'height_cm', 'gender', 'notes',
    'medical_notes', 'feedback', 'journey', 'emergency_contact_name', 'emergency_contact_phone',
    'parent_name', 'parent_phone', 'parent_email', 'parent2_name', 'parent2_phone', 'parent2_email',
    'parent_user_id', 'parent_student_id', 'parent2_student_id', 'membership_level', 'standing', 'hold_note',
    'waiver_token', 'waiver_sent_at', 'waiver_signed_at', 'converted_at', 'baseline_total', 'baseline_grade',
    'total', 'grade', 'gi_grade', 'nogi_grade', 'gi_classes', 'nogi_classes', 'mia_resume_at',
    'leaderboard_hidden', 'prize_eligible', 'has_mybjj_gi', 'last_marker_date'];
  v_cols text[];
begin
  -- 0. objects, definer, search_path, grants -------------------------------------
  for r in select p.oid::regprocedure::text as f, p.prosecdef, p.proconfig from pg_proc p
            where p.oid in ('public._student_scope(uuid)'::regprocedure, 'public.member_peers()'::regprocedure,
                            'public._my_student_ids()'::regprocedure, 'public._visible_adults(boolean)'::regprocedure,
                            'public.get_class_history(uuid)'::regprocedure) loop
    if not r.prosecdef or not coalesce('search_path=public, pg_temp' = any (r.proconfig), false) then
      raise exception 'FAIL 0: % definer=% config=%', r.f, r.prosecdef, r.proconfig;
    end if;
  end loop;
  perform pg_temp.ok('PASS 0a _student_scope, _my_student_ids, _visible_adults, member_peers, get_class_history: SECURITY DEFINER, search_path pinned');
  for r in select x.f from unnest(array['public._student_scope(uuid)', 'public._my_student_ids()',
                                        'public._visible_adults(boolean)', 'public.member_peers()']) x(f) loop
    if has_function_privilege('anon', r.f, 'execute') or not has_function_privilege('authenticated', r.f, 'execute') then
      raise exception 'FAIL 0b: grants on % not as specified', r.f;
    end if;
  end loop;
  perform pg_temp.ok('PASS 0b EXECUTE: authenticated yes, anon no, on all four helpers');
  if pg_get_function_result('public._student_scope(uuid)'::regprocedure)
     <> 'TABLE(unit_id uuid, prog text, active boolean, is_mine boolean)' then
    raise exception 'FAIL 0c: _student_scope returns %', pg_get_function_result('public._student_scope(uuid)'::regprocedure);
  end if;
  perform pg_temp.ok('PASS 0c _student_scope returns only unit_id, prog, active, is_mine');
  select array_agg(a) into v_cols
    from unnest((select proargnames from pg_proc where oid = 'public.member_peers()'::regprocedure)) a
   where a = any (forbidden);
  if v_cols is not null then raise exception 'FAIL 0d: member_peers returns %', v_cols; end if;
  perform pg_temp.ok('PASS 0d member_peers returns no contact, health, waiver, parent, billing or raw dob column');
  for r in select * from (values
             ('attendance', 'attendance_select', '{authenticated}'),
             ('promotions', 'promotions_select_adult_peer', '{authenticated}'),
             ('wall_reactions', 'wall_reactions_select', '{public}'),
             ('wall_reactions', 'wall_reactions_select_member', '{public}')) x(t, n, roles) loop
    if not exists (select 1 from pg_policies p where p.schemaname = 'public' and p.tablename = r.t
                     and p.policyname = r.n and p.cmd = 'SELECT' and p.permissive = 'PERMISSIVE'
                     and p.roles::text = r.roles and p.qual like '%_visible_adults%'
                     and p.qual !~ 'FROM\s+students\M' and p.qual !~ 'JOIN\s+students\M') then
      raise exception 'FAIL 0e: policy %.%', r.t, r.n;
    end if;
  end loop;
  perform pg_temp.ok('PASS 0e 4 policies: same name/cmd/roles as the snapshot, read the 195 helpers, not students');

  -- people --------------------------------------------------------------------
  -- anchor: 38109e98-… is a public.users.id; st_sid is that user's students row
  -- (adult and active first, then lowest id)
  select u.id, u.email into st, st_email from public.users u
   where u.id = '38109e98-dfde-4ac5-960c-b60613735c40';
  if st is null then raise exception 'FAIL setup: anchor user 38109e98-dfde-4ac5-960c-b60613735c40 not found in public.users'; end if;
  select s.id, s.unit_id into st_sid, st_unit from public.students s
   where s.user_id = st
   order by (s.prog = 'adult' and s.active) desc, s.id
   limit 1;
  if st_sid is null then raise exception 'FAIL setup: anchor user % has no students row', st; end if;
  select id, email into jo, jo_email from public.users where lower(email) = 'me@johnluhr.com.au';
  if jo is null then raise exception 'FAIL setup: John not found'; end if;
  perform set_config('request.jwt.claims', json_build_object('sub', st)::text, true);
  -- a student the anchor cannot see: a kid, not theirs, in another unit
  select s.id into hidden from public.students s
   where s.prog = 'kids' and s.unit_id is distinct from public.current_unit()
     and s.user_id is distinct from st and s.parent_user_id is distinct from st
     and not (s.id = any (public.guardian_student_ids()))
   order by s.id limit 1;
  -- an adult the anchor cannot see: another unit, not theirs, no guardianship
  select s.id into hidden_adult from public.students s
   where s.prog = 'adult' and s.unit_id is distinct from public.current_unit()
     and s.user_id is distinct from st and s.parent_user_id is distinct from st
     and not (s.id = any (public.guardian_student_ids()))
     and not public.is_admin() and not public.is_staff()
   order by s.id limit 1;
  select count(*) into v_exp from public.students s
   where public.current_status() = 'approved' and public.is_adult_peer_here()
     and s.unit_id = public.current_unit() and s.prog = 'adult';
  perform set_config('request.jwt.claims', '', true);
  perform pg_temp.ok('INFO anchor student user ' || st || ', member_peers expected ' || v_exp);

  -- 1. _student_scope -----------------------------------------------------------
  v := pg_temp.as_val(st, st_email, format('select count(*)::text || '' '' || bool_and(is_mine)::text from public._student_scope(%L)', st_sid));
  perform pg_temp.expect('1a student: _student_scope(own row) = 1 row, is_mine', v, '1 true');
  if hidden is not null then
    v := pg_temp.as_val(st, st_email, format('select count(*)::text from public._student_scope(%L)', hidden));
    perform pg_temp.expect('1b student: _student_scope(kid of another family/unit) = no row', v, '0');
  else
    perform pg_temp.ok('SKIP 1b no hidden kid found');
  end if;
  v := pg_temp.as_anon(format('select count(*)::text from public._student_scope(%L)', st_sid));
  perform pg_temp.expect_like('1c anon: _student_scope denied', v, 'ERR 42501 %');

  -- 2. member_peers -------------------------------------------------------------
  v := pg_temp.as_val(st, st_email, 'select count(*)::text from public.member_peers()');
  perform pg_temp.expect('2a student: member_peers row count = adult peers of current unit', v, v_exp::text);
  v := pg_temp.as_val(st, st_email,
    'select (array_agg(id order by id) = array_agg(id))::text from (select id from public.member_peers()) x');
  if v_exp > 0 then perform pg_temp.expect('2b student: member_peers ordered by id', v, 'true'); end if;
  v := pg_temp.as_val(st, st_email,
    'select (count(*) filter (where prog is distinct from ''adult'') + count(*) filter (where unit_id is distinct from public.current_unit()))::text from public.member_peers()');
  perform pg_temp.expect('2c student: member_peers only adults of current_unit()', v, '0');
  v := pg_temp.as_anon('select count(*)::text from public.member_peers()');
  perform pg_temp.expect_like('2d anon: member_peers denied', v, 'ERR 42501 %');
  select u.id, u.email into pe, pe_email from public.users u
   where u.status = 'pending' order by u.id limit 1;
  if pe is not null then
    v := pg_temp.as_val(pe, pe_email, 'select count(*)::text from public.member_peers()');
    perform pg_temp.expect('2e pending user: member_peers = 0 rows', v, '0');
  else
    perform pg_temp.ok('SKIP 2e no pending user');
  end if;
  select u.id, u.email into pe, pe_email from public.users u
   where exists (select 1 from public.students k where k.parent_user_id = u.id)
     and not exists (select 1 from public.students s where s.user_id = u.id and s.prog = 'adult' and s.active)
   order by u.id limit 1;
  if pe is not null then
    v := pg_temp.as_val(pe, pe_email, 'select count(*)::text from public.member_peers()');
    perform pg_temp.expect('2f parent who does not train: member_peers = 0 rows', v, '0');
  else
    perform pg_temp.ok('SKIP 2f no non-training parent');
  end if;

  -- 3. get_class_history --------------------------------------------------------
  v := pg_temp.as_val(st, st_email, format('select jsonb_typeof(public.get_class_history(%L))', st_sid));
  perform pg_temp.expect('3a student: own class history', v, 'array');
  if hidden is not null then
    v := pg_temp.as_val(st, st_email, format('select public.get_class_history(%L)::text', hidden));
    perform pg_temp.expect_like('3b student: class history of a student they cannot see is refused', v, 'ERR 42501 %');
  end if;
  v := pg_temp.as_anon(format('select public.get_class_history(%L)::text', st_sid));
  perform pg_temp.expect_like('3c anon: class history refused', v, 'ERR 42501 %');
  select s.id into other_unit from public.students s
   where s.unit_id = st_unit and s.id <> st_sid and s.prog = 'adult' order by s.id limit 1;
  if other_unit is not null and v_exp > 0 then
    v := pg_temp.as_val(st, st_email, format('select jsonb_typeof(public.get_class_history(%L))', other_unit));
    perform pg_temp.expect('3d student: class history of an adult peer in their unit (profile view)', v, 'array');
  end if;
  v := pg_temp.as_val(jo, jo_email, format('select jsonb_typeof(public.get_class_history(%L))', st_sid));
  perform pg_temp.ok('INFO 3e John: class history of the anchor student -> ' || v || ' (array when the anchor is in John''s current unit)');

  -- 5. id-set helpers -------------------------------------------------------------
  v := pg_temp.as_val(st, st_email, format('select (%L::uuid in (select * from public._my_student_ids()))::text', st_sid));
  perform pg_temp.expect('5a student: _my_student_ids contains own students row', v, 'true');
  v := pg_temp.as_val(st, st_email, 'select count(*)::text from public._visible_adults(false)');
  if v_exp > 0 then
    perform pg_temp.expect('5b approved adult peer: _visible_adults(false) = every adult of the unit (= member_peers)', v, v_exp::text);
  else
    perform pg_temp.ok('INFO 5b _visible_adults(false) as anchor -> ' || v);
  end if;
  if hidden is not null then
    v := pg_temp.as_val(st, st_email, format('select (%L::uuid in (select id from public._visible_adults(false)) or %L::uuid in (select * from public._my_student_ids()))::text', hidden, hidden));
    perform pg_temp.expect('5c student: a hidden kid is in neither id set', v, 'false');
  end if;
  if hidden_adult is not null then
    v := pg_temp.as_val(st, st_email, format('select (%L::uuid in (select id from public._visible_adults(true)))::text', hidden_adult));
    perform pg_temp.expect('5f student: _visible_adults(true) does not widen (adult of another unit absent)', v, 'false');
    v := pg_temp.as_val(st, st_email, format('select count(*)::text from public._student_scope(%L)', hidden_adult));
    perform pg_temp.expect('5g student: _student_scope(adult of another unit) = no row', v, '0');
  else
    perform pg_temp.ok('SKIP 5f/5g no adult of another unit hidden from the anchor');
  end if;
  perform pg_temp.expect_like('5d anon: _my_student_ids denied', pg_temp.as_anon('select count(*)::text from public._my_student_ids()'), 'ERR 42501 %');
  perform pg_temp.expect_like('5e anon: _visible_adults denied', pg_temp.as_anon('select count(*)::text from public._visible_adults(false)'), 'ERR 42501 %');

  -- 4. the policies still answer --------------------------------------------------
  foreach v in array array['attendance', 'promotions', 'wall_reactions', 'students'] loop
    perform pg_temp.expect_like('4 student: select from ' || v || ' runs',
      pg_temp.as_val(st, st_email, format('select ''rows='' || count(*) from public.%I', v)), 'rows=%');
  end loop;
  perform pg_temp.ok('INFO 4b anon: select from wall_reactions -> ' ||
    pg_temp.as_anon('select ''rows='' || count(*) from public.wall_reactions'));

  perform pg_temp.ok('ALL PASS');
end $$;

select line from v195 order by n;

rollback;
