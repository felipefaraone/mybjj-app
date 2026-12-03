-- 205_title_streak_verify.sql
--
-- Run AFTER 205 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/205_title_streak_verify.sql
-- ONE DO block. It always ends in an exception, so everything it made is rolled back:
--   ERROR:  V205 PASS (n)          every check held
--   ERROR:  V205 FAIL <check>: ... the first check that did not
-- People are real and picked by SELECT (an approved member A with a students row, four
-- more active students, two gyms). The races, divisions, closes and results are made
-- here, in 2020, with every NOT NULL / CHECK / UNIQUE of competitions,
-- competition_divisions, competition_month_closes, competition_results and tv_screens
-- (read from pg_constraint / information_schema before writing this) satisfied:
-- monthly = no starts_on / ends_on; one division per (race, gym, audience); a close's
-- period_to is the month's last day; one result per (race, month, student); a TV's
-- token_hash is 64 hex.
--
-- Race X (monthly, active), division "U adult" (gym U) and "U2 adult" (gym U2):
--   month  U adult                         U2 adult
--   Jan    A 1st                            E 1st
--   Feb    A 1st, E 3rd (E moved to U)      (no 1st)
--   Mar    B 1st, A 2nd                     E 1st
--   Apr    A 1st
--   May    (no close)
--   Jun    A and C tied 1st
--   Jul    nobody 1st (A on 0 points)
--   Aug    A and C tied 1st                 D 1st
--   Sep    A 1st, B 2nd                     D 1st, hidden from the leaderboard
-- Race Y (monthly, archived): Sep, A 1st.

do $$
declare
  n    integer := 0;
  v_A    uuid; v_A_user uuid; v_B uuid; v_C uuid; v_D uuid; v_E uuid;
  v_U    uuid; v_U2 uuid;
  v_X    uuid; v_Y uuid; v_dU uuid; v_dU2 uuid; v_dY uuid;
  v_tvU  uuid; v_tvU2 uuid;
  m    date;
  got  text;
  j    jsonb;

  lbl  text;
begin
  -- -------------------------------------------------------------------------
  -- people and gyms (real rows)
  -- -------------------------------------------------------------------------
  select s.id, s.user_id, s.unit_id into v_A, v_A_user, v_U
    from public.students s join public.users u on u.id = s.user_id
   where s.active and u.status = 'approved' and u.role = 'student'
   order by s.created_at limit 1;
  if v_A is null then raise exception 'V205 FAIL setup: no approved member with a students row'; end if;
  select x.id into v_B from public.students x where x.active and x.id <> v_A order by x.created_at limit 1;
  select x.id into v_C from public.students x where x.active and x.id not in (v_A, v_B) order by x.created_at limit 1;
  select x.id into v_D from public.students x where x.active and x.id not in (v_A, v_B, v_C) order by x.created_at limit 1;
  select x.id into v_E from public.students x where x.active and x.id not in (v_A, v_B, v_C, v_D) order by x.created_at limit 1;
  select u.id into v_U2 from public.units u where u.id <> v_U order by u.id limit 1;
  if v_E is null or v_U2 is null then raise exception 'V205 FAIL setup: need 5 active students and 2 gyms'; end if;

  -- -------------------------------------------------------------------------
  -- races, divisions, closes, results
  -- -------------------------------------------------------------------------
  insert into public.competitions (name, kind, status) values ('zz205 X', 'monthly', 'active') returning id into v_X;
  insert into public.competitions (name, kind, status) values ('zz205 Y', 'monthly', 'archived') returning id into v_Y;
  insert into public.competition_divisions (competition_id, unit_id, audience, label) values (v_X, v_U, 'adult', 'zz205 U adult') returning id into v_dU;
  insert into public.competition_divisions (competition_id, unit_id, audience, label) values (v_X, v_U2, 'adult', 'zz205 U2 adult') returning id into v_dU2;
  insert into public.competition_divisions (competition_id, unit_id, audience, label) values (v_Y, v_U, 'adult', 'zz205 Y adult') returning id into v_dY;

  foreach m in array array['2020-01-01','2020-02-01','2020-03-01','2020-04-01','2020-06-01','2020-07-01','2020-08-01','2020-09-01']::date[] loop
    insert into public.competition_month_closes (competition_id, period_from, period_to, published_at)
    values (v_X, m, (m + interval '1 month' - interval '1 day')::date,
            ((m + interval '1 month')::date + time '12:00') at time zone 'Australia/Sydney');
  end loop;
  insert into public.competition_month_closes (competition_id, period_from, period_to, published_at)
  values (v_Y, '2020-09-01', '2020-09-30', timestamp '2020-10-01 12:00' at time zone 'Australia/Sydney');

  insert into public.competition_results (competition_id, period_from, period_to, division_id, student_id, points, rank, prize_rank, payload)
  select v.comp, v.pf, (v.pf + interval '1 month' - interval '1 day')::date, v.div, v.sid, v.pts, v.pr, v.pr,
         jsonb_build_object('unit_id', v.unit, 'audience', 'adult', 'division_label', 'zz205',
                            'display_name', 'zz205 ' || v.nm, 'minor', false, 'belt', 'blue', 'degree', 1,
                            'leaderboard_hidden', v.hidden, 'prize_eligible', true, 'classes_count', 12)
    from (values
      (v_X, date '2020-01-01', v_dU,  v_U,  v_A, 40, 1,    false, 'A'),
      (v_X, date '2020-01-01', v_dU2, v_U2, v_E, 30, 1,    false, 'E'),
      (v_X, date '2020-02-01', v_dU,  v_U,  v_A, 40, 1,    false, 'A'),
      (v_X, date '2020-02-01', v_dU,  v_U,  v_E, 10, 3,    false, 'E'),
      (v_X, date '2020-03-01', v_dU,  v_U,  v_B, 50, 1,    false, 'B'),
      (v_X, date '2020-03-01', v_dU,  v_U,  v_A, 40, 2,    false, 'A'),
      (v_X, date '2020-03-01', v_dU2, v_U2, v_E, 30, 1,    false, 'E'),
      (v_X, date '2020-04-01', v_dU,  v_U,  v_A, 40, 1,    false, 'A'),
      (v_X, date '2020-06-01', v_dU,  v_U,  v_A, 40, 1,    false, 'A'),
      (v_X, date '2020-06-01', v_dU,  v_U,  v_C, 40, 1,    false, 'C'),
      (v_X, date '2020-07-01', v_dU,  v_U,  v_A, 0,  null, false, 'A'),
      (v_X, date '2020-08-01', v_dU,  v_U,  v_A, 40, 1,    false, 'A'),
      (v_X, date '2020-08-01', v_dU,  v_U,  v_C, 40, 1,    false, 'C'),
      (v_X, date '2020-08-01', v_dU2, v_U2, v_D, 30, 1,    false, 'D'),
      (v_X, date '2020-09-01', v_dU,  v_U,  v_A, 40, 1,    false, 'A'),
      (v_X, date '2020-09-01', v_dU,  v_U,  v_B, 20, 2,    false, 'B'),
      (v_X, date '2020-09-01', v_dU2, v_U2, v_D, 30, 1,    true,  'D'),
      (v_Y, date '2020-09-01', v_dY,  v_U,  v_A, 40, 1,    false, 'A')
    ) v(comp, pf, div, unit, sid, pts, pr, hidden, nm);

  -- -------------------------------------------------------------------------
  -- S. the source (_month_title_rows -> _month_title_streak), raw rows
  -- -------------------------------------------------------------------------
  for got, lbl, j in
    select coalesce(t.streak::text, 'null') || '/' || coalesce(t.is_latest::text, 'missing'), c.label, null::jsonb
      from (values
        ('S1 A Jan, first title = 1',                          v_X, '2020-01-01'::date, v_A, '1/false'),
        ('S2 A Feb, 2-month run = 2',                          v_X, '2020-02-01'::date, v_A, '2/false'),
        ('S3 B Mar, someone else 1st = 1',                     v_X, '2020-03-01'::date, v_B, '1/false'),
        ('S4 A Mar, 2nd place: streak null',                   v_X, '2020-03-01'::date, v_A, 'null/false'),
        ('S5 A Apr, after B''s 1st: restart at 1',             v_X, '2020-04-01'::date, v_A, '1/false'),
        ('S6 A Jun, May has no close: skipped = 2',            v_X, '2020-06-01'::date, v_A, '2/false'),
        ('S7 C Jun, tied 1st, A 1st before: 1',                v_X, '2020-06-01'::date, v_C, '1/false'),
        ('S8 A Aug, Jul has no 1st: skipped = 3',              v_X, '2020-08-01'::date, v_A, '3/false'),
        ('S9 C Aug, tie counts for both: 2',                   v_X, '2020-08-01'::date, v_C, '2/false'),
        ('S10 A Sep, latest close: 4, is_latest',              v_X, '2020-09-01'::date, v_A, '4/true'),
        ('S11 B Sep, 2nd place: null, is_latest',              v_X, '2020-09-01'::date, v_B, 'null/true'),
        ('S12 E Feb, 3rd place: null',                         v_X, '2020-02-01'::date, v_E, 'null/false'),
        ('S13 E Mar, moved gym in Feb: restart at 1',          v_X, '2020-03-01'::date, v_E, '1/false'),
        ('S14 D Sep, hidden member: raw streak 2',             v_X, '2020-09-01'::date, v_D, '2/true'),
        ('S15 A Sep in race Y (archived): 1, not latest',      v_Y, '2020-09-01'::date, v_A, '1/false')
      ) c(label, comp, pf, sid, want)
      left join public._month_title_rows(c.comp, c.pf) t on t.student_id = c.sid
     where coalesce(t.streak::text, 'null') || '/' || coalesce(t.is_latest::text, 'missing') is distinct from c.want
  loop
    raise exception 'V205 FAIL %: got %', lbl, got;
  end loop;
  n := n + 15;

  if position('c_skip_empty constant boolean := true' in
              (select prosrc from pg_proc where oid = to_regprocedure('public._month_title_streak(uuid, date, uuid)'))) = 0 then
    raise exception 'V205 FAIL S16 c_skip_empty is not the one named constant set to true';
  end if;
  n := n + 1;

  -- the Wall card (172) still reads the same source
  if (select count(*) from public._month_champions(v_X, '2020-09-01')) <> 3 then
    raise exception 'V205 FAIL S17 _month_champions(X, Sep) rows % (want 3: A, B, Anonymous)', (select count(*) from public._month_champions(v_X, '2020-09-01'));
  end if;
  n := n + 1;

  -- -------------------------------------------------------------------------
  -- M. as member A (authenticated): competition_month_titles, my_month_title_share
  -- -------------------------------------------------------------------------
  perform set_config('request.jwt.claims', json_build_object('sub', v_A_user::text, 'role', 'authenticated')::text, true);
  execute 'set local role authenticated';

  select string_agg(to_char(t.period_from, 'Mon') || ':' || t.place || ':' || coalesce(t.streak::text, '-') || ':' || t.is_latest::text,
                    ' ' order by t.period_from)
    into got
    from public.competition_month_titles() t
   where t.competition_id = v_X and t.student_id = v_A;
  if got is distinct from 'Jan:1:1:false Feb:1:2:false Mar:2:-:false Apr:1:1:false Jun:1:2:false Aug:1:3:false Sep:1:4:true' then
    raise exception 'V205 FAIL M1 competition_month_titles for v_A: %', got;
  end if;
  n := n + 1;

  if exists (select 1 from public.competition_month_titles() t where t.competition_id = v_X and t.student_id = v_D and t.period_from = '2020-09-01') then
    raise exception 'V205 FAIL M2 a hidden member''s title reached another member';
  end if;
  select coalesce(t.streak::text, '-') into got from public.competition_month_titles() t
   where t.competition_id = v_X and t.student_id = v_D and t.period_from = '2020-08-01';
  if got is distinct from '1' then raise exception 'V205 FAIL M3 v_D Aug streak %', got; end if;
  n := n + 2;

  select t.place || ':' || coalesce(t.streak::text, '-') || ':' || t.is_latest::text || ':' || t.classes
    into got from public.my_month_title_share(v_X, '2020-09-15') t;
  if got is distinct from '1:4:true:12' then raise exception 'V205 FAIL M4 my_month_title_share Sep: %', got; end if;
  select t.place || ':' || coalesce(t.streak::text, '-') || ':' || t.is_latest::text
    into got from public.my_month_title_share(v_X, '2020-08-01') t;
  if got is distinct from '1:3:false' then raise exception 'V205 FAIL M5 my_month_title_share Aug (a past month): %', got; end if;
  select t.place || ':' || coalesce(t.streak::text, '-') || ':' || t.is_latest::text
    into got from public.my_month_title_share(v_X, '2020-03-01') t;
  if got is distinct from '2:-:false' then raise exception 'V205 FAIL M6 my_month_title_share Mar (2nd): %', got; end if;
  n := n + 3;

  execute 'reset role';
  perform set_config('request.jwt.claims', '', true);

  -- -------------------------------------------------------------------------
  -- T. _tv_payload: last month's rows carry streak; never for a hidden member
  -- -------------------------------------------------------------------------
  insert into public.tv_screens (name, unit_id, token_hash, active)
  values ('zz205 U', v_U, encode(sha256(convert_to('zz205-U-' || v_U::text, 'UTF8')), 'hex'), true) returning id into v_tvU;
  insert into public.tv_screens (name, unit_id, token_hash, active)
  values ('zz205 U2', v_U2, encode(sha256(convert_to('zz205-U2-' || v_U2::text, 'UTF8')), 'hex'), true) returning id into v_tvU2;

  j := public._tv_payload(v_tvU, '2020-10-03', '03:00') -> 'last_results';
  got := concat_ws(' ', j ->> 'month_start', j -> 'adult' -> 0 ->> 'rank', j -> 'adult' -> 0 ->> 'streak',
                   j -> 'adult' -> 1 ->> 'rank', coalesce(j -> 'adult' -> 1 ->> 'streak', 'null'),
                   ((j -> 'adult' -> 1) ? 'streak')::text);
  if got is distinct from '2020-09-01 1 4 2 null true' then raise exception 'V205 FAIL T1 TV gym U: %', got; end if;
  n := n + 1;

  j := public._tv_payload(v_tvU2, '2020-10-03', '03:00') -> 'last_results';
  got := concat_ws(' ', j -> 'adult' -> 0 ->> 'name', j -> 'adult' -> 0 ->> 'anonymous', coalesce(j -> 'adult' -> 0 ->> 'streak', 'null'));
  if got is distinct from 'Anonymous true null' then raise exception 'V205 FAIL T2 TV gym U2, hidden 1st: %', got; end if;
  n := n + 1;

  -- -------------------------------------------------------------------------
  -- P. grants of the touched functions (what 174 / 182 / 199 left)
  -- -------------------------------------------------------------------------
  if has_function_privilege('authenticated', 'public._month_title_streak(uuid, date, uuid)', 'execute')
     or has_function_privilege('anon', 'public._month_title_streak(uuid, date, uuid)', 'execute')
     or has_function_privilege('authenticated', 'public._month_title_rows(uuid, date)', 'execute')
     or has_function_privilege('authenticated', 'public._tv_payload(uuid, date, time)', 'execute')
     or not has_function_privilege('authenticated', 'public.competition_month_titles()', 'execute')
     or not has_function_privilege('authenticated', 'public.my_month_title_share(uuid, date)', 'execute')
     or has_function_privilege('anon', 'public.competition_month_titles()', 'execute')
     or has_function_privilege('anon', 'public.my_month_title_share(uuid, date)', 'execute') then
    raise exception 'V205 FAIL P1 grants';
  end if;
  n := n + 1;

  raise exception 'V205 PASS (%)', n;
end $$;
