-- 188_orphan_going_grace_verify.sql
--
-- One DO block that ENDS WITH RAISE EXCEPTION carrying its results: the
-- "ERROR:  V188 ..." message IS the report, and nothing in the block persists
-- (users, students and attendance fixtures included).
-- The first line is the verdict: "V188 PASS (n checks, rolled back)" only when
-- every check passed and there was at least one; otherwise "V188 FAIL". An
-- empty report is a FAIL.
--
-- Fixtures (throwaway @example.invalid addresses, no unit, class_id NULL and
-- class_legacy_id NULL, so no attendance unique index applies):
--   member A (linked to test user uA), 'going' rows on Sydney today (class time
--   3 h ago, or 00:00 when it is before 03:00 Sydney), today-1, today-4,
--   today-5, today-30, plus a 'present' row on today-10.
--   member B (test user uB), 'going' rows on today-5 and today-30.
-- Then cleanup_orphan_going(uA) once, and:
--   today, today-1, today-4 stay 'going'; today-5, today-30 become 'absent';
--   the present row is untouched; B's rows are untouched; it returns 2.
-- Under 64's text (after the rollback) today-1 and today-4 (and today once the
-- class is 90 min old) flip too, so this reports FAIL on those lines.

do $$
declare
  out text := ''; v text; n integer;
  syd constant text := 'Australia/Sydney';
  d date := (now() at time zone syd)::date;
  t0 text;
  ua uuid := gen_random_uuid(); ub uuid := gen_random_uuid();
  sa uuid; sb uuid;
  a0 uuid; a1 uuid; a4 uuid; a5 uuid; a30 uuid; ap10 uuid; b5 uuid; b30 uuid;
  npass integer := 0; nfail integer := 0; nok integer; nbad integer;
begin
  -- ------------------------------------------------------------- state
  v := md5((select prosrc from pg_proc where oid = to_regprocedure('public.cleanup_orphan_going(uuid)')));
  if v = '4ed8c989bb0e404527f626812ebd639a' then npass := npass + 1;
    out := out || format(E'\n  body md5 = %s -> pass', v);
  else nfail := nfail + 1;
    out := out || format(E'\n  body md5 = %s -> FAIL (expected 4ed8c989... the 188 text)', coalesce(v, 'missing'));
  end if;

  -- ---------------------------------------------------------- fixtures
  t0 := case when (now() at time zone syd)::time >= time '03:00'
             then to_char((now() at time zone syd) - interval '3 hours', 'HH24:MI')
             else '00:00' end;
  insert into auth.users (id, email)
  select x, 'zz188-' || x::text || '@example.invalid' from unnest(array[ua, ub]) x;
  insert into public.users (id, email, full_name, role, status)
  select x, 'zz188-' || x::text || '@example.invalid', 'Zz188', 'student', 'approved' from unnest(array[ua, ub]) x
  on conflict (id) do update set status = excluded.status;
  insert into public.students (full_name, first_name, last_name, prog, active, standing, user_id)
    values ('Zz188 Ann A', 'Ann', 'A', 'adult', true, 'ok', ua) returning id into sa;
  insert into public.students (full_name, first_name, last_name, prog, active, standing, user_id)
    values ('Zz188 Bo B', 'Bo', 'B', 'adult', true, 'ok', ub) returning id into sb;

  insert into public.attendance (student_id, class_date, class_time, class_type, status)
    values (sa, d,      t0,      'gi', 'going')   returning id into a0;
  insert into public.attendance (student_id, class_date, class_time, class_type, status)
    values (sa, d - 1,  '18:00', 'gi', 'going')   returning id into a1;
  insert into public.attendance (student_id, class_date, class_time, class_type, status)
    values (sa, d - 4,  '18:00', 'gi', 'going')   returning id into a4;
  insert into public.attendance (student_id, class_date, class_time, class_type, status)
    values (sa, d - 5,  '18:00', 'gi', 'going')   returning id into a5;
  insert into public.attendance (student_id, class_date, class_time, class_type, status)
    values (sa, d - 30, '18:00', 'gi', 'going')   returning id into a30;
  insert into public.attendance (student_id, class_date, class_time, class_type, status)
    values (sa, d - 10, '18:00', 'gi', 'present') returning id into ap10;
  insert into public.attendance (student_id, class_date, class_time, class_type, status)
    values (sb, d - 5,  '18:00', 'gi', 'going')   returning id into b5;
  insert into public.attendance (student_id, class_date, class_time, class_type, status)
    values (sb, d - 30, '18:00', 'gi', 'going')   returning id into b30;

  -- -------------------------------------------------------------- call
  n := public.cleanup_orphan_going(ua);
  out := out || format(E'\n  Sydney today = %s, today''s class time = %s', d, t0);
  if n = 2 then npass := npass + 1; out := out || format(E'\n  returned %s -> pass', n);
  else nfail := nfail + 1; out := out || format(E'\n  returned %s -> FAIL (expected 2)', n); end if;

  -- ------------------------------------------------------------ checks
  select coalesce(string_agg(format(E'\n  %s = %s -> %s', x.lbl, coalesce(a.status, 'missing'),
                                    case when a.status is not distinct from x.want then 'pass'
                                         else 'FAIL (expected ' || x.want || ')' end), '' order by x.ord), '')
       , count(*) filter (where a.status is not distinct from x.want)
       , count(*) filter (where a.status is distinct from x.want)
    into v, nok, nbad
    from (values (1, 'A today-0 going',   a0,   'going'),
                 (2, 'A today-1 going',   a1,   'going'),
                 (3, 'A today-4 going',   a4,   'going'),
                 (4, 'A today-5 going',   a5,   'absent'),
                 (5, 'A today-30 going',  a30,  'absent'),
                 (6, 'A today-10 present', ap10, 'present'),
                 (7, 'B today-5 going',   b5,   'going'),
                 (8, 'B today-30 going',  b30,  'going')) x(ord, lbl, rid, want)
    left join public.attendance a on a.id = x.rid;
  npass := npass + nok;
  nfail := nfail + nbad;
  out := out || v;

  if nfail = 0 and npass > 0 then
    raise exception 'V188 PASS (% checks, rolled back):%', npass, out;
  else
    raise exception 'V188 FAIL (% pass, % fail, rolled back):%', npass, nfail, coalesce(nullif(out, ''), E'\n  (no checks ran)');
  end if;
end $$;
