-- 187_mia_pause_verify.sql
--
-- One DO block that ENDS WITH RAISE EXCEPTION carrying its results: the
-- "ERROR:  V187 ..." message IS the report, and nothing in the block persists
-- (fixtures, the schedule pin and the pause pin included).
-- The first line is the verdict: "V187 PASS (n checks)" only when every check
-- passed and there was at least one; otherwise "V187 FAIL". An empty report is
-- a FAIL.
--
-- Part 1 (production data, live schedule): mia_email_candidates with the pause
-- set vs with pause_from / pause_until NULL, at now() and at 28 Nov 2026 15:30:
-- identical row sets (all 20 columns). Before 1 Dec the pause changes nothing.
-- Part 2 (synthetic members, no unit, throwaway addresses): factory schedule
-- pinned (M1 10, M2 14, M3 21, M4/T4 30, settle 2, max late 7) and the pause
-- pinned to 2026-12-01 / 2027-02-07. Each check calls the function at 15:30
-- Sydney on the given day. "x@A" = code x, period_key anchor A.
-- Part 3: the same fixtures with the pause NULL give 147's answers (the lines
-- marked "147:" are what 147's text returns for those fixtures).

do $$
declare
  out text := ''; v text; st uuid; n1 integer; n2 integer; d1 integer; d2 integer;
  a uuid; c uuid; c2 uuid; dr uuid; e uuid; e2 uuid; f uuid; g uuid; h uuid; i uuid; b uuid;
  t timestamptz;
  syd constant text := 'Australia/Sydney';
  npass integer; nfail integer;
begin
  -- ---------------------------------------------------------------- state
  v := (select coalesce(string_agg(column_name || ' ' || data_type, ', ' order by column_name), '-')
          from information_schema.columns
         where table_schema = 'public' and table_name = 'mia_settings' and column_name in ('pause_from', 'pause_until'));
  out := out || format(E'\n  columns = %s -> %s', v,
    case when v = 'pause_from date, pause_until date' then 'pass' else 'FAIL (expected pause_from date, pause_until date)' end);
  v := (select coalesce(s.pause_from::text, 'null') || ' / ' || coalesce(s.pause_until::text, 'null') from public.mia_settings s where s.id);
  out := out || format(E'\n  live pause = %s -> %s', v,
    case when v = '2026-12-01 / 2027-02-07' then 'pass' else 'FAIL (expected 2026-12-01 / 2027-02-07)' end);
  v := md5((select prosrc from pg_proc where oid = to_regprocedure('public.mia_email_candidates(timestamptz)')));
  out := out || format(E'\n  body md5 = %s -> %s', v,
    case when v = '989a57897c37cd031808c3962669912c' then 'pass' else 'FAIL (expected 989a5789...)' end);
  v := (select p.proacl::text || ' secdef=' || p.prosecdef || ' ' || coalesce(p.proconfig::text, '-')
          from pg_proc p where p.oid = to_regprocedure('public.mia_email_candidates(timestamptz)'));
  out := out || format(E'\n  acl = %s -> %s', v,
    case when not has_function_privilege('anon', 'public.mia_email_candidates(timestamptz)', 'execute')
          and not has_function_privilege('authenticated', 'public.mia_email_candidates(timestamptz)', 'execute')
          and has_function_privilege('service_role', 'public.mia_email_candidates(timestamptz)', 'execute')
          and v like '%secdef=true {search_path=public}'
         then 'pass' else 'FAIL (expected service_role only, security definer, search_path=public)' end);

  -- ------------------------------------------- part 1: production data, live schedule
  foreach t in array array[now(), (timestamp '2026-11-28 15:30') at time zone syd] loop
    create temp table v187_set on commit drop as select * from public.mia_email_candidates(t);
    update public.mia_settings set pause_from = null, pause_until = null where id;
    create temp table v187_null on commit drop as select * from public.mia_email_candidates(t);
    update public.mia_settings set pause_from = '2026-12-01', pause_until = '2027-02-07' where id;
    select count(*) into n1 from v187_set;
    select count(*) into n2 from v187_null;
    select count(*) into d1 from (select * from v187_set except all select * from v187_null) x;
    select count(*) into d2 from (select * from v187_null except all select * from v187_set) x;
    out := out || format(E'\n  prod %s: rows paused-config %s / null-config %s, differ %s+%s -> %s',
      to_char(t at time zone syd, 'YYYY-MM-DD HH24:MI'), n1, n2, d1, d2,
      case when n1 = n2 and d1 = 0 and d2 = 0 then 'pass' else 'FAIL (expected identical)' end);
    drop table v187_set; drop table v187_null;
  end loop;

  -- ------------------------------------------- part 2: fixtures, pause pinned
  update public.mia_settings set settle_days = 2, gate_lookback_days = 3, gate_min_ratio = 0.5,
                                 gate_baseline_weeks = 6, max_late_days = 7,
                                 pause_from = '2026-12-01', pause_until = '2027-02-07' where id;
  update public.mia_codes set days = case code when 'M1' then 10 when 'M2' then 14 when 'M3' then 21 else 30 end,
                              seq  = case code when 'M1' then 1 when 'M2' then 2 when 'M3' then 3 else 4 end;

  -- every row for one member: code@anchor, comma-separated; '-' = none
  create function pg_temp.v187_due(p_st uuid, p_day date) returns text language sql stable as $f$
    select coalesce(string_agg(c.code || '@' || split_part(c.period_key, ':', 2), ',' order by c.code, c.recipient), '-')
      from public.mia_email_candidates((p_day + time '15:30') at time zone 'Australia/Sydney') c
     where c.student_id = p_st
  $f$;
  -- several members at once, for the "zero rows" days
  create function pg_temp.v187_any(p_sts uuid[], p_day date) returns text language sql stable as $f$
    select coalesce(string_agg(c.code || '@' || split_part(c.period_key, ':', 2), ',' order by c.code), '-')
      from public.mia_email_candidates((p_day + time '15:30') at time zone 'Australia/Sydney') c
     where c.student_id = any(p_sts)
  $f$;
  create function pg_temp.v187_r(p_st uuid, p_days date[]) returns text language sql stable as $f$
    select coalesce(string_agg(dd::text, ',' order by dd), '-')
      from unnest(p_days) dd
     where exists (select 1 from public.mia_email_candidates((dd + time '15:30') at time zone 'Australia/Sydney') c
                    where c.student_id = p_st and c.code = 'R')
  $f$;
  create function pg_temp.v187_sent(p_st uuid, p_ep text, p_code text) returns void language sql as $f$
    insert into public.email_sends (kind, period_key, student_id, recipient_email, status, sent_at)
    values ('mia', p_st::text || ':' || p_ep || ':' || p_code, p_st,
            (select s.email from public.students s where s.id = p_st), 'sent', now())
  $f$;
  create function pg_temp.v187_member(p_tag text) returns uuid language sql as $f$
    insert into public.students (full_name, first_name, last_name, prog, email, active, standing)
    values ('zz v187 ' || p_tag, 'Zz', upper(p_tag), 'adult', 'zz-v187-' || p_tag || '@example.invalid', true, 'ok')
    returning id
  $f$;
  create function pg_temp.v187_class(p_st uuid, p_day date, p_conf timestamptz default null) returns void language sql as $f$
    insert into public.attendance (student_id, status, class_date, class_type, confirmed_at)
    values (p_st, 'present', p_day, 'beg', coalesce(p_conf, (p_day + time '20:00') at time zone 'Australia/Sydney'))
  $f$;

  a  := pg_temp.v187_member('a');   perform pg_temp.v187_class(a, '2026-11-03');           -- absent since 3 Nov
  b  := pg_temp.v187_member('b');   perform pg_temp.v187_class(b, '2026-10-31');           -- 40 days on 10 Dec
  c  := pg_temp.v187_member('c');   perform pg_temp.v187_class(c, '2026-11-28');           -- M1 due 10 Dec
  c2 := pg_temp.v187_member('c2');  perform pg_temp.v187_class(c2, '2027-01-25');          -- M1 due 6 Feb
  dr := pg_temp.v187_member('d');   perform pg_temp.v187_class(dr, '2026-11-01');          -- returns 9 Dec
  perform pg_temp.v187_sent(dr, '2026-11-01', 'M1');  perform pg_temp.v187_class(dr, '2026-12-09');
  e  := pg_temp.v187_member('e');   perform pg_temp.v187_class(e, '2026-11-01');           -- returns 15 Jan, card same day
  perform pg_temp.v187_sent(e, '2026-11-01', 'M1');   perform pg_temp.v187_class(e, '2027-01-15');
  e2 := pg_temp.v187_member('e2');  perform pg_temp.v187_class(e2, '2026-11-01');          -- returns 15 Jan, card entered 8 Feb
  perform pg_temp.v187_sent(e2, '2026-11-01', 'M1');
  perform pg_temp.v187_class(e2, '2027-01-15', (timestamp '2027-02-08 20:00') at time zone syd);
  f  := pg_temp.v187_member('f');   perform pg_temp.v187_class(f, '2026-11-03');           -- trains 10 Feb, then stops
  perform pg_temp.v187_class(f, '2027-02-10');
  g  := pg_temp.v187_member('g');   perform pg_temp.v187_class(g, '2026-10-20');           -- returns 27 Nov (before the pause)
  perform pg_temp.v187_sent(g, '2026-10-20', 'M1');   perform pg_temp.v187_class(g, '2026-11-27');
  h  := pg_temp.v187_member('h');   perform pg_temp.v187_class(h, '2026-11-16');           -- M1 due 28 Nov
  i  := pg_temp.v187_member('i');   perform pg_temp.v187_class(i, '2026-11-03');           -- fresh M1 sent, returns 22 Feb
  perform pg_temp.v187_sent(i, '2027-02-07', 'M1');   perform pg_temp.v187_class(i, '2027-02-22');

  -- before the pause: what 147 returns
  v := pg_temp.v187_due(a, '2026-11-28') || ' | ' || pg_temp.v187_due(h, '2026-11-28') || ' | ' || pg_temp.v187_due(g, '2026-11-28');
  out := out || format(E'\n  28 Nov (before): a | h | g(R, returned 27 Nov) = %s -> %s', v,
    case when v = 'M3@2026-11-03 | M1@2026-11-16 | R@2026-10-20' then 'pass' else 'FAIL (expected M3@2026-11-03 | M1@2026-11-16 | R@2026-10-20)' end);
  perform pg_temp.v187_sent(a, '2026-11-03', 'M3');                                         -- as the 28 Nov run would

  -- inside the pause: nothing at all
  v := pg_temp.v187_any(array[a, b, c, c2, dr, e, e2, f, g, h, i], '2026-12-10');
  out := out || format(E'\n  10 Dec (paused): all, incl. b 40 days, c M1 due, d returned 9 Dec = %s -> %s', v,
    case when v = '-' then 'pass' else 'FAIL (expected -)' end);
  v := pg_temp.v187_any(array[a, b, c, c2, dr, e, e2, f, g, h, i], '2027-02-06');
  out := out || format(E'\n  6 Feb (paused): all, incl. c2 M1 due = %s -> %s', v,
    case when v = '-' then 'pass' else 'FAIL (expected -)' end);

  -- the day it resumes: fresh anchor, nothing due
  v := pg_temp.v187_any(array[a, b, c, c2, dr, e, e2, f, g, h, i], '2027-02-07');
  out := out || format(E'\n  7 Feb (resumes): every member absent across the pause = %s -> %s', v,
    case when v = '-' then 'pass' else 'FAIL (expected -)' end);

  -- a: M1 exactly at 7 Feb + 10 + 2, never a later code first; M2 after M1 went
  v := pg_temp.v187_due(a, '2027-02-18') || ' | ' || pg_temp.v187_due(a, '2027-02-19') || ' | ' || pg_temp.v187_due(a, '2027-02-20');
  out := out || format(E'\n  a 18 | 19 | 20 Feb = %s -> %s', v,
    case when v = '- | M1@2027-02-07 | M1@2027-02-07' then 'pass' else 'FAIL (expected - | M1@2027-02-07 | M1@2027-02-07)' end);
  perform pg_temp.v187_sent(a, '2027-02-07', 'M1');
  v := pg_temp.v187_due(a, '2027-02-22') || ' | ' || pg_temp.v187_due(a, '2027-02-25');
  out := out || format(E'\n  a after M1 sent: 22 | 25 Feb = %s -> %s', v,
    case when v = '- | M2@2027-02-07' then 'pass' else 'FAIL (expected - | M2@2027-02-07)' end);

  -- returned during the pause: no R, ever (card on time / card entered after the pause)
  v := pg_temp.v187_r(e, array['2027-01-16', '2027-02-06', '2027-02-07', '2027-02-08', '2027-02-09', '2027-02-20', '2027-02-25']::date[]);
  out := out || format(E'\n  e back 15 Jan: days with an R = %s -> %s', v, case when v = '-' then 'pass' else 'FAIL (expected -)' end);
  v := pg_temp.v187_r(e2, array['2027-02-07', '2027-02-08', '2027-02-09', '2027-02-10', '2027-02-20', '2027-02-25']::date[]);
  out := out || format(E'\n  e2 back 15 Jan, card 8 Feb: days with an R = %s -> %s', v, case when v = '-' then 'pass' else 'FAIL (expected -)' end);

  -- trained after the pause: anchor is that class, not 7 Feb
  v := pg_temp.v187_due(f, '2027-02-19') || ' | ' || pg_temp.v187_due(f, '2027-02-21') || ' | ' || pg_temp.v187_due(f, '2027-02-22');
  out := out || format(E'\n  f trained 10 Feb: 19 | 21 | 22 Feb = %s -> %s', v,
    case when v = '- | - | M1@2027-02-10' then 'pass' else 'FAIL (expected - | - | M1@2027-02-10)' end);

  -- R still works after the pause, for the fresh episode
  v := pg_temp.v187_due(i, '2027-02-23');
  out := out || format(E'\n  i fresh M1 sent, back 22 Feb: 23 Feb = %s -> %s', v,
    case when v = 'R@2027-02-07' then 'pass' else 'FAIL (expected R@2027-02-07)' end);

  -- ------------------------------------------- part 3: pause NULL = 147
  update public.mia_settings set pause_from = null, pause_until = null where id;
  v := pg_temp.v187_due(h, '2026-11-28') || ' | ' || pg_temp.v187_due(g, '2026-11-28')
       || ' | ' || pg_temp.v187_due(c, '2026-12-10') || ' | ' || pg_temp.v187_due(dr, '2026-12-10')
       || ' | ' || pg_temp.v187_due(b, '2026-12-10') || ' | ' || pg_temp.v187_due(c2, '2027-02-06')
       || ' | ' || pg_temp.v187_due(e, '2027-01-16') || ' | ' || pg_temp.v187_due(e2, '2027-02-08')
       || ' | ' || pg_temp.v187_due(a, '2027-02-20') || ' | ' || pg_temp.v187_due(f, '2027-02-22')
       || ' | ' || pg_temp.v187_due(i, '2027-02-23');
  out := out || format(E'\n  NULL pause, 147: h 28Nov | g 28Nov | c 10Dec | d 10Dec | b 10Dec | c2 6Feb | e 16Jan | e2 8Feb | a 20Feb | f 22Feb | i 23Feb = %s -> %s', v,
    case when v = 'M1@2026-11-16 | R@2026-10-20 | M1@2026-11-28 | R@2026-11-01 | - | M1@2027-01-25 | R@2026-11-01 | M3@2027-01-15,R@2026-11-01 | - | M1@2027-02-10 | -'
         then 'pass'
         else 'FAIL (expected M1@2026-11-16 | R@2026-10-20 | M1@2026-11-28 | R@2026-11-01 | - | M1@2027-01-25 | R@2026-11-01 | M3@2027-01-15,R@2026-11-01 | - | M1@2027-02-10 | -)' end);

  npass := (length(out) - length(replace(out, '-> pass', ''))) / length('-> pass');
  nfail := (length(out) - length(replace(out, '-> FAIL', ''))) / length('-> FAIL');
  if npass > 0 and nfail = 0 then
    raise exception 'V187 PASS (% checks, rolled back):%', npass, out;
  else
    raise exception 'V187 FAIL (% pass, % fail, rolled back):%', npass, nfail, coalesce(nullif(out, ''), E'\n  (no checks ran)');
  end if;
end $$;
