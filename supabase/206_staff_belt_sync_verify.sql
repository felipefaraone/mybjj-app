-- 206_staff_belt_sync_verify.sql
--
-- Run AFTER 206 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/206_staff_belt_sync_verify.sql
-- ONE DO block. It always ends in an exception, so everything it made or changed is rolled
-- back:
--   ERROR:  V206 PASS (n)          every check held
--   ERROR:  V206 FAIL <check>: ... the first check that did not
-- People are real and picked by SELECT:
--   O  an owner (unit_owners), is_admin() true;
--   I  an approved instructor who owns no gym; U = I's current_unit() (so I may write
--      students of U under students_write);
--   F  a users row with no students row and no staff row (used as the identity of the
--      member + staff pairs made here; F never signs in).
-- Fixture rows are inserted with every NOT NULL column of students / staff either given or
-- defaulted (read from information_schema before writing this: full_name is the only one
-- without a default) and a unique legacy_id ('v206_' || random). Scenarios run one after
-- another on F; rows are deleted between them.

do $$
declare
  n      integer := 0;
  v_O    uuid; v_I uuid; v_F uuid; v_U uuid;
  v_t1   uuid; v_t2 uuid; v_t3 uuid;            -- staff rows
  v_r1   uuid; v_r2 uuid; v_r3 uuid;            -- F's students rows
  v_ri   uuid; v_ro uuid;                       -- I's and O's own students rows
  v_b    text; v_d integer; v_ini text;
  v_x0   xid;  v_x1 xid;
  v_a0   bigint; v_a1 bigint;
  got    text;
  v_fn   text;
  v_role text;
begin
  -- -------------------------------------------------------------------------
  -- helper: run one statement as a signed-in user; 'ok:<rows>' or 'ERR <state> <msg>'
  -- -------------------------------------------------------------------------
  execute $h$
    create function pg_temp.v206_as(p_uid uuid, p_sql text) returns text
    language plpgsql as $f$
    declare k bigint; r text;
    begin
      perform set_config('request.jwt.claims',
                         json_build_object('sub', p_uid::text, 'role', 'authenticated')::text, true);
      begin
        execute 'set local role authenticated';
        execute p_sql;
        get diagnostics k = row_count;
        r := 'ok:' || k;
        execute 'reset role';
      exception when others then
        r := 'ERR ' || SQLSTATE || ' ' || SQLERRM;
      end;
      execute 'reset role';
      perform set_config('request.jwt.claims', '', true);
      return r;
    end $f$
  $h$;

  -- -------------------------------------------------------------------------
  -- people (real rows)
  -- -------------------------------------------------------------------------
  select o.user_id into v_O from public.unit_owners o join public.users u on u.id = o.user_id
   order by o.added_at, o.user_id limit 1;
  select u.id into v_I from public.users u
   where u.role = 'instructor' and u.status = 'approved'
     and not exists (select 1 from public.unit_owners o where o.user_id = u.id)
     and not exists (select 1 from public.units x where x.owner_user_id = u.id)
   order by u.created_at, u.id limit 1;
  select u.id into v_F from public.users u
   where not exists (select 1 from public.students s where s.user_id = u.id)
     and not exists (select 1 from public.staff t where t.user_id = u.id)
     and u.id is distinct from v_O and u.id is distinct from v_I
   order by u.created_at, u.id limit 1;
  if v_O is null or v_I is null or v_F is null then
    raise exception 'V206 FAIL setup: owner %, instructor %, free user %', v_O, v_I, v_F;
  end if;
  perform set_config('request.jwt.claims', json_build_object('sub', v_I::text)::text, true);
  v_U := public.current_unit();
  perform set_config('request.jwt.claims', '', true);
  if v_U is null then raise exception 'V206 FAIL setup: instructor % has no current unit', v_I; end if;

  -- -------------------------------------------------------------------------
  -- T0. the triggers are where 206 put them, with their WHEN clauses
  -- -------------------------------------------------------------------------
  if (select count(*) from pg_trigger
       where tgrelid = 'public.staff'::regclass
         and tgname in ('trg_staff_belt_from_student', 'trg_audit_staff')) <> 2
     or (select count(*) from pg_trigger
          where tgrelid = 'public.students'::regclass
            and tgname in ('trg_students_own_belt_guard', 'trg_student_belt_to_staff',
                           'trg_student_belt_to_staff_ins', 'trg_student_belt_to_staff_del')) <> 4 then
    raise exception 'V206 FAIL T0: triggers missing';
  end if;
  if pg_get_triggerdef((select oid from pg_trigger where tgrelid = 'public.students'::regclass
                         and tgname = 'trg_student_belt_to_staff'))
     not like '%WHEN (((old.belt IS DISTINCT FROM new.belt) OR (old.degree IS DISTINCT FROM new.degree)%' then
    raise exception 'V206 FAIL T0: push trigger has no WHEN on a real change';
  end if;
  n := n + 1;

  -- -------------------------------------------------------------------------
  -- Scenario 1: claim, promote, stripe, demote, edit_staff_admin, audit
  -- -------------------------------------------------------------------------
  insert into public.staff (legacy_id, full_name, belt, degree, role_title, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Coach', 'purple', 4, 'Coach', v_U, null, true)
  returning id into v_t1;
  insert into public.students (legacy_id, full_name, prog, belt, degree, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Member', 'adult', 'brown', 0, v_U, v_F, true)
  returning id into v_r1;

  -- C1 claim: staff.user_id set -> the belt comes from the member row
  update public.staff set user_id = v_F where id = v_t1;
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('brown'::text, 0) then
    raise exception 'V206 FAIL C1 claim pulls: staff is %/%, expected brown/0', v_b, v_d;
  end if;
  n := n + 1;

  -- AU1 the claim's change is audited on staff
  if not exists (select 1 from public.audit_log a
                  where a.table_name = 'staff' and a.row_id = v_t1 and a.op = 'UPDATE'
                    and a.old_data ->> 'belt' = 'purple' and a.new_data ->> 'belt' = 'brown'
                    and a.old_data ->> 'degree' = '4' and a.new_data ->> 'degree' = '0') then
    raise exception 'V206 FAIL AU1: no staff audit row for purple/4 -> brown/0';
  end if;
  n := n + 1;

  -- P1 an instructor promotes ANOTHER member (F's row in I's unit): works, staff follows
  got := pg_temp.v206_as(v_I, format('update public.students set belt = %L, degree = 0 where id = %L', 'black', v_r1));
  if got <> 'ok:1' then raise exception 'V206 FAIL P1 instructor promotes another member: %', got; end if;
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('black'::text, 0) then
    raise exception 'V206 FAIL P1 staff follows promote: %/%', v_b, v_d;
  end if;
  n := n + 1;

  -- AU2 that change is audited with the instructor as the actor
  if not exists (select 1 from public.audit_log a
                  where a.table_name = 'staff' and a.row_id = v_t1 and a.actor_user_id = v_I
                    and a.old_data ->> 'belt' = 'brown' and a.new_data ->> 'belt' = 'black') then
    raise exception 'V206 FAIL AU2: no staff audit row brown -> black by the instructor';
  end if;
  n := n + 1;

  -- P2 a stripe (degree only) follows
  got := pg_temp.v206_as(v_I, format('update public.students set degree = 1 where id = %L', v_r1));
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if got <> 'ok:1' or (v_b, v_d) is distinct from ('black'::text, 1) then
    raise exception 'V206 FAIL P2 stripe follows: % staff %/%', got, v_b, v_d;
  end if;
  n := n + 1;

  -- P3 demote / revert (owner) follows
  got := pg_temp.v206_as(v_O, format('update public.students set belt = %L, degree = 0 where id = %L', 'brown', v_r1));
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if got <> 'ok:1' or (v_b, v_d) is distinct from ('brown'::text, 0) then
    raise exception 'V206 FAIL P3 demote follows: % staff %/%', got, v_b, v_d;
  end if;
  n := n + 1;

  -- E1 edit_staff_admin on a linked row: belt/degree overridden, the rest saved
  got := pg_temp.v206_as(v_O, format('select public.edit_staff_admin(%L, %L::jsonb)',
           (select legacy_id from public.staff where id = v_t1),
           '{"belt":"white","degree":3,"initials":"VZ","role_title":"Coach"}'));
  select belt, degree, initials into v_b, v_d, v_ini from public.staff where id = v_t1;
  if got not like 'ok:%' or (v_b, v_d) is distinct from ('brown'::text, 0) or v_ini <> 'VZ' then
    raise exception 'V206 FAIL E1 edit_staff_admin overridden: % staff %/% initials %', got, v_b, v_d, v_ini;
  end if;
  n := n + 1;

  -- U1 an unchanged belt in the SET list does not push (staff row untouched, no audit row)
  select xmin into v_x0 from public.staff where id = v_t1;
  select count(*) into v_a0 from public.audit_log where table_name = 'staff' and row_id = v_t1;
  got := pg_temp.v206_as(v_I, format('update public.students set belt = %L, degree = 0, full_name = full_name where id = %L', 'brown', v_r1));
  select xmin into v_x1 from public.staff where id = v_t1;
  select count(*) into v_a1 from public.audit_log where table_name = 'staff' and row_id = v_t1;
  if got <> 'ok:1' or v_x1 <> v_x0 or v_a1 <> v_a0 then
    raise exception 'V206 FAIL U1 unchanged belt: % xmin % -> %, audit % -> %', got, v_x0, v_x1, v_a0, v_a1;
  end if;
  n := n + 1;

  -- AD1 an Admin staff row (belt null) for someone who trains: inserted linked, takes the belt
  insert into public.staff (legacy_id, full_name, belt, degree, role_title, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Admin', null, null, 'Admin', v_U, v_F, true)
  returning id into v_t2;
  select belt, degree into v_b, v_d from public.staff where id = v_t2;
  if (v_b, v_d) is distinct from ('brown'::text, 0) then
    raise exception 'V206 FAIL AD1 admin who trains: %/%', v_b, v_d;
  end if;
  n := n + 1;

  -- -------------------------------------------------------------------------
  -- Scenario 2: unlinked staff keeps its own belt
  -- -------------------------------------------------------------------------
  insert into public.staff (legacy_id, full_name, belt, degree, role_title, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Unlinked', 'brown', 2, 'Coach', v_U, null, true)
  returning id into v_t3;
  got := pg_temp.v206_as(v_O, format('select public.edit_staff_admin(%L, %L::jsonb)',
           (select legacy_id from public.staff where id = v_t3), '{"belt":"black","degree":1}'));
  select belt, degree into v_b, v_d from public.staff where id = v_t3;
  if got not like 'ok:%' or (v_b, v_d) is distinct from ('black'::text, 1) then
    raise exception 'V206 FAIL N1 unlinked staff edit: % %/%', got, v_b, v_d;
  end if;
  update public.students set belt = 'purple', degree = 2 where id = v_r1;
  select belt, degree into v_b, v_d from public.staff where id = v_t3;
  if (v_b, v_d) is distinct from ('black'::text, 1) then
    raise exception 'V206 FAIL N2 unlinked staff touched by a member change: %/%', v_b, v_d;
  end if;
  n := n + 1;

  -- -------------------------------------------------------------------------
  -- Scenario 3: kids rows are never a source
  -- -------------------------------------------------------------------------
  -- F: adult purple/2 (v_r1) + a kids row
  insert into public.students (legacy_id, full_name, prog, belt, degree, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Kid', 'kids', 'grey', 1, v_U, v_F, true)
  returning id into v_r2;
  update public.students set belt = 'yellow', degree = 3 where id = v_r2;
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('purple'::text, 2) then
    raise exception 'V206 FAIL K1 kids row beside an adult row: %/%', v_b, v_d;
  end if;
  n := n + 1;

  -- K2 only a kids row: no source, staff keeps its belt
  delete from public.students where id = v_r1;
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('purple'::text, 2) then
    raise exception 'V206 FAIL K2 no adult row left: %/%', v_b, v_d;
  end if;
  update public.students set belt = 'orange', degree = 0 where id = v_r2;
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('purple'::text, 2) then
    raise exception 'V206 FAIL K2 kids-only change reached staff: %/%', v_b, v_d;
  end if;
  delete from public.students where id = v_r2;
  n := n + 1;

  -- -------------------------------------------------------------------------
  -- Scenario 4: two adult rows
  -- -------------------------------------------------------------------------
  insert into public.students (legacy_id, full_name, prog, belt, degree, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Member A', 'adult', 'blue', 1, v_U, v_F, true)
  returning id into v_r1;                                         -- unique source: blue/1
  insert into public.students (legacy_id, full_name, prog, belt, degree, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Member B', 'adult', 'blue', 3, v_U, v_F, true)
  returning id into v_r3;                                         -- disagrees: no source
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('blue'::text, 1) then
    raise exception 'V206 FAIL D1 first adult row inserted: %/%', v_b, v_d;
  end if;
  update public.students set belt = 'purple', degree = 0 where id = v_r1;
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('blue'::text, 1) then
    raise exception 'V206 FAIL D2 disagreeing adult rows synced: %/%', v_b, v_d;
  end if;
  n := n + 1;

  -- D3 the other row goes inactive: the active one is the source again
  update public.students set active = false where id = v_r3;
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('purple'::text, 0) then
    raise exception 'V206 FAIL D3 inactive row left out: %/%', v_b, v_d;
  end if;
  n := n + 1;

  -- D4 two rows that agree are a source; deleting one re-applies the other
  update public.students set active = true, belt = 'purple', degree = 0 where id = v_r3;
  update public.students set belt = 'brown', degree = 0 where id = v_r1;  -- disagree: stays purple/0
  update public.students set belt = 'brown' where id = v_r3;              -- agree: brown/0
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('brown'::text, 0) then
    raise exception 'V206 FAIL D4 agreeing rows: %/%', v_b, v_d;
  end if;
  update public.students set degree = 2 where id = v_r3;                  -- disagree again
  delete from public.students where id = v_r1;                            -- r3 alone: brown/2
  select belt, degree into v_b, v_d from public.staff where id = v_t1;
  if (v_b, v_d) is distinct from ('brown'::text, 2) then
    raise exception 'V206 FAIL D4 delete re-applies: %/%', v_b, v_d;
  end if;
  n := n + 1;

  -- -------------------------------------------------------------------------
  -- Scenario 5: your own belt
  -- -------------------------------------------------------------------------
  insert into public.students (legacy_id, full_name, prog, belt, degree, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Instructor', 'adult', 'blue', 1, v_U, v_I, true)
  returning id into v_ri;
  insert into public.students (legacy_id, full_name, prog, belt, degree, unit_id, user_id, active)
  values ('v206_' || gen_random_uuid(), 'V206 Owner', 'adult', 'brown', 1, v_U, v_O, true)
  returning id into v_ro;

  -- G1 an instructor cannot change their own belt
  got := pg_temp.v206_as(v_I, format('update public.students set belt = %L where id = %L', 'black', v_ri));
  if got not like 'ERR 42501 not authorised: you cannot change your own belt%' then
    raise exception 'V206 FAIL G1 instructor own belt: %', got;
  end if;
  n := n + 1;

  -- G2 ... nor their own degree
  got := pg_temp.v206_as(v_I, format('update public.students set degree = 2 where id = %L', v_ri));
  if got not like 'ERR 42501 %' then raise exception 'V206 FAIL G2 instructor own degree: %', got; end if;
  select belt, degree into v_b, v_d from public.students where id = v_ri;
  if (v_b, v_d) is distinct from ('blue'::text, 1) then
    raise exception 'V206 FAIL G2 own row changed anyway: %/%', v_b, v_d;
  end if;
  n := n + 1;

  -- G3 ... but saving their own row with the belt unchanged in the SET list works
  got := pg_temp.v206_as(v_I, format('update public.students set belt = %L, degree = 1, full_name = %L where id = %L',
                                     'blue', 'V206 Instructor 2', v_ri));
  if got <> 'ok:1' then raise exception 'V206 FAIL G3 own row, belt unchanged: %', got; end if;
  n := n + 1;

  -- G4 an owner changes their own belt
  got := pg_temp.v206_as(v_O, format('update public.students set belt = %L, degree = 0 where id = %L', 'black', v_ro));
  select belt into v_b from public.students where id = v_ro;
  if got <> 'ok:1' or v_b <> 'black' then raise exception 'V206 FAIL G4 owner own belt: % %', got, v_b; end if;
  n := n + 1;

  -- G5 no signed-in user (service role / SQL editor) is exempt
  update public.students set belt = 'purple' where id = v_ri;
  select belt into v_b from public.students where id = v_ri;
  if v_b <> 'purple' then raise exception 'V206 FAIL G5 auth.uid() null: %', v_b; end if;
  n := n + 1;

  -- -------------------------------------------------------------------------
  -- PR. the new functions are internal
  -- -------------------------------------------------------------------------
  foreach v_fn in array array['public._staff_belt_source(uuid)', 'public.trg_staff_belt_from_student_fn()',
                              'public.trg_student_belt_to_staff_fn()', 'public.trg_students_own_belt_guard_fn()'] loop
    foreach v_role in array array['anon', 'authenticated'] loop
      if has_function_privilege(v_role, v_fn, 'execute') then
        raise exception 'V206 FAIL PR: % can execute %', v_role, v_fn;
      end if;
    end loop;
  end loop;
  got := pg_temp.v206_as(v_I, format('select * from public._staff_belt_source(%L)', v_F));
  if got not like 'ERR 42501 %' then raise exception 'V206 FAIL PR: member called _staff_belt_source: %', got; end if;
  n := n + 1;

  raise exception 'V206 PASS (%)', n;
end $$;
