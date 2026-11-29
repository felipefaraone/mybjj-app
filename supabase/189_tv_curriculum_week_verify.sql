-- 189_tv_curriculum_week_verify.sql
--
-- One DO block that ENDS WITH RAISE EXCEPTION carrying its results: the
-- "ERROR:  V189 ..." message IS the report, and nothing in the block persists
-- (fixture units, screen, weeks, classes and the pg_temp copy of 181 included).
-- First line: "V189 PASS (n checks, rolled back)" only when every check passed
-- and there was at least one; otherwise "V189 FAIL". An empty report is a FAIL.
--
--   A  catalog: _tv_payload is 189's text; _cycle_week invoker, search_path public,
--      not executable by anon / authenticated.
--   B  _cycle_week = the app's cycleWeekForDate for 48 instants (expected values
--      computed by running the real index.html function in Node with
--      TZ=Australia/Sydney; SQL gets the Sydney date of the same instant):
--      before the anchor, the anchor day, Sunday 23:59 / Monday 00:00 in AEST and
--      AEDT, UTC midnight vs Sydney midnight, DST changes, the wrap to week 1, a
--      Wednesday anchor, length 0 (-> 18) and -3 (-> 1), no anchor.
--   C  the curriculum block: week found through a row with week_start set;
--      {t, video} and text items, blanks dropped; week / of / starts_on / ends_on;
--      tie-break week_start nulls first, then created_at (only when programme_weeks
--      has no unique constraint on (unit_id, week_index): production has one,
--      programme_weeks_unit_id_week_index_key, so two rows of one week cannot exist
--      there and the line reads "skip", counted neither pass nor fail); Kids / adult tag
--      routing; skipped with no anchor, no row, empty content; a non-array
--      stand_up is read as empty.
--   D  playlist: the curriculum screens sit right after that audience's chase
--      (when there is one), weight 1.0, seconds sum to 90; kids class on -> only
--      the kids one; adults class on -> only the adults one.
--   E  same inputs, 181 vs 189: every key but 'curriculum' and 'playlist'
--      identical; the playlist's screens identical once the curriculum screens are
--      removed; with no curriculum (no anchor) the whole payload identical apart
--      from the 'curriculum' key.
-- Fixtures: units named 'zz189 ...', one tv_screens row, programme_weeks rows,
-- two classes, two divisions in the active monthly race with four members and
-- their attendance, all on the fixture unit only.
--
-- Built and tested on a local rebuild (the numbered migrations replayed), which
-- needs stand-ins for live objects the repo does not create:
--   tables   trial_sessions, class_exceptions
--   columns  classes.level, classes.uniform; students.grade, gi_grade, nogi_grade
--   shape    programme_weeks.week_start nullable;
--            programme_weeks unique (unit_id, week_index)
--            (programme_weeks_unit_id_week_index_key);
--            attendance_student_class_date_uniq; students_select policy for public
--   function search_students_all_units (supabase/_snapshot_search_students_all_units.sql)

do $v189$
declare
  out text := ''; c boolean; npass integer := 0; nfail integer := 0;
  u uuid; scr uuid; r1 uuid; r2 uuid; r3 uuid; cl uuid;
  d constant date := '2026-11-18';        -- a Wednesday; anchor 2026-07-27 -> week 17 of 18
  t0 constant time := '05:00';            -- no class running
  p jsonb; q jsonb; scr_a text[]; scr_b text[]; k text; x record; bad text; n integer;
  ids jsonb := '{}'::jsonb;
  mc uuid; sid uuid; aud text; i integer;
  uq text;                                -- name of a unique constraint on programme_weeks (unit_id, week_index), if any
begin
  -- ---------------------------------------------------------------- A
  c := coalesce((md5((select prosrc from pg_proc where oid = to_regprocedure('public._tv_payload(uuid, date, time)'))) = 'c4a6ad42f787b97edf6d34e5130f275a'), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '_tv_payload body md5 = ' || coalesce(md5((select prosrc from pg_proc where oid = to_regprocedure('public._tv_payload(uuid, date, time)'))), 'missing') || ' (expected c4a6ad42..., 189)';
  c := coalesce((to_regprocedure('public._cycle_week(uuid, date)') is not null), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '_cycle_week(uuid, date) exists';
  if to_regprocedure('public._cycle_week(uuid, date)') is null then
    raise exception 'V189 FAIL (% pass, % fail, rolled back):%', npass, nfail, out || E'\n  (stopped: no _cycle_week, nothing else can be checked)';
  end if;
  c := coalesce((exists (select 1 from pg_proc p where p.oid = to_regprocedure('public._cycle_week(uuid, date)')
                    and not p.prosecdef and p.proconfig::text = '{search_path=public}'
                    and not has_function_privilege('anon', p.oid, 'execute')
                    and not has_function_privilege('authenticated', p.oid, 'execute'))), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '_cycle_week: SECURITY INVOKER, search_path public, no execute for anon / authenticated';

  -- ---------------------------------------------------------------- B
  insert into public.units (name, cycle_anchor_date, cycle_length_weeks) values ('zz189 mon18', '2026-07-27', 18) returning id into u; ids := ids || jsonb_build_object('mon18', u);
  insert into public.units (name, cycle_anchor_date, cycle_length_weeks) values ('zz189 wed5',  '2026-07-29', 5)  returning id into u; ids := ids || jsonb_build_object('wed5', u);
  insert into public.units (name, cycle_anchor_date, cycle_length_weeks) values ('zz189 len0',  '2026-07-27', 0)  returning id into u; ids := ids || jsonb_build_object('len0', u);
  insert into public.units (name, cycle_anchor_date, cycle_length_weeks) values ('zz189 neg3',  '2026-07-27', -3) returning id into u; ids := ids || jsonb_build_object('neg3', u);
  insert into public.units (name, cycle_anchor_date, cycle_length_weeks) values ('zz189 none',  null, 18)         returning id into u; ids := ids || jsonb_build_object('none', u);
  n := 0; bad := '';
  for x in
    select v.tag, v.ts, v.want, v.note,
           public._cycle_week((ids ->> v.tag)::uuid, (v.ts at time zone 'Australia/Sydney')::date) as got
      from (values
    ('mon18', '2026-07-27T02:00:00Z'::timestamptz, 1, 'anchor day'),
    ('mon18', '2026-07-26T14:00:00Z'::timestamptz, 1, 'anchor Mon 00:00 AEST'),
    ('mon18', '2026-07-26T13:59:00Z'::timestamptz, 18, 'Sun 23:59 AEST before anchor'),
    ('mon18', '2026-07-26T02:00:00Z'::timestamptz, 18, 'day before anchor'),
    ('mon18', '2026-07-20T02:00:00Z'::timestamptz, 18, 'week before anchor'),
    ('mon18', '2026-03-15T02:00:00Z'::timestamptz, 17, 'months before anchor'),
    ('mon18', '2025-01-01T02:00:00Z'::timestamptz, 9, 'year before anchor'),
    ('mon18', '2020-02-29T02:00:00Z'::timestamptz, 8, 'leap day 2020, long before'),
    ('mon18', '2026-08-02T13:59:00Z'::timestamptz, 1, 'Sun 23:59 week 1'),
    ('mon18', '2026-08-02T14:00:00Z'::timestamptz, 2, 'Mon 00:00 week 2'),
    ('mon18', '2026-10-03T13:59:00Z'::timestamptz, 10, 'Sat before DST'),
    ('mon18', '2026-10-04T13:00:00Z'::timestamptz, 11, 'Mon 00:00 AEDT after DST start'),
    ('mon18', '2026-10-04T12:59:00Z'::timestamptz, 10, 'Sun 23:59 AEDT'),
    ('mon18', '2026-11-29T12:59:00Z'::timestamptz, 18, 'Sun 23:59 AEDT wk18'),
    ('mon18', '2026-11-29T13:00:00Z'::timestamptz, 1, 'Mon 00:00 AEDT wrap to 1'),
    ('mon18', '2026-11-29T23:59:00Z'::timestamptz, 1, 'UTC Sun 23:59 = Syd Mon'),
    ('mon18', '2026-11-30T00:00:00Z'::timestamptz, 1, 'UTC midnight Mon'),
    ('mon18', '2026-11-30T12:59:00Z'::timestamptz, 1, 'UTC Mon 12:59 = Syd Mon 23:59'),
    ('mon18', '2026-11-30T13:00:00Z'::timestamptz, 1, 'UTC Mon 13:00 = Syd Tue'),
    ('mon18', '2026-12-06T12:59:00Z'::timestamptz, 1, 'Sun 23:59 end of wrap week'),
    ('mon18', '2026-12-06T13:00:00Z'::timestamptz, 2, 'Mon 00:00 week 2 again'),
    ('mon18', '2027-04-03T13:00:00Z'::timestamptz, 18, 'Sun before DST end'),
    ('mon18', '2027-04-04T14:00:00Z'::timestamptz, 1, 'Mon 00:00 AEST after DST end'),
    ('mon18', '2028-02-29T03:00:00Z'::timestamptz, 12, 'leap day 2028'),
    ('mon18', '2030-06-15T02:00:00Z'::timestamptz, 5, 'far future'),
    ('mon18', '2026-12-31T13:00:00Z'::timestamptz, 5, 'new year Syd'),
    ('mon18', '2026-12-31T12:59:00Z'::timestamptz, 5, 'NYE Syd'),
    ('wed5', '2026-07-29T02:00:00Z'::timestamptz, 1, 'wed anchor day'),
    ('wed5', '2026-07-28T02:00:00Z'::timestamptz, 5, 'day before wed anchor'),
    ('wed5', '2026-08-04T13:59:00Z'::timestamptz, 1, 'Tue 23:59 AEST'),
    ('wed5', '2026-08-04T14:00:00Z'::timestamptz, 2, 'Wed 00:00 AEST'),
    ('wed5', '2026-11-30T02:00:00Z'::timestamptz, 3, 'wed5 today'),
    ('wed5', '2026-01-01T02:00:00Z'::timestamptz, 1, 'wed5 before'),
    ('wed5', '2027-09-01T02:00:00Z'::timestamptz, 3, 'wed5 future'),
    ('wed5', '2026-09-02T13:59:00Z'::timestamptz, 1, 'wed5 Wed 23:59'),
    ('len0', '2026-11-30T02:00:00Z'::timestamptz, 1, 'len 0 -> 18'),
    ('len0', '2026-07-26T02:00:00Z'::timestamptz, 18, 'len 0 before'),
    ('len0', '2027-01-10T02:00:00Z'::timestamptz, 6, 'len 0 future'),
    ('neg3', '2026-11-30T02:00:00Z'::timestamptz, 1, 'len -3 -> 1'),
    ('neg3', '2025-05-05T02:00:00Z'::timestamptz, 1, 'len -3 before'),
    ('none', '2026-11-30T02:00:00Z'::timestamptz, null, 'no anchor'),
    ('none', '2026-07-27T02:00:00Z'::timestamptz, null, 'no anchor 2'),
    ('mon18', '2026-09-27T14:00:00Z'::timestamptz, 10, 'Mon 28 Sep AEST'),
    ('mon18', '2027-03-28T13:00:00Z'::timestamptz, 18, 'Mon 29 Mar AEDT'),
    ('mon18', '2026-07-27T13:59:00Z'::timestamptz, 1, 'Mon 23:59 anchor'),
    ('mon18', '2026-07-19T14:00:00Z'::timestamptz, 18, 'Mon before anchor 00:00'),
    ('mon18', '2026-01-01T00:00:00Z'::timestamptz, 7, 'UTC midnight NY 2026'),
    ('mon18', '2026-11-23T02:00:00Z'::timestamptz, 18, 'Mon 23 Nov wk 18')
      ) v(tag, ts, want, note)
  loop
    n := n + 1;
    if x.got is not distinct from x.want then npass := npass + 1;
    else nfail := nfail + 1;
      bad := bad || format(E'\n  FAIL  cycle week %s %s (%s): sql %s, js %s', x.tag, x.ts, x.note, coalesce(x.got::text, 'null'), coalesce(x.want::text, 'null'));
    end if;
  end loop;
  out := out || format(E'\n  %s  _cycle_week = JS cycleWeekForDate on %s of %s dates', case when bad = '' then 'pass' else 'FAIL' end, n - (length(bad) - length(replace(bad, E'\n', ''))), n) || bad;
  c := coalesce((public._cycle_week((ids ->> 'mon18')::uuid) is not distinct from public._cycle_week((ids ->> 'mon18')::uuid, (now() at time zone 'Australia/Sydney')::date)), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '_cycle_week default date = the Sydney date';

  -- ---------------------------------------------------------------- fixtures for C-E
  execute $f181$CREATE FUNCTION pg_temp.tv181(p_screen uuid, p_today date, p_now time without time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c          public.competitions;
  v_unit     uuid;
  v_unit_nm  text;
  v_phase    text;
  v_from     date;
  v_to       date;
  v_places   integer := 0;
  v_week     jsonb;
  v_all      jsonb;     -- this unit's ranked rows, hidden members removed (sid internal)
  v_battle   jsonb;
  v_boards   jsonb := '{}'::jsonb;
  v_chase    jsonb := '{}'::jsonb;
  v_rules    jsonb;
  v_feed     jsonb;
  v_feed7    integer := 0;
  v_feed7a   integer := 0;     -- 157: adult items only
  v_feed7k   integer := 0;     -- 160: kids items only
  v_show_bat boolean := false; -- 157: tv_screens.show_battle
  v_cands    jsonb;            -- 157: today's classes (the next class bar's rows)
  v_focus    text;             -- 157: 'kids' / 'adult' / null (everything)
  v_bat_a    boolean;
  v_bat_k    boolean;
  v_cupc     public.competitions;   -- 161: the event that just ended here
  v_cup      jsonb;                 -- 161: its block (provisional / published)
  v_cupscr   text[] := '{}';        -- 161: its screens for this focus
  v_cupw     numeric[] := '{}';
  v_nr       integer;               -- 161: how many race screens lead the playlist
  v_nowm     numeric;          -- 158: now, minutes since midnight
  v_run      jsonb;            -- 158: classes running now
  v_wt       time;             -- 158: the window classes' start (latest start in the window)
  v_win      jsonb;            -- 158: window classes, held ones removed
  v_upnext   jsonb := '[]'::jsonb;  -- 158: one block per audience of the window classes
  v_g        record;
  v_blk      jsonb;
  v_psql     text;             -- 158: who is on a class's list, and their status
  v_state    text;             -- 158: next_class.state
  v_nc       jsonb;            -- 158: the class next_class describes
  v_ncid     uuid;
  v_nct      time;
  v_gi       jsonb;
  v_last     jsonb;
  v_next     jsonb;
  v_play     jsonb := '[]'::jsonb;
  v_list     jsonb;
  v_el       jsonb;
  v_a        jsonb;
  v_b        jsonb;
  v_gap      numeric;
  v_p        integer;
  v_aud      text;
  v_pf       date;
  v_pt       date;
  v_mc       uuid;              -- 174: the unit's Monthly race
  v_mpub     date;              -- 174: the Sydney day its last month was published
  v_exc      jsonb;
  v_arr      jsonb := '[]'::jsonb;  -- 164: who has arrived for the window classes
  v_cls      record;
  v_going    jsonb;
  v_screens  text[] := '{}';
  v_weights  numeric[] := '{}';
  v_sum      numeric;
  v_secs     integer[];
  v_left     integer;
  i          integer;
begin
  select s.unit_id, u.name::text, coalesce(s.show_battle, false) into v_unit, v_unit_nm, v_show_bat
    from public.tv_screens s join public.units u on u.id = s.unit_id
   where s.id = p_screen;
  if v_unit is null then
    return null;
  end if;

  -- The board in force (competition_for_date's choice; drafts never).
  select x.* into c
    from public.competitions x
   where x.status = 'active' and x.kind = 'event'
     and p_today between x.starts_on and x.ends_on                  -- 161: the event drives the board only while it runs
     and exists (select 1 from public.competition_divisions d where d.competition_id = x.id and d.unit_id = v_unit)
   order by x.starts_on desc, x.created_at desc
   limit 1;
  if c.id is null then
    select x.* into c
      from public.competitions x
     where x.status = 'active' and x.kind = 'monthly'
     order by x.created_at desc
     limit 1;
  end if;
  if c.id is null then
    return jsonb_build_object('generated_at', now(), 'today', p_today,
      'unit', jsonb_build_object('name', v_unit_nm), 'theme', null, 'competition', null,
      'playlist', '[]'::jsonb);
  end if;

  if c.kind = 'event' then
    v_from   := c.starts_on;
    v_to     := c.ends_on;
    v_phase  := 'live';                                              -- 161: no automatic final phase
    v_places := case when jsonb_typeof(c.prizes) = 'array' then jsonb_array_length(c.prizes) else 0 end;
  else
    v_from  := date_trunc('month', p_today)::date;
    v_to    := (date_trunc('month', p_today) + interval '1 month - 1 day')::date;
    v_phase := 'live';
  end if;

  -- Points in the last 7 days (the tale of the tape), same engine.
  select coalesce(jsonb_object_agg(w.student_id::text, w.points), '{}'::jsonb) into v_week
    from public._competition_scores(c.id, greatest(v_from, p_today - 6), least(v_to, p_today)) w
   where w.unit_id = v_unit and w.points > 0;

  -- One scoring run: this unit's rows. 159: the battle of both units comes from
  -- the one source, public._competition_battle (158's formula, same p_today).
  with r as materialized (
    select * from public._competition_ranked(c.id, v_from, v_to)
  )
  select
    -- 166: a hidden member keeps their spot as "Anonymous" (no id, name, photo or
    -- belt; 'anonymous' true); the feed, Up next and arrivals still never show them
    (select coalesce(jsonb_agg(jsonb_build_object(
              'sid', case when r.leaderboard_hidden is true then null else r.student_id end,
              'audience', r.audience, 'minor', r.minor, 'rank', r.rank, 'prize_rank', r.prize_rank,
              'name', case when r.leaderboard_hidden is true then 'Anonymous' else r.display_name end,
              'photo_path', case when r.minor or r.leaderboard_hidden is true then null else nullif(r.photo_url, '') end,
              'belt', case when r.leaderboard_hidden is true then null else r.belt end,
              'degree', case when r.leaderboard_hidden is true then 0 else coalesce(r.degree, 0) end,
              'points', r.points, 'classes', r.classes_count,
              'gi', r.gi_points, 'nogi', r.nogi_points,
              'week', coalesce((v_week ->> r.student_id::text)::numeric, 0),
              'staff', r.prize_eligible is false) || case when r.leaderboard_hidden is true then jsonb_build_object('anonymous', true) else '{}'::jsonb end
            order by r.audience, r.rank, case when r.leaderboard_hidden is true then 'Anonymous' else r.display_name end), '[]'::jsonb)
       from r
      where r.unit_id = v_unit),                                                -- 166: hidden rows kept, as Anonymous
    (select jsonb_build_object(
              'adult', coalesce(jsonb_agg(b.o order by b.nm) filter (where b.audience = 'adult'), '[]'::jsonb),
              'kids',  coalesce(jsonb_agg(b.o order by b.nm) filter (where b.audience = 'kids'),  '[]'::jsonb))
       from (select x.audience, x.unit_name as nm,                                         -- 159
                    jsonb_build_object('unit', x.unit_name, 'here', x.unit_id = v_unit,
                      'active', x.active_students,
                      'classes', x.total_classes,
                      'avg', case when x.active_students = 0 then 0::numeric else round(x.avg_classes, 2) end,
                      'points', x.points,
                      'base', x.base,
                      'per_member', x.per_member) as o
               from public._competition_battle(c.id, v_from, v_to, p_today) x
              where x.unit_name is not null) b)
    into v_all, v_battle;

  -- Boards (top 10 with points) and the chase, per audience.
  foreach v_aud in array array['adult', 'kids'] loop
    select coalesce(jsonb_agg(e order by (e ->> 'rank')::integer, e ->> 'name'), '[]'::jsonb) into v_list
      from jsonb_array_elements(v_all) e
     where e ->> 'audience' = v_aud and (e ->> 'points')::numeric > 0;
    v_boards := v_boards || jsonb_build_object(v_aud, jsonb_build_object(
      'count', jsonb_array_length(v_list),
      'rows', coalesce((select jsonb_agg(x - 'sid' order by n)
                          from jsonb_array_elements(v_list) with ordinality t(x, n) where n <= 10), '[]'::jsonb)));

    -- 175: the chase is between prize places only (staff have none). One list
    -- per audience, the one the event branch built: prize place, then name. A
    -- hidden member stays in it as Anonymous (hidden is not staff). v_list is
    -- not read after the board above, so it becomes that list.
    select coalesce(jsonb_agg(e order by (e ->> 'prize_rank')::integer, e ->> 'name'), '[]'::jsonb) into v_list
      from jsonb_array_elements(v_list) e where (e ->> 'staff')::boolean is false and e ->> 'prize_rank' is not null;
    v_el := null;
    if v_phase = 'live' and jsonb_array_length(v_list) >= 2 then
      v_a := v_list -> 0;
      v_b := v_list -> 1;
      v_gap := (v_a ->> 'points')::numeric - (v_b ->> 'points')::numeric;
      if v_gap <= greatest(3, (v_a ->> 'points')::numeric * 0.15) then
        -- place = the leader's prize place
        v_el := jsonb_build_object('kind', 'first', 'place', (v_a ->> 'prize_rank')::integer,
                  'a', v_a - 'sid', 'b', v_b - 'sid', 'gap', v_gap);
      else
        -- the fight for the last prize place; with no prizes (the monthly race),
        -- the fight for 3rd
        v_p := case when v_places > 0 then v_places else 3 end;
        v_a := v_list -> (v_p - 1);
        v_b := v_list -> v_p;
        if v_a is not null and v_b is not null then
          v_el := jsonb_build_object('kind', 'place', 'place', v_p, 'prize', v_places > 0,
                    'a', v_a - 'sid', 'b', v_b - 'sid',
                    'gap', (v_a ->> 'points')::numeric - (v_b ->> 'points')::numeric, 'lead_gap', v_gap);
        end if;
      end if;
    end if;
    v_chase := v_chase || jsonb_build_object(v_aud, v_el);
  end loop;

  -- How to score: the enabled rules that give points.
  select coalesce(jsonb_agg(jsonb_build_object('key', r.rule_key, 'label', k.label,
                    'description', k.description, 'points', r.points) order by k.sort, r.rule_key), '[]'::jsonb)
    into v_rules
    from public.competition_rules r
    join public.competition_rule_catalog k on k.key = r.rule_key
   where r.competition_id = c.id and r.enabled is true and r.points > 0;

  -- Latest points: awards that count and referral points, in the period up to
  -- today, for this unit's visible members (the scoring rules, not re-derived).
  with vis as (
    select (e ->> 'sid')::uuid as sid, e from jsonb_array_elements(v_all) e
  ),
  rl as (
    select r.rule_key, r.points, k.label, k.source
      from public.competition_rules r
      join public.competition_rule_catalog k on k.key = r.rule_key
     where r.competition_id = c.id and r.enabled is true and r.points > 0
  ),
  ev as (
    select w.student_id as sid, w.award_key as key, w.award_date as d, w.created_at as ts, rl.points, rl.label,
           w.class_id as cls, w.class_date as cd                                 -- 181
      from public.competition_awards w
      join rl on rl.rule_key = w.award_key and rl.source = 'award'
     where w.voided_at is null
       and w.award_date between v_from and least(v_to, p_today)
       and w.student_id in (select vis.sid from vis)
       and public._competition_award_counts(w.student_id, w.class_id, w.class_date)
    union all
    select tb.referred_by_student_id, x.key, x.d, x.ts, rl.points, rl.label, null::uuid, null::date
      from public.trial_bookings tb
     cross join lateral (values
       ('referral_trial',      public.trial_first_attended_on(tb.id), null::timestamptz),
       ('referral_conversion', (tb.converted_at at time zone 'Australia/Sydney')::date, tb.converted_at)
     ) as x(key, d, ts)
      join rl on rl.rule_key = x.key and rl.source = 'referral'
     where tb.referred_by_student_id in (select vis.sid from vis)
       and tb.converted_student_id is distinct from tb.referred_by_student_id
       and x.d between v_from and least(v_to, p_today)
  )
  select coalesce((select jsonb_agg(jsonb_build_object(
                     'name', v.e ->> 'name', 'audience', v.e ->> 'audience', 'minor', v.e -> 'minor', 'photo_path', v.e -> 'photo_path',
                     'belt', v.e -> 'belt', 'degree', v.e -> 'degree',                 -- 158
                     'key', z.key, 'label', z.label, 'points', z.points, 'date', z.d)
                     -- 181: a class challenge win names the challenge (177's text for the
                     -- class on that date) and the class's start; both null for a one-off
                     || case when z.key = 'class_challenge' then jsonb_build_object(
                          'challenge_text', (select f.text from public._class_challenge_for(z.cls, coalesce(z.cd, z.d)) f),
                          'class_time', (select to_char(k.time, 'HH24:MI') from public.classes k where k.id = z.cls))
                        else '{}'::jsonb end
                     order by z.d desc, z.ts desc nulls last, z.key)
                    from (select * from ev order by ev.d desc, ev.ts desc nulls last, ev.key limit 10) z
                    join vis v on v.sid = z.sid), '[]'::jsonb),
         (select count(*) from ev where ev.d >= p_today - 6)::integer,
         (select count(*) from ev join vis v on v.sid = ev.sid
           where ev.d >= p_today - 6 and v.e ->> 'audience' = 'adult')::integer,
         (select count(*) from ev join vis v on v.sid = ev.sid                        -- 160
           where ev.d >= p_today - 6 and v.e ->> 'audience' = 'kids')::integer
    into v_feed, v_feed7, v_feed7a, v_feed7k;

  -- Top in Gi and No-Gi (adults).
  select jsonb_build_object(
           'gi',   coalesce((select jsonb_agg(x - 'sid' order by n) from (
                      select e as x, row_number() over (order by (e ->> 'gi')::numeric desc, e ->> 'name') as n
                        from jsonb_array_elements(v_all) e
                       where e ->> 'audience' = 'adult' and (e ->> 'gi')::numeric > 0) q where n <= 3), '[]'::jsonb),
           'nogi', coalesce((select jsonb_agg(x - 'sid' order by n) from (
                      select e as x, row_number() over (order by (e ->> 'nogi')::numeric desc, e ->> 'name') as n
                        from jsonb_array_elements(v_all) e
                       where e ->> 'audience' = 'adult' and (e ->> 'nogi')::numeric > 0) q where n <= 3), '[]'::jsonb))
    into v_gi;
  if v_gi -> 'gi' = '[]'::jsonb and v_gi -> 'nogi' = '[]'::jsonb then
    v_gi := null;
  end if;

  -- 174: last month's places. Read from the frozen close (_month_title_rows) of
  -- the unit's Monthly race, whatever competition c is (an event such as the
  -- Christmas Cup included). Places 1-3 are prize_rank: staff are never placed
  -- and a tie shares its place (every tied row comes through). Shown from the
  -- Sydney day the month was published, for 7 days; before the close, nothing.
  -- 'rank' carries the place (the key tv.html reads); 'place' is the same value.
  v_pf := (date_trunc('month', p_today) - interval '1 month')::date;
  v_pt := (date_trunc('month', p_today) - interval '1 day')::date;
  select x.id into v_mc
    from public.competitions x
   where x.kind = 'monthly' and x.status = 'active'
     and exists (select 1 from public.competition_divisions d where d.competition_id = x.id and d.unit_id = v_unit)
   order by x.created_at desc
   limit 1;
  select (m.published_at at time zone 'Australia/Sydney')::date into v_mpub
    from public.competition_month_closes m
   where m.competition_id = v_mc and m.period_from = v_pf and m.period_to = v_pt;
  if v_mpub is not null and p_today between v_mpub and v_mpub + 6 then
    select case when count(*) = 0 then null else jsonb_build_object('month_start', v_pf,
             'adult', coalesce(jsonb_agg(q.o order by q.place, q.nm) filter (where q.audience = 'adult'), '[]'::jsonb),
             'kids',  coalesce(jsonb_agg(q.o order by q.place, q.nm) filter (where q.audience = 'kids'),  '[]'::jsonb)) end
      into v_last
      from (select t.audience, t.place, q0.nm,                                     -- 166: hidden = Anonymous
                   jsonb_build_object('rank', t.place, 'name', q0.nm, 'minor', t.minor,
                     'photo_path', case when t.minor or t.leaderboard_hidden then null else nullif(t.photo_url, '') end,
                     'belt', case when t.leaderboard_hidden then null else t.belt end,
                     'degree', case when t.leaderboard_hidden then 0 else coalesce(t.degree, 0) end, 'points', t.points,
                     'staff', false)                                               -- 174: staff are never placed
                   || case when t.leaderboard_hidden then jsonb_build_object('anonymous', true) else '{}'::jsonb end
                   || jsonb_build_object('place', t.place) as o
              from public._month_title_rows(v_mc, v_pf) t
             cross join lateral (select case when t.leaderboard_hidden then 'Anonymous' else t.display_name end as nm) q0
             where t.unit_id = v_unit) q;
  end if;

  -- The next class today at this unit (the one on now, until it ends) and who is
  -- going. uniform / level / class_exceptions live outside the repo's migrations:
  -- read defensively, and a failure here drops only next_class.
  begin
    v_cands := public._classes_on_day(v_unit, p_today);                         -- 164: one source
    -- 158: the class window. running: start <= now < start + duration.
    -- window: start - 30 min <= now < start + 15 min; the latest start wins (every
    -- class with that start). A window class is held while a DIFFERENT running
    -- class has the other audience (Kids vs Adults; All conflicts with nobody).
    v_nowm := extract(epoch from p_now) / 60;
    select coalesce(jsonb_agg(x order by (x ->> 't')::time desc, x ->> 'aud'), '[]'::jsonb) into v_run
      from jsonb_array_elements(v_cands) x
     where extract(epoch from (x ->> 't')::time) / 60 <= v_nowm
       and extract(epoch from (x ->> 't')::time) / 60 + (x ->> 'dur')::integer > v_nowm;
    select max((x ->> 't')::time) into v_wt                                    -- 164: one source
      from jsonb_array_elements(public._classes_in_window(v_unit, p_today, p_now)) x;
    select coalesce(jsonb_agg(w order by case lower(w ->> 'aud') when 'adults' then 1 when 'kids' then 2 else 3 end,
                                          w ->> 'class_id'), '[]'::jsonb) into v_win
      from jsonb_array_elements(v_cands) w
     where (w ->> 't')::time = v_wt
       and not exists (select 1 from jsonb_array_elements(v_run) r
                        where (r ->> 't')::time <> v_wt
                          and lower(r ->> 'aud') in ('kids', 'adults') and lower(w ->> 'aud') in ('kids', 'adults')
                          and lower(r ->> 'aud') <> lower(w ->> 'aud'));
    -- 158: focus. The running class's audience wins until it ends (Kids -> kids,
    -- Adults -> adult, All or more than one -> everything); else the window
    -- classes'; else everything.
    select case when count(distinct lower(x ->> 'aud')) = 1 and min(lower(x ->> 'aud')) = 'kids'   then 'kids'
                when count(distinct lower(x ->> 'aud')) = 1 and min(lower(x ->> 'aud')) = 'adults' then 'adult' end
      into v_focus
      from jsonb_array_elements(case when jsonb_array_length(v_run) > 0 then v_run else v_win end) x;

    -- 158: who is on a class's list ($1 = its class rows), as the going list
    -- reads them, and their status: 'here' (present; or going and present today
    -- here in a class still running or ended at most 15 minutes before this one
    -- starts), else 'on_the_way'. Here first (latest arrival first), then by name;
    -- 60 at most. The counts are for the whole list.
    v_psql := $q$
      with cls as (
        select (x ->> 'class_id')::uuid as class_id, (x ->> 't')::time as t from jsonb_array_elements($1) x
      ), att as (
        select distinct on (a.student_id)
               a.student_id, a.status::text as status, a.attended_at, c.t as ct,
               a.arrived_at,                                                   -- 164
               public._tv_display_name(s.first_name::text, s.last_name::text, s.full_name::text,
                                       public._competition_minor(s.prog::text)) as name,
               public._competition_minor(s.prog::text) as minor,
               nullif(s.photo_url::text, '') as photo, s.belt::text as belt, coalesce(s.degree::integer, 0) as degree
          from public.attendance a
          join cls c on ((c.class_id is not null and a.class_id = c.class_id)
                         or (c.class_id is null and a.class_id is null and a.unit_id = $3
                             and left(a.class_time::text, 5) = to_char(c.t, 'HH24:MI')))
          join public.students s on s.id = a.student_id
         where a.class_date = $2 and a.status in ('going', 'present') and s.leaderboard_hidden is not true
         order by a.student_id, (a.status = 'present') desc, a.attended_at desc
      ), ppl as (
        select t.*,
               case when t.status = 'present' or t.arrived_at is not null then 'here'   -- 164: arrived
                    when exists (
                      select 1
                        from public.attendance a2
                        left join public.classes k2 on k2.id = a2.class_id
                       where a2.student_id = t.student_id and a2.class_date = $2 and a2.status = 'present'
                         and a2.unit_id = $3 and a2.class_time::text ~ '^\d{1,2}:\d{2}'
                         and left(a2.class_time::text, 5)::time < t.ct
                         and (extract(epoch from left(a2.class_time::text, 5)::time) / 60
                              + coalesce(k2.duration_minutes,
                                         (select (x ->> 'dur')::integer from jsonb_array_elements($5) x
                                           where x ->> 'class_id' is null
                                             and to_char((x ->> 't')::time, 'HH24:MI') = to_char(left(a2.class_time::text, 5)::time, 'HH24:MI')
                                           limit 1),
                                         60))
                             > least(extract(epoch from $4) / 60, extract(epoch from t.ct) / 60 - 15) - 0.0001
                    ) then 'here'
                    else 'on_the_way' end as st
          from att t
      )
      select jsonb_build_object(
        'here', (select count(*) from ppl where st = 'here'),
        'on_the_way', (select count(*) from ppl where st <> 'here'),
        'people', coalesce((select jsonb_agg(z.o order by z.n) from (
            select jsonb_build_object('name', p.name, 'minor', p.minor,
                     'photo_path', case when p.minor then null else p.photo end,
                     'belt', p.belt, 'degree', p.degree, 'status', p.st) as o,
                   row_number() over (order by (p.st = 'here') desc,
                                               case when p.st = 'here' then coalesce(p.arrived_at, p.attended_at) end desc nulls last,  -- 164
                                               p.name, p.student_id) as n
              from ppl p) z where z.n <= 60), '[]'::jsonb))
    $q$;

    -- 158: Up next, one block per audience of the (unheld) window classes
    for v_g in
      select lower(w ->> 'aud') as k, min(w ->> 'aud') as aud, jsonb_agg(w) as cls,
             string_agg(distinct public._tv_class_label(w ->> 'uni', w ->> 'lvl', w ->> 'typ'), ' + ') as label
        from jsonb_array_elements(v_win) w
       group by lower(w ->> 'aud')
       order by case lower(w ->> 'aud') when 'adults' then 1 when 'kids' then 2 else 3 end
    loop
      execute v_psql into v_blk using v_g.cls, p_today, v_unit, p_now, v_cands;
      v_upnext := v_upnext || jsonb_build_array(jsonb_build_object(
        'time', to_char(v_wt, 'HH24:MI'), 'label', v_g.label, 'audience', v_g.aud,
        'starts_at', to_char(v_wt, 'HH24:MI'),
        'here', v_blk -> 'here', 'on_the_way', v_blk -> 'on_the_way', 'people', v_blk -> 'people',
        -- 177: the class challenge set ahead ({text, points}), one source; null when none
        'challenge', (select jsonb_build_object('text', ch.text, 'points', ch.points)
                        from jsonb_array_elements(v_g.cls) cw
                       cross join lateral public._class_challenge_for((cw ->> 'class_id')::uuid, p_today) ch
                       where cw ->> 'class_id' is not null
                       order by cw ->> 'class_id' limit 1)));
    end loop;

    -- 164: arrivals for the classes in the window (the TV welcome), newest first;
    -- hidden members never appear; a row marked absent is not an arrival
    select coalesce(jsonb_agg(jsonb_build_object(
             'sid', s.id,
             'name', public._tv_display_name(s.first_name::text, s.last_name::text, s.full_name::text,
                                             public._competition_minor(s.prog::text)),
             'minor', public._competition_minor(s.prog::text),
             'photo_path', case when public._competition_minor(s.prog::text) then null else nullif(s.photo_url::text, '') end,
             'belt', s.belt::text, 'degree', coalesce(s.degree::integer, 0),
             'audience', w ->> 'aud', 'class_time', to_char((w ->> 't')::time, 'HH24:MI'),
             'arrived_at', a.arrived_at)
           order by a.arrived_at desc, s.id), '[]'::jsonb)
      into v_arr
      from jsonb_array_elements(public._classes_in_window(v_unit, p_today, p_now)) w
      join public.attendance a
        on a.class_date = p_today
       and ((w ->> 'class_id' is not null and a.class_id = (w ->> 'class_id')::uuid)
            or (w ->> 'class_id' is null and a.class_id is null and a.unit_id = v_unit
                and left(a.class_time::text, 5) = to_char((w ->> 't')::time, 'HH24:MI')))
      join public.students s on s.id = a.student_id
     where a.arrived_at is not null and a.status in ('going', 'present')
       and s.leaderboard_hidden is not true;

    -- 158: the class next_class describes, and its state: 'window' (a window
    -- class), 'on' (a class running, no window class), 'far' (the next class
    -- today, outside its window); none left today: next_class null.
    v_nc := null;
    if jsonb_array_length(v_win) > 0 then
      v_state := 'window'; v_nc := v_win -> 0;
    elsif jsonb_array_length(v_run) > 0 then
      v_state := 'on'; v_nc := v_run -> 0;
    else
      select x into v_nc from jsonb_array_elements(v_cands) x
       where extract(epoch from (x ->> 't')::time) / 60 > v_nowm
       order by (x ->> 't')::time, x ->> 'aud'
       limit 1;
      v_state := 'far';
    end if;
    if v_nc is not null then
      v_ncid := (v_nc ->> 'class_id')::uuid;
      v_nct := (v_nc ->> 't')::time;
      execute v_psql into v_blk using jsonb_build_array(v_nc), p_today, v_unit, p_now, v_cands;
      -- going (the pre-158 key, read by tv.html before 158): only inside the
      -- window or while the class is on, never plans made from home hours ahead
      v_going := '[]'::jsonb;
      if v_state <> 'far' then
        select coalesce(jsonb_agg(jsonb_build_object(
                 'name', public._tv_display_name(s.first_name::text, s.last_name::text, s.full_name::text,
                                                 public._competition_minor(s.prog::text)),
                 'kid', public._competition_minor(s.prog::text),      -- 156: minor (tv.html before 156 reads 'kid')
                 'minor', public._competition_minor(s.prog::text),
                 'photo_path', case when public._competition_minor(s.prog::text) then null
                                    else nullif(s.photo_url::text, '') end,
                 'belt', s.belt::text, 'degree', coalesce(s.degree::integer, 0),
                 'here', a.status = 'present')
               order by a.attended_at desc, s.id), '[]'::jsonb)
          into v_going
          from public.attendance a
          join public.students s on s.id = a.student_id
         where a.class_date = p_today
           and a.status in ('going', 'present')
           and s.leaderboard_hidden is not true
           and ((v_ncid is not null and a.class_id = v_ncid)
                or (v_ncid is null and a.class_id is null and a.unit_id = v_unit
                    and left(a.class_time::text, 5) = to_char(v_nct, 'HH24:MI')));
      end if;
      v_next := jsonb_build_object(
        'time', to_char(v_nct, 'HH24:MI'), 'duration', (v_nc ->> 'dur')::integer,
        'label', public._tv_class_label(v_nc ->> 'uni', v_nc ->> 'lvl', v_nc ->> 'typ'),
        'uniform', coalesce(v_nc ->> 'uni', case when v_nc ->> 'typ' in ('gi', 'alev', 'beg', 'adv', 'jun', 'mini') then 'Gi'
                                                 else 'No-Gi' end),
        'audience', v_nc ->> 'aud',
        'going', v_going,
        'state', v_state,                                                        -- 158
        'opens_at', to_char(v_nct - interval '30 minutes', 'HH24:MI'),           -- 158
        'here', v_blk -> 'here', 'on_the_way', v_blk -> 'on_the_way');           -- 158
    end if;
  exception when others then
    raise warning '155 tv next_class skipped: % (%)', sqlerrm, sqlstate;
    v_next := null;
    v_focus := null;
    v_upnext := '[]'::jsonb;                                                     -- 158
    v_arr := '[]'::jsonb;                                                        -- 164
  end;

  -- 161: the Cup that ended here: provisional until an owner publishes it, then
  -- its champions until results_until (default the last day of the month after
  -- ends_on) or until another event starts here. Kids and adults apart.
  select x.* into v_cupc
    from public.competitions x
   where x.kind = 'event' and x.status <> 'draft' and x.ends_on < p_today
     and exists (select 1 from public.competition_divisions d where d.competition_id = x.id and d.unit_id = v_unit)
     and (x.published_at is null
          or p_today <= coalesce(x.results_until, (date_trunc('month', x.ends_on) + interval '2 months' - interval '1 day')::date))
     and not exists (select 1 from public.competitions y
                      where y.kind = 'event' and y.status <> 'draft' and y.id <> x.id
                        and y.starts_on > x.ends_on and y.starts_on <= p_today
                        and exists (select 1 from public.competition_divisions d2 where d2.competition_id = y.id and d2.unit_id = v_unit))
   order by x.ends_on desc, x.created_at desc
   limit 1;
  if v_cupc.id is not null then
    if v_cupc.published_at is not null then
      select jsonb_build_object(
               'name', v_cupc.name, 'phase', 'published', 'ends_on', v_cupc.ends_on,
               'results_until', coalesce(v_cupc.results_until, (date_trunc('month', v_cupc.ends_on) + interval '2 months' - interval '1 day')::date),
               'adult', jsonb_build_object('numbers', coalesce((array_agg(q.nums) filter (where q.aud = 'adult'))[1], '{}'::jsonb),
                                           'champions', coalesce((array_agg(q.champs) filter (where q.aud = 'adult'))[1], '[]'::jsonb)),
               'kids',  jsonb_build_object('numbers', coalesce((array_agg(q.nums) filter (where q.aud = 'kids'))[1], '{}'::jsonb),
                                           'champions', coalesce((array_agg(q.champs) filter (where q.aud = 'kids'))[1], '[]'::jsonb)))
        into v_cup
        from (select cr.payload ->> 'audience' as aud,
                     jsonb_build_object('classes', coalesce(sum((cr.payload ->> 'classes_count')::integer), 0),
                                        'members', count(*) filter (where cr.points > 0),
                                        'points', coalesce(sum(cr.points), 0),
                                        -- 163: check ins are bonus points too (0 in a snapshot made before 163)
                                        'bonus', coalesce(sum((cr.payload ->> 'award_points')::numeric + (cr.payload ->> 'referral_points')::numeric
                                                              + coalesce((cr.payload ->> 'checkin_points')::numeric, 0)), 0)) as nums,
                     coalesce(jsonb_agg(jsonb_build_object(
                       'place', cr.prize_rank,
                       'anonymous', coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false),
                       'name', case when coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false) then 'Anonymous' else cr.payload ->> 'display_name' end,
                       'minor', coalesce((cr.payload ->> 'minor')::boolean, false),
                       'photo_path', case when coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false)
                                            or coalesce((cr.payload ->> 'minor')::boolean, false)
                                            or cr.payload ->> 'audience' = 'kids' then null
                                          else nullif(cr.payload ->> 'photo_url', '') end,
                       'belt', case when coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false) then null else cr.payload ->> 'belt' end,
                       'degree', case when coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false) then null else (cr.payload ->> 'degree')::integer end,
                       'points', cr.points)
                       order by cr.prize_rank, cr.rank, cr.payload ->> 'display_name')
                       filter (where cr.points > 0 and cr.prize_rank is not null and cr.prize_rank <= coalesce((cr.payload ->> 'places')::integer, 0)), '[]'::jsonb) as champs
                from public.competition_results cr
               where cr.competition_id = v_cupc.id and cr.period_from = v_cupc.starts_on and cr.period_to = v_cupc.ends_on
                 and (cr.payload ->> 'unit_id')::uuid = v_unit
               group by cr.payload ->> 'audience') q;
    else
      select jsonb_build_object(
               'name', v_cupc.name, 'phase', 'provisional', 'ends_on', v_cupc.ends_on, 'results_until', null,
               'adult', jsonb_build_object('numbers', coalesce((array_agg(q.nums) filter (where q.aud = 'adult'))[1], '{}'::jsonb), 'champions', '[]'::jsonb),
               'kids',  jsonb_build_object('numbers', coalesce((array_agg(q.nums) filter (where q.aud = 'kids'))[1], '{}'::jsonb), 'champions', '[]'::jsonb))
        into v_cup
        from (select s.audience as aud,
                     jsonb_build_object('classes', coalesce(sum(s.classes_count), 0),
                                        'members', count(*) filter (where s.points > 0),
                                        'points', coalesce(sum(s.points), 0),
                                        'bonus', coalesce(sum(s.award_points + s.referral_points + s.checkin_points), 0)) as nums   -- 163
                from public._competition_scores(v_cupc.id, v_cupc.starts_on, v_cupc.ends_on) s
               where s.unit_id = v_unit
               group by s.audience) q;
    end if;
    -- its screens, one audience each, following the focus
    foreach v_aud in array array['adult', 'kids'] loop
      continue when (v_focus = 'kids' and v_aud <> 'kids') or (v_focus = 'adult' and v_aud <> 'adult');
      continue when coalesce((v_cup -> v_aud -> 'numbers' ->> 'members')::integer, 0) = 0;
      if v_cup ->> 'phase' = 'published' and jsonb_array_length(v_cup -> v_aud -> 'champions') > 0 then
        v_cupscr := v_cupscr || ('cup_champions_' || v_aud)::text; v_cupw := v_cupw || 1.2;
      end if;
      v_cupscr := v_cupscr || ('cup_over_' || v_aud)::text; v_cupw := v_cupw || 1.2;
    end loop;
  end if;

  -- Playlist: 90 seconds, by importance. The races always; then last month's
  -- winners, the chases, how to score (live only), latest points (if any in the
  -- last 7 days), the battle (both units on the board, someone trained), gi /
  -- no-gi (if any).
  -- 157: a Kids class on now shows only the kids screens (race, chase, how to
  -- score, the kids battle); an Adults class only the adult screens (race,
  -- chase, how to score, adult latest points, the adult battle, gi / no-gi). The
  -- battle only on a screen with show_battle. The seconds always sum to 90.
  -- 158: the battle only when both units have a base (members to divide by)
  v_bat_a := v_show_bat and jsonb_array_length(coalesce(v_battle -> 'adult', '[]'::jsonb)) >= 2
             and not exists (select 1 from jsonb_array_elements(v_battle -> 'adult') x where coalesce((x ->> 'base')::integer, 0) <= 0);
  v_bat_k := v_show_bat and jsonb_array_length(coalesce(v_battle -> 'kids', '[]'::jsonb)) >= 2
             and not exists (select 1 from jsonb_array_elements(v_battle -> 'kids') x where coalesce((x ->> 'base')::integer, 0) <= 0);
  if v_focus = 'kids' then
    v_screens := array['race_kids'];
    v_weights := array[1.5];
    if v_chase -> 'kids' <> 'null'::jsonb then v_screens := v_screens || 'chase_kids'::text; v_weights := v_weights || 1.0; end if;
    if v_phase = 'live' and jsonb_array_length(v_rules) > 0 then v_screens := v_screens || 'rules'::text; v_weights := v_weights || 1.0; end if;
    if v_bat_k then v_screens := v_screens || 'battle_kids'::text; v_weights := v_weights || 1.0; end if;
  elsif v_focus = 'adult' then
    v_screens := array['race_adults'];
    v_weights := array[1.5];
    if v_chase -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'chase_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_phase = 'live' and jsonb_array_length(v_rules) > 0 then v_screens := v_screens || 'rules'::text; v_weights := v_weights || 1.0; end if;
    if v_feed7a > 0 then v_screens := v_screens || 'feed_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_bat_a then v_screens := v_screens || 'battle_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_gi is not null then v_screens := v_screens || 'gi_nogi'::text; v_weights := v_weights || 1.0; end if;
  else
    v_screens := array['race_adults', 'race_kids'];
    v_weights := array[1.5, 1.5];
    -- 160: one audience per screen (kids and adults never share one)
    if jsonb_array_length(coalesce(v_last -> 'adult', '[]'::jsonb)) > 0 then v_screens := v_screens || 'last_results_adult'::text; v_weights := v_weights || 1.2; end if;
    if jsonb_array_length(coalesce(v_last -> 'kids', '[]'::jsonb)) > 0 then v_screens := v_screens || 'last_results_kids'::text; v_weights := v_weights || 1.2; end if;
    if v_chase -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'chase_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_chase -> 'kids'  <> 'null'::jsonb then v_screens := v_screens || 'chase_kids'::text;   v_weights := v_weights || 1.0; end if;
    if v_phase = 'live' and jsonb_array_length(v_rules) > 0 then v_screens := v_screens || 'rules'::text; v_weights := v_weights || 1.0; end if;
    if v_feed7a > 0 then v_screens := v_screens || 'feed_adults'::text; v_weights := v_weights || 1.0; end if;      -- 160
    if v_feed7k > 0 then v_screens := v_screens || 'feed_kids'::text; v_weights := v_weights || 1.0; end if;        -- 160
    if v_bat_a then v_screens := v_screens || 'battle_adults'::text; v_weights := v_weights || 1.0; end if;         -- 160
    if v_bat_k then v_screens := v_screens || 'battle_kids'::text; v_weights := v_weights || 1.0; end if;           -- 160
    if v_gi is not null then v_screens := v_screens || 'gi_nogi'::text; v_weights := v_weights || 1.0; end if;
  end if;

  -- 161: the Cup's screens right after the races
  if array_length(v_cupscr, 1) > 0 then
    v_nr := (select count(*) from unnest(v_screens) x where x like 'race\_%');
    v_screens := v_screens[1:v_nr] || v_cupscr || v_screens[v_nr + 1:];
    v_weights := v_weights[1:v_nr] || v_cupw || v_weights[v_nr + 1:];
  end if;

  -- 158: Up next first, one screen per block (weight 1.2)
  if jsonb_array_length(v_upnext) > 0 then
    v_screens := array(select 'up_next_' || case lower(b ->> 'audience') when 'kids' then 'kids' when 'all' then 'all' else 'adult' end
                         from jsonb_array_elements(v_upnext) with ordinality u(b, o) order by o) || v_screens;
    v_weights := array(select 1.2::numeric from jsonb_array_elements(v_upnext)) || v_weights;
  end if;

  select sum(w) into v_sum from unnest(v_weights) w;
  v_secs := array(select floor(90 * w / v_sum)::integer from unnest(v_weights) w);
  v_left := 90 - (select sum(s) from unnest(v_secs) s);
  i := 1;
  while v_left > 0 loop
    v_secs[i] := v_secs[i] + 1;
    v_left := v_left - 1;
    i := i % array_length(v_secs, 1) + 1;
  end loop;
  select jsonb_agg(jsonb_build_object('screen', v_screens[n], 'seconds', v_secs[n]) order by n)
    into v_play from generate_subscripts(v_screens, 1) n;

  return jsonb_build_object(
    'generated_at', now(),
    'today', p_today,
    'unit', jsonb_build_object('name', v_unit_nm),
    'theme', nullif(c.theme ->> 'style', ''),
    'competition', jsonb_build_object('name', c.name, 'kind', c.kind, 'starts_on', c.starts_on,
                     'ends_on', c.ends_on, 'finale_on', c.finale_on, 'places', v_places,
                     'prizes', case when v_places > 0 then c.prizes else '[]'::jsonb end,
                     'phase', v_phase, 'period_from', v_from, 'period_to', v_to),
    'boards', v_boards,
    'chase', v_chase,
    'battle', v_battle,
    'rules', v_rules,
    'feed', v_feed,
    'gi_nogi', v_gi,
    'last_results', v_last,
    'next_class', v_next,
    'up_next', v_upnext,                                                         -- 158
    'cup', v_cup,                                                                -- 161
    'arrivals', v_arr,                                                           -- 164
    'playlist', v_play);
end;
$function$;$f181$;
  u := (ids ->> 'mon18')::uuid;
  insert into public.tv_screens (name, unit_id, token_hash, active, show_battle)
    values ('zz189 screen', u, encode(sha256(convert_to(gen_random_uuid()::text, 'UTF8')), 'hex'), true, false) returning id into scr;
  insert into public.programme_weeks (unit_id, week_index, week_start, theme, programs, stand_up, ground)
    values (u, 17, '2026-01-05', ' Leg locks ', '{}',
            '[{"t": "Sutemi-Waza (Sacrifice Throws)", "video": "https://example.invalid/v"}, "  ", "Plain text item", {"t": ""}]'::jsonb,
            '[{"t": "Straight ankle lock", "video": ""}, {"t": "Kneebar"}, {"t": "Heel hook"}, {"t": "Toe hold"}, {"t": "Calf slicer"}]'::jsonb)
    returning id into r1;
  -- members with points in the fixture unit's monthly-race divisions, so both chase screens exist
  select cm.id into mc from public.competitions cm where cm.status = 'active' and cm.kind = 'monthly' order by cm.created_at desc limit 1;
  insert into public.competition_divisions (competition_id, unit_id, audience, label, sort)
    values (mc, u, 'adult', 'zz189 Adults', 998), (mc, u, 'kids', 'zz189 Kids', 999);
  foreach aud in array array['adult', 'adult', 'kids', 'kids'] loop
    insert into public.students (full_name, first_name, last_name, prog, unit_id, active, standing, belt)
      values ('Zz189 ' || aud, 'Zz189', aud, aud, u, true, 'ok', 'white') returning id into sid;
    for i in 1..3 loop
      insert into public.attendance (student_id, unit_id, class_date, class_time, class_type, modality, status, class_value)
        values (sid, u, date '2026-11-02' + i, '18:00', 'gi', 'gi', 'present', 1);
    end loop;
  end loop;

  -- ---------------------------------------------------------------- C
  p := public._tv_payload(scr, d, t0);
  c := coalesce((p -> 'curriculum' -> 'adult' ->> 'theme' = 'Leg locks' and (p -> 'curriculum' -> 'adult' ->> 'week')::int = 17 and (p -> 'curriculum' -> 'adult' ->> 'of')::int = 18), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'week 17 of 18 found through a row with week_start set (theme trimmed): ' || coalesce((p -> 'curriculum' -> 'adult')::text, 'null');
  c := coalesce((p -> 'curriculum' -> 'adult' -> 'stand_up' = '["Sutemi-Waza (Sacrifice Throws)", "Plain text item"]'::jsonb and jsonb_array_length(p -> 'curriculum' -> 'adult' -> 'ground') = 5), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'items: {t, video} and text read, blanks dropped, order kept';
  c := coalesce((p -> 'curriculum' -> 'adult' ->> 'starts_on' = '2026-11-16' and p -> 'curriculum' -> 'adult' ->> 'ends_on' = '2026-11-22'), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'starts_on / ends_on = 2026-11-16 / 2026-11-22';
  c := coalesce((p -> 'curriculum' -> 'kids' = p -> 'curriculum' -> 'adult'), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'no tags -> both audiences';
  select k.conname into uq
    from pg_constraint k
   where k.conrelid = 'public.programme_weeks'::regclass and k.contype in ('u', 'p')
     and (select array_agg(a.attname::text order by a.attname) from pg_attribute a
           where a.attrelid = k.conrelid and a.attnum = any (k.conkey)) = array['unit_id', 'week_index']
   limit 1;
  if uq is not null then
    out := out || E'\n  skip  tie-break between two rows of one week: skipped: unique constraint present (' || uq || ')';
  else
  insert into public.programme_weeks (unit_id, week_index, week_start, theme, programs, stand_up, ground, created_at)
    values (u, 17, null, 'Newer null-start row', '{}', '[]', '["x"]', now()) returning id into r2;
  insert into public.programme_weeks (unit_id, week_index, week_start, theme, programs, stand_up, ground, created_at)
    values (u, 17, null, 'Older null-start row', '{}', '[]', '["x"]', now() - interval '1 day') returning id into r3;
  p := public._tv_payload(scr, d, t0);
  c := coalesce((p -> 'curriculum' -> 'adult' ->> 'theme' = 'Older null-start row'), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'tie-break: week_start nulls first, then the oldest created_at: ' || coalesce(p -> 'curriculum' -> 'adult' ->> 'theme', 'null');
  delete from public.programme_weeks where id in (r2, r3);
  end if;
  update public.programme_weeks set programs = '{Kids}' where id = r1;
  p := public._tv_payload(scr, d, t0);
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  c := coalesce(((p -> 'curriculum' -> 'adult' <> 'null'::jsonb) = false and (p -> 'curriculum' -> 'kids' <> 'null'::jsonb) = true and ('curriculum_week_adults' = any (scr_a)) = false and ('curriculum_week_kids' = any (scr_a)) = true), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'routing Kids -> kids only: ' || array_to_string(scr_a, ' ');
  update public.programme_weeks set programs = '{Advanced}' where id = r1;
  p := public._tv_payload(scr, d, t0);
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  c := coalesce(((p -> 'curriculum' -> 'adult' <> 'null'::jsonb) = true and (p -> 'curriculum' -> 'kids' <> 'null'::jsonb) = false and ('curriculum_week_adults' = any (scr_a)) = true and ('curriculum_week_kids' = any (scr_a)) = false), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'routing Advanced -> adults only: ' || array_to_string(scr_a, ' ');
  update public.programme_weeks set programs = '{Fundamentals}' where id = r1;
  p := public._tv_payload(scr, d, t0);
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  c := coalesce(((p -> 'curriculum' -> 'adult' <> 'null'::jsonb) = true and (p -> 'curriculum' -> 'kids' <> 'null'::jsonb) = false and ('curriculum_week_adults' = any (scr_a)) = true and ('curriculum_week_kids' = any (scr_a)) = false), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'routing Fundamentals -> adults only: ' || array_to_string(scr_a, ' ');
  update public.programme_weeks set programs = '{Mixed,Kids}' where id = r1;
  p := public._tv_payload(scr, d, t0);
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  c := coalesce(((p -> 'curriculum' -> 'adult' <> 'null'::jsonb) = true and (p -> 'curriculum' -> 'kids' <> 'null'::jsonb) = true and ('curriculum_week_adults' = any (scr_a)) = true and ('curriculum_week_kids' = any (scr_a)) = true), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'routing Mixed + Kids -> both: ' || array_to_string(scr_a, ' ');
  update public.programme_weeks set programs = '{Other}' where id = r1;
  p := public._tv_payload(scr, d, t0);
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  c := coalesce(((p -> 'curriculum' -> 'adult' <> 'null'::jsonb) = false and (p -> 'curriculum' -> 'kids' <> 'null'::jsonb) = false and ('curriculum_week_adults' = any (scr_a)) = false and ('curriculum_week_kids' = any (scr_a)) = false), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'routing an unknown tag only -> neither: ' || array_to_string(scr_a, ' ');
  update public.programme_weeks set programs = '{}' where id = r1;
  update public.programme_weeks set theme = '', stand_up = '[]', ground = '[{"t": "  "}]' where id = r1;
  p := public._tv_payload(scr, d, t0);
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  c := coalesce((p -> 'curriculum' = '{"adult": null, "kids": null}'::jsonb and not ('curriculum_week_adults' = any (scr_a)) and not ('curriculum_week_kids' = any (scr_a))), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'skip: no theme and no topics -> both null, no screens';
  update public.programme_weeks set theme = null, stand_up = '"oops"'::jsonb, ground = '["Only ground"]' where id = r1;
  p := public._tv_payload(scr, d, t0);
  c := coalesce((p -> 'curriculum' -> 'adult' -> 'theme' = 'null'::jsonb and p -> 'curriculum' -> 'adult' -> 'stand_up' = '[]'::jsonb and p -> 'curriculum' -> 'adult' -> 'ground' = '["Only ground"]'::jsonb), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'no theme but topics -> shown; a non-array stand_up reads as empty';
  update public.programme_weeks set theme = 'Leg locks', stand_up = '["Sumi gaeshi"]', ground = '["Straight ankle lock"]' where id = r1;
  p := public._tv_payload(scr, d + 7, t0);
  c := coalesce((p -> 'curriculum' = '{"adult": null, "kids": null}'::jsonb), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'skip: no row for week 18 -> both null';

  -- ---------------------------------------------------------------- D + E, no class running
  p := public._tv_payload(scr, d, t0);
  q := pg_temp.tv181(scr, d, t0);
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  scr_b := array(select e ->> 'screen' from jsonb_array_elements(q -> 'playlist') e);
  c := coalesce(('curriculum_week_adults' = any (scr_a) and 'curriculum_week_kids' = any (scr_a) and 'chase_adults' = any (scr_a) and 'chase_kids' = any (scr_a)), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'no class on: both chases and both curriculum screens: ' || array_to_string(scr_a, ' ');
  c := coalesce((array_position(scr_a, 'curriculum_week_adults') = array_position(scr_a, 'chase_adults') + 1
     and array_position(scr_a, 'curriculum_week_kids') = array_position(scr_a, 'chase_kids') + 1), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'placement: curriculum_week_adults right after chase_adults, curriculum_week_kids right after chase_kids';
  c := coalesce(((select sum((e ->> 'seconds')::int) from jsonb_array_elements(p -> 'playlist') e) = 90), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'seconds sum to 90';
  c := coalesce(((p - 'curriculum' - 'playlist') = (q - 'playlist')), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '181 vs 189, no class: every key but curriculum / playlist identical';
  c := coalesce((array(select sx from unnest(scr_a) sx where sx not like 'curriculum\_week\_%') = scr_b), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '181 vs 189, no class: same screens once curriculum removed: ' || array_to_string(scr_b, ' ');

  -- ---------------------------------------------------------------- D + E, kids class on
  insert into public.classes (unit_id, day_of_week, time, type, audience, active, duration_minutes)
    values (u, extract(dow from d)::smallint, '18:00', 'jun', 'Kids', true, 60) returning id into cl;
  p := public._tv_payload(scr, d, '18:10');
  q := pg_temp.tv181(scr, d, '18:10');
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  scr_b := array(select e ->> 'screen' from jsonb_array_elements(q -> 'playlist') e);
  c := coalesce(('curriculum_week_kids' = any (scr_a) and not ('curriculum_week_adults' = any (scr_a)) and array_position(scr_a, 'curriculum_week_kids') = array_position(scr_a, 'chase_kids') + 1), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'kids class on: only curriculum_week_kids, right after chase_kids: ' || array_to_string(scr_a, ' ');
  c := coalesce(((p - 'curriculum' - 'playlist') = (q - 'playlist') and array(select sx from unnest(scr_a) sx where sx not like 'curriculum\_week\_%') = scr_b), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '181 vs 189, kids class on: identical apart from curriculum';
  delete from public.classes where id = cl;

  -- ---------------------------------------------------------------- D + E, adults class on
  insert into public.classes (unit_id, day_of_week, time, type, audience, active, duration_minutes)
    values (u, extract(dow from d)::smallint, '18:00', 'gi', 'Adults', true, 60) returning id into cl;
  p := public._tv_payload(scr, d, '18:10');
  q := pg_temp.tv181(scr, d, '18:10');
  scr_a := array(select e ->> 'screen' from jsonb_array_elements(p -> 'playlist') e);
  scr_b := array(select e ->> 'screen' from jsonb_array_elements(q -> 'playlist') e);
  c := coalesce(('curriculum_week_adults' = any (scr_a) and not ('curriculum_week_kids' = any (scr_a)) and array_position(scr_a, 'curriculum_week_adults') = array_position(scr_a, 'chase_adults') + 1), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'adults class on: only curriculum_week_adults, right after chase_adults: ' || array_to_string(scr_a, ' ');
  c := coalesce(((p - 'curriculum' - 'playlist') = (q - 'playlist') and array(select sx from unnest(scr_a) sx where sx not like 'curriculum\_week\_%') = scr_b), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '181 vs 189, adults class on: identical apart from curriculum';
  delete from public.classes where id = cl;

  -- ---------------------------------------------------------------- no anchor: identical to 181
  update public.units set cycle_anchor_date = null where id = u;
  p := public._tv_payload(scr, d, t0);
  q := pg_temp.tv181(scr, d, t0);
  c := coalesce((p -> 'curriculum' = '{"adult": null, "kids": null}'::jsonb), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || 'skip: no anchor -> both null';
  c := coalesce(((p - 'curriculum') = q), false);
  if c then npass := npass + 1; else nfail := nfail + 1; end if;
  out := out || E'\n  ' || case when c then 'pass  ' else 'FAIL  ' end || '181 vs 189, no anchor: whole payload identical apart from curriculum (seconds too)';

  if nfail = 0 and npass > 0 then
    raise exception 'V189 PASS (% checks, rolled back):%', npass, out;
  else
    raise exception 'V189 FAIL (% pass, % fail, rolled back):%', npass, nfail, coalesce(nullif(out, ''), E'\n  (no checks ran)');
  end if;
end $v189$;
