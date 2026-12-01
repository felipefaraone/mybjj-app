-- 192_class_end_date_verify.sql
--
-- One DO block that ENDS WITH RAISE EXCEPTION carrying its results: the
-- "ERROR:  V192 ..." message IS the report, and nothing in the block persists
-- (units, users, students, classes, competitions, challenges, TV screen,
-- attendance and trial fixtures included).
-- The first line is the verdict: "V192 PASS (n checks, rolled back)" only when
-- every check passed and there was at least one; otherwise "V192 FAIL". An
-- empty report is a FAIL. A "skip" line is neither a pass nor a fail.
--
-- Live objects the repo does not rebuild (a local replay needs shims for them):
--   tables:  trial_sessions (trial_booking_id NOT NULL), class_exceptions
--   columns: classes.level, classes.uniform; students.grade, gi_grade, nogi_grade
--   shape:   programme_weeks.week_start nullable; programme_weeks unique
--            (unit_id, week_index) (programme_weeks_unit_id_week_index_key);
--            attendance_student_class_date_uniq; students_select policy for public
--   function: search_students_all_units (supabase/_snapshot_search_students_all_units.sql)
--   view:    public_timetable's live text (uniform / level columns, 192 rebuilds it from it)
--
-- T = Sydney today, X = its weekday. Fixture unit Zz192 A:
--   kE  Adults, day X, 23:50, ends_on = T   (its last session is today)
--   kN  Kids,   day X, 23:50, no ends_on
--   kH  Adults, day X, 23:50, active = false
--   kA / kB / kT / kP on another weekday: attendance / a trial booking / a trial
--   session / nothing. The trial session is inserted the way the app does
--   (index.html: trial_booking_id, class_id, class_date, class_time, attended)
--   and points at kB's booking, so kT has history through trial_sessions only.
--   trial_sessions is not built by the repo: if production refuses that row,
--   the line says "skipped" and kT is not expected; it never aborts the verify.
--   An active event T-30..T+30 (class_challenge 3, adult and kids divisions), a
--   weekly challenge on kE, a TV screen; an instructor, a student (adult
--   member) and an owner of another unit (is_admin). Zz192 B: an instructor.
-- Checks: the 192 state (column, helpers, three bodies; the callers' bodies
-- untouched); _class_runs_on / _class_next_on before, on and after ends_on,
-- with no ends_on, with active false; _classes_on_day, _checkin (at 08:00 on
-- T-7, T, T+7), checkin_preview (now, then with ends_on moved to yesterday),
-- class_challenges_for_range, _class_challenge_for and _tv_payload (23:30) all
-- keep kE on and before T and drop it after; class_challenge_save refuses a
-- date after ends_on and a weekly challenge with no session left;
-- classes_with_history: grants, anon refused, who may call, what it returns;
-- the three backfilled Camperdown rows.
-- public_timetable (Zz192 C, read as anon): ended yesterday hidden, ending today
-- shown, ending in the future shown with its ends_on, no ends_on shown with
-- null, the three backfilled rows hidden; 13 live columns + ends_on; ACL as live.
-- On the pre-192 state (or after the rollback) it stops at the state checks: FAIL.

do $$
declare
  syd constant text := 'Australia/Sydney';
  T  date := (now() at time zone syd)::date;
  wdx  integer := extract(dow from (now() at time zone syd)::date)::integer;
  wdy  integer := (extract(dow from (now() at time zone syd)::date)::integer + 3) % 7;
  u  uuid; u2 uuid; u3 uuid; vY uuid; vT uuid; vF uuid; vN uuid;
  uI uuid := gen_random_uuid(); uS uuid := gen_random_uuid(); uO uuid := gen_random_uuid(); uI2 uuid := gen_random_uuid();
  st uuid; kE uuid; kN uuid; kH uuid; kA uuid; kB uuid; kT uuid; kP uuid; ev uuid; scr uuid;
  v text; w text; p jsonb; d date; n integer; ts boolean; tb uuid; tsnote text;
  npass integer; nfail integer; out text;
  cd constant uuid[] := array['fb78364d-0de4-4550-abaf-6b51cbccb611', '3b49597d-c678-4341-8875-2eef6057ef8d',
                              'eec92fbf-0ce5-45ae-b5af-d031f77ea296']::uuid[];
begin
  create temp table v192 (seq serial, ok boolean, line text) on commit drop;

  -- ------------------------------------------------------------- 0. state
  insert into v192 (ok, line)
  select (select data_type from information_schema.columns
           where table_schema = 'public' and table_name = 'classes' and column_name = 'ends_on') is not distinct from 'date',
         'classes.ends_on is a date column';
  insert into v192 (ok, line)
  select to_regprocedure('public._class_runs_on(public.classes, date)') is not null
     and to_regprocedure('public._class_next_on(public.classes, date)') is not null
     and to_regprocedure('public.classes_with_history(uuid)') is not null,
         '_class_runs_on, _class_next_on and classes_with_history exist';
  insert into v192 (ok, line)
  select md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure(x.sig)), '')) = x.want,
         format('%s body md5 %s (%s)', x.sig, md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure(x.sig)), '')), x.what)
    from (values ('public._classes_on_day(uuid, date)', 'a7b735b12907b8d2c3fe9684e3c87385', '192 text'),
                 ('public._class_challenge_for(uuid, date)', '1285d5349dfff5f7c2523eea1e093474', '192 text'),
                 ('public.class_challenge_save(uuid, text, date)', '1f85b534258796af6a0359e1110a0bd3', '192 text'),
                 ('public._checkin(uuid, uuid[], text, jsonb, timestamp with time zone, boolean)', '10de025b8b24a53dfd38b6494a3b7a50', 'live, untouched'),
                 ('public._classes_in_window(uuid, date, time)', 'ee320f5543505c0536f8ac8b31a112ea', 'live, untouched'),
                 ('public.class_challenges_for_range(uuid, date, date)', '1a1277f942c9fee3b980596ce5a795e0', 'live, untouched'),
                 ('public._tv_payload(uuid, date, time)', 'c4a6ad42f787b97edf6d34e5130f275a', 'live, untouched')) x(sig, want, what);
  insert into v192 (ok, line)
  select md5(pg_get_viewdef('public.public_timetable'::regclass)) = '6fae4a1a0c4d6a0040875b0dc1bf955e',
         format('public_timetable viewdef md5 %s (192 view)', md5(pg_get_viewdef('public.public_timetable'::regclass)));

  if exists (select 1 from v192 where not v192.ok and v192.seq <= 2) then
    insert into v192 (ok, line) values (false, 'stopped: 192 is not applied (no ends_on column or no helpers)');
  else
    -- ------------------------------------------------------------ fixtures
    insert into public.units (name) values ('Zz192 A') returning id into u;
    insert into public.units (name) values ('Zz192 B') returning id into u2;
    insert into auth.users (id, email) select x, 'zz192-' || x::text || '@example.invalid' from unnest(array[uI, uS, uO, uI2]) x;
    insert into public.users (id, email, full_name, role, status, unit_id, active_unit_id)
    select x.id, 'zz192-' || x.id::text || '@example.invalid', x.nm, x.role, 'approved', x.un, x.un
      from (values (uI, 'Zz192 Instructor', 'instructor', u), (uS, 'Zz192 Student', 'student', u),
                   (uO, 'Zz192 Owner B', 'owner', u2), (uI2, 'Zz192 Instructor B', 'instructor', u2)) x(id, nm, role, un)
    on conflict (id) do update set email = excluded.email, full_name = excluded.full_name, role = excluded.role,
                                   status = excluded.status, unit_id = excluded.unit_id, active_unit_id = excluded.active_unit_id;
    update public.units set owner_user_id = uO where id = u2;
    insert into public.students (full_name, first_name, last_name, prog, active, standing, unit_id, user_id)
      values ('Zz192 Ann A', 'Ann', 'A', 'adult', true, 'ok', u, uS) returning id into st;

    insert into public.classes (unit_id, day_of_week, time, type, audience, ends_on) values (u, wdx, '23:50', 'gi', 'Adults', T) returning id into kE;
    insert into public.classes (unit_id, day_of_week, time, type, audience) values (u, wdx, '23:50', 'gi', 'Kids') returning id into kN;
    insert into public.classes (unit_id, day_of_week, time, type, audience, active) values (u, wdx, '23:50', 'gi', 'Adults', false) returning id into kH;
    insert into public.classes (unit_id, day_of_week, time, type, audience) values (u, wdy, '07:00', 'gi', 'Adults') returning id into kA;
    insert into public.classes (unit_id, day_of_week, time, type, audience) values (u, wdy, '08:00', 'gi', 'Adults') returning id into kB;
    insert into public.classes (unit_id, day_of_week, time, type, audience) values (u, wdy, '09:00', 'gi', 'Adults') returning id into kT;
    insert into public.classes (unit_id, day_of_week, time, type, audience) values (u, wdy, '10:00', 'gi', 'Adults') returning id into kP;
    insert into public.attendance (student_id, class_id, class_date, class_time, class_type, status)
      values (st, kA, T - 14, '07:00', 'gi', 'present');
    insert into public.trial_bookings (first_name, last_name, unit_id, class_id, class_date, class_time)
      values ('Zz192', 'Trial', u, kB, T + 7, '08:00') returning id into tb;
    -- the app's insert (index.html), on kT's next weekday (T+3); its own subtransaction
    ts := false;
    if to_regclass('public.trial_sessions') is null then
      tsnote := 'skipped: no trial_sessions table';
    else
      begin
        execute format('insert into public.trial_sessions (trial_booking_id, class_id, class_date, class_time, attended) values (%L, %L, %L, %L, false)',
                       tb, kT, T + 3, '09:00');
        ts := true;
        tsnote := 'trial_sessions row inserted (booking -> kB, session -> kT)';
      exception when others then
        tsnote := 'skipped: trial_sessions fixture refused (' || sqlerrm || ')';
      end;
    end if;
    insert into v192 (ok, line) values (case when ts then true end, 'trial fixture: ' || tsnote);

    insert into public.competitions (name, kind, starts_on, ends_on, status, prizes)
      values ('Zz192 event', 'event', T - 30, T + 30, 'active', '[]') returning id into ev;
    insert into public.competition_divisions (competition_id, unit_id, audience, label, sort)
      values (ev, u, 'adult', 'Zz192 Adults', 0), (ev, u, 'kids', 'Zz192 Kids', 1);
    insert into public.competition_rules (competition_id, rule_key, points, enabled) values (ev, 'class_challenge', 3, true);
    insert into public.class_challenges (class_id, competition_id, on_date, text) values (kE, ev, null, 'Zz192 weekly');
    insert into public.tv_screens (name, unit_id, token_hash) values ('zz192 tv', u, encode(sha256('zz192'::bytea), 'hex')) returning id into scr;

    -- ------------------------------------------------ 1. the rule itself
    insert into v192 (ok, line)
    select r.got is not distinct from r.want, format('runs_on %s on %s = %s', r.lbl, r.dd, coalesce(r.got::text, 'null'))
      from (select x.lbl, x.dd, x.want, (select public._class_runs_on(c, x.d) from public.classes c where c.id = x.k) as got
              from (values ('kE (ends T)', 'T-7 (before)', kE, T - 7, true),
                           ('kE (ends T)', 'T (on ends_on)', kE, T, true),
                           ('kE (ends T)', 'T+7 (after)', kE, T + 7, false),
                           ('kE (ends T)', 'T+1 (other weekday)', kE, T + 1, false),
                           ('kN (no ends_on)', 'T+700', kN, T + 700, true),
                           ('kH (active false)', 'T', kH, T, false)) x(lbl, dd, k, d, want)) r;
    insert into v192 (ok, line)
    select r.got is not distinct from r.want, format('next_on %s from %s = %s', r.lbl, r.dd, coalesce(r.got::text, 'null'))
      from (select x.lbl, x.dd, x.want, (select public._class_next_on(c, x.d) from public.classes c where c.id = x.k) as got
              from (values ('kE (ends T)', 'T-1', kE, T - 1, T),
                           ('kE (ends T)', 'T', kE, T, T),
                           ('kE (ends T)', 'T+1', kE, T + 1, null::date),
                           ('kN (no ends_on)', 'T+1', kN, T + 1, T + 7),
                           ('kH (active false)', 'T', kH, T, null::date)) x(lbl, dd, k, d, want)) r;

    -- ------------------------------------------------ 2. _classes_on_day
    foreach d in array array[T - 7, T, T + 7] loop
      p := public._classes_on_day(u, d);
      v := (select string_agg(case x ->> 'class_id' when kE::text then 'kE' when kN::text then 'kN' when kH::text then 'kH' else '?' end, ',' order by x ->> 'aud')
              from jsonb_array_elements(p) x);
      insert into v192 (ok, line)
      values (coalesce(v, '') = case when d > T then 'kN' else 'kE,kN' end,
              format('_classes_on_day T%s: %s', case when d = T then '' else to_char(d - T, 'SG0') end, coalesce(v, 'none')));
    end loop;

    -- ------------------------------------------------ 3. check-in (as the student)
    perform set_config('request.jwt.claims', json_build_object('sub', uS::text, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', uS::text, true);
    foreach d in array array[T - 7, T, T + 7] loop
      select coalesce(c.result || ':' || case c.class_id when kE then 'kE' else coalesce(c.class_id::text, '-') end, 'none') into v
        from public._checkin(u, array[st], 'app', null, (d + time '08:00') at time zone syd, false) c;
      insert into v192 (ok, line)
      values (v = case when d > T then 'no_class_today:-' else 'ready:kE' end,
              format('_checkin at 08:00 on T%s: %s', case when d = T then '' else to_char(d - T, 'SG0') end, v));
    end loop;
    select coalesce(c.result || ':' || case c.class_id when kE then 'kE' else coalesce(c.class_id::text, '-') end, 'none') into v
      from public.checkin_preview(u, array[st], null) c;
    update public.classes set ends_on = T - 1 where id = kE;
    select coalesce(c.result || ':' || case c.class_id when kE then 'kE' else coalesce(c.class_id::text, '-') end, 'none') into w
      from public.checkin_preview(u, array[st], null) c;
    update public.classes set ends_on = T where id = kE;
    insert into v192 (ok, line)
    values (v = 'ready:kE' and w = 'no_class_today:-',
            format('checkin_preview now: ends_on T -> %s; ends_on T-1 -> %s', v, w));

    -- ------------------------------------------------ 4. class challenges (as the student, a member)
    select coalesce(string_agg(to_char(r.on_date - T, 'SG0') || '/' || r.kind, ',' order by r.on_date), 'none') into v
      from public.class_challenges_for_range(u, T - 7, T + 6) r where r.class_id = kE;
    select coalesce(string_agg(to_char(r.on_date - T, 'SG0') || '/' || r.kind, ',' order by r.on_date), 'none') into w
      from public.class_challenges_for_range(u, T + 1, T + 14) r where r.class_id = kE;
    insert into v192 (ok, line)
    values (v = '-7/weekly,+0/weekly' and w = 'none',
            format('class_challenges_for_range kE: T-7..T+6 -> %s; T+1..T+14 -> %s', v, w));
    perform set_config('request.jwt.claims', '', true);
    perform set_config('request.jwt.claim.sub', '', true);
    select string_agg(to_char(x.d - T, 'SG0') || '=' || (select count(*) from public._class_challenge_for(kE, x.d)), ',' order by x.d) into v
      from unnest(array[T - 7, T, T + 7]) x(d);
    insert into v192 (ok, line) values (v = '-7=1,+0=1,+7=0', '_class_challenge_for kE (rows per day): ' || v);

    -- ------------------------------------------------ 5. the TV at 23:30
    foreach d in array array[T - 7, T, T + 7] loop
      p := public._tv_payload(scr, d, '23:30');
      v := (select string_agg((b ->> 'audience') || ' ' || (b ->> 'time'), ' ; ' order by b ->> 'audience')
              from jsonb_array_elements(p -> 'up_next') b);
      insert into v192 (ok, line)
      values (p ? 'up_next' and coalesce(v, '') = case when d > T then 'Kids 23:50' else 'Adults 23:50 ; Kids 23:50' end,
              format('_tv_payload T%s 23:30 up_next: %s', case when d = T then '' else to_char(d - T, 'SG0') end, coalesce(v, 'none')));
    end loop;

    -- ------------------------------------------------ 6. class_challenge_save (as the instructor)
    perform set_config('request.jwt.claims', json_build_object('sub', uI::text, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', uI::text, true);
    v := '';
    foreach d in array array[T + 7, T] loop
      begin
        perform public.class_challenge_save(kE, 'Zz192 dated', d);
        v := v || format('T%s ok; ', case when d = T then '' else to_char(d - T, 'SG0') end);
      exception when others then v := v || format('T%s ERR %s; ', case when d = T then '' else to_char(d - T, 'SG0') end, sqlerrm);
      end;
    end loop;
    begin
      perform public.class_challenge_save(kE, 'Zz192 weekly 2', null); v := v || 'weekly (last session today) ok; ';
    exception when others then v := v || 'weekly (last session today) ERR ' || sqlerrm || '; ';
    end;
    update public.classes set ends_on = T - 1 where id = kE;
    begin
      perform public.class_challenge_save(kE, 'Zz192 weekly 3', null); v := v || 'weekly (ended yesterday) ok';
    exception when others then v := v || 'weekly (ended yesterday) ERR ' || sqlerrm;
    end;
    update public.classes set ends_on = T where id = kE;
    insert into v192 (ok, line)
    values (v = format('T+7 ERR the class does not run on %s; T ok; weekly (last session today) ok; weekly (ended yesterday) ERR class %s has no session left', T + 7, kE),
            'class_challenge_save kE: ' || replace(v, kE::text, 'kE'));

    -- ------------------------------------------------ 7. classes_with_history
    insert into v192 (ok, line)
    select not has_function_privilege('anon', 'public.classes_with_history(uuid)', 'execute')
       and not has_function_privilege('public', 'public.classes_with_history(uuid)', 'execute')
       and has_function_privilege('authenticated', 'public.classes_with_history(uuid)', 'execute')
       and has_function_privilege('anon', 'public._class_runs_on(public.classes, date)', 'execute')
       and has_function_privilege('anon', 'public._class_next_on(public.classes, date)', 'execute'),
           'grants: classes_with_history authenticated only (not public / anon); both helpers executable by anon';
    perform set_config('request.jwt.claims', '', true);
    perform set_config('request.jwt.claim.sub', '', true);
    begin
      execute 'set local role anon';
      perform public.classes_with_history(u);
      execute 'reset role';
      v := 'returned';
    exception when others then v := sqlstate || ' ' || sqlerrm;
    end;
    insert into v192 (ok, line) values (v like '42501 permission denied%', 'classes_with_history as anon: ' || v);
    v := '';
    for w, n in select x.who, x.id from (values ('instructor A', 1), ('student A', 2), ('instructor B', 3), ('owner B (admin)', 4)) x(who, id) loop
      perform set_config('request.jwt.claims',
                         json_build_object('sub', (case n when 1 then uI when 2 then uS when 3 then uI2 else uO end)::text, 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', (case n when 1 then uI when 2 then uS when 3 then uI2 else uO end)::text, true);
      begin
        v := v || w || ': ' || coalesce((select string_agg(z.l, ',' order by z.l)
                                           from (select case h when kA then 'kA' when kB then 'kB' when kT then 'kT' when kP then 'kP'
                                                               when kE then 'kE' when kN then 'kN' when kH then 'kH' else '?' end as l
                                                   from public.classes_with_history(u) h) z), 'none') || '; ';
      exception when others then v := v || w || ': ERR ' || sqlerrm || '; ';
      end;
    end loop;
    perform set_config('request.jwt.claims', '', true);
    perform set_config('request.jwt.claim.sub', '', true);
    w := case when ts then 'kA,kB,kT' else 'kA,kB' end;
    insert into v192 (ok, line)
    values (v = format('instructor A: %s; student A: ERR not allowed; instructor B: ERR not allowed; owner B (admin): %s; ', w, w),
            'classes_with_history(Zz192 A): ' || v || '(kT expected only with the trial_sessions row: ' || case when ts then 'inserted' else 'skipped' end || ')');

    -- ------------------------------------------------ 8. the backfill
    select count(*), string_agg(c.day_of_week || ' ' || to_char(c.time, 'HH24:MI') || ' ends ' || coalesce(c.ends_on::text, 'null')
                                || ' active ' || coalesce(c.active::text, 'null'), ', ' order by c.day_of_week)
      into n, v from public.classes c where c.id = any (cd);
    insert into v192 (ok, line)
    values (n = 3 and not exists (select 1 from public.classes c where c.id = any (cd)
                                   and (c.ends_on is distinct from date '2026-11-30' or c.active is not false)),
            format('backfill: %s of 3 Camperdown rows: %s', n, coalesce(v, 'none')));
    -- ------------------------------------------------ 9. public_timetable as anon
    insert into public.units (name) values ('Zz192 C') returning id into u3;
    insert into public.classes (unit_id, day_of_week, time, type, audience, ends_on) values (u3, wdx, '06:00', 'gi', 'Adults', T - 1) returning id into vY;
    insert into public.classes (unit_id, day_of_week, time, type, audience, ends_on) values (u3, wdx, '07:00', 'gi', 'Adults', T) returning id into vT;
    insert into public.classes (unit_id, day_of_week, time, type, audience, ends_on) values (u3, wdx, '08:00', 'gi', 'Adults', T + 14) returning id into vF;
    insert into public.classes (unit_id, day_of_week, time, type, audience) values (u3, wdx, '09:00', 'gi', 'Adults') returning id into vN;
    begin
      execute 'set local role anon';
      select coalesce(string_agg(case tt.class_id when vY then 'ended-yesterday' when vT then 'ends-today' when vF then 'ends-T+14'
                                                 when vN then 'no-end' else '?' end
                                 || '=' || coalesce(to_char(tt.ends_on - T, 'SG00'), 'null'), ', ' order by tt.start_time_raw), 'none')
        into v from public.public_timetable tt where tt.unit_id = u3;
      select count(*) into n from public.public_timetable tt where tt.class_id = any (cd);
      execute 'reset role';
    exception when others then v := 'ERR ' || sqlerrm; n := -1;
    end;
    insert into v192 (ok, line)
    values (v = 'ends-today=+00, ends-T+14=+14, no-end=null' and n = 0,
            format('public_timetable as anon (ends_on - T): %s; ended yesterday hidden; backfilled Camperdown rows shown: %s', v, n));
    insert into v192 (ok, line)
    select x.cols = 'unit_id uuid, unit_name text, day_of_week smallint, day_name text, start_time text, start_time_raw time without time zone, duration_minutes integer, audience text, type_code text, type_label text, class_id uuid, uniform text, level text, ends_on date',
           'public_timetable columns: ' || x.cols
      from (select string_agg(attname || ' ' || format_type(atttypid, atttypmod), ', ' order by attnum) as cols
              from pg_attribute where attrelid = 'public.public_timetable'::regclass and attnum > 0 and not attisdropped) x;
    insert into v192 (ok, line)
    select relacl::text = '{postgres=arwdDxtm/postgres,authenticated=arwdDxtm/postgres,service_role=arwdDxtm/postgres,anon=r/postgres}',
           'public_timetable ACL ' || relacl::text
      from pg_class where oid = 'public.public_timetable'::regclass;

    insert into v192 (ok, line)
    select r.got is not distinct from r.want, format('backfilled Monday class runs on %s: %s (active stays false until the app step)', r.d, r.got)
      from (select x.d, x.want, (select public._class_runs_on(c, x.d) from public.classes c where c.id = cd[1]) as got
              from (values (date '2026-11-30', false), (date '2026-12-07', false)) x(d, want)) r;
  end if;

  -- ------------------------------------------------------------- report
  select count(*) filter (where ok), count(*) filter (where not ok),
         coalesce(string_agg(E'\n  ' || case when ok then 'pass  ' when not ok then 'FAIL  ' else 'skip  ' end || line, '' order by seq), '')
    into npass, nfail, out from v192;
  if nfail = 0 and npass > 0 then
    raise exception 'V192 PASS (% checks, rolled back):%', npass, out;
  else
    raise exception 'V192 FAIL (% pass, % fail, rolled back):%', npass, nfail, out;
  end if;
end $$;
