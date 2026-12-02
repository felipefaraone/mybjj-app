-- 199_challenge_results_verify.sql
--
-- Run AFTER 199 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/199_challenge_results_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints "PASS ..."
-- (NOTICE, and the rows listed at the end); the first failure stops with "FAIL ...".
-- People are real and picked by SELECT (a staff user, an approved adult member, a peer
-- (another approved non-staff user), a parent with a 'manage' guardianship of a kid). Events, entries, fights, member fights,
-- one TV per unit are made here and rolled back.
-- The TV checks compare every TV with the 189 payload: the exact 189 body is loaded
-- below as pg_temp.tv189 (md5 checked), so "unchanged" means byte-for-byte equal JSON.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v199 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v199 (line) values (p_line);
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
    perform pg_temp.v_reset();
    return 'ERR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
create function pg_temp.as_role(r text, q text) returns text language plpgsql as $f$
declare v text;
begin
  begin
    perform set_config('request.jwt.claims', json_build_object('role', r)::text, true);
    execute format('set local role %I', r);
    execute q into v;
    perform pg_temp.v_reset();
    return v;
  exception when others then
    perform pg_temp.v_reset();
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


-- The TV payload as it was before 199: the exact 189 body (md5 c4a6ad42f787b97edf6d34e5130f275a),
-- renamed into pg_temp, so each TV can be compared with the live one in this transaction.
create function pg_temp.tv189(p_screen uuid, p_today date, p_now time without time zone)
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
  v_curr     jsonb := jsonb_build_object('adult', null, 'kids', null);  -- 189: this week's curriculum per audience
  v_cw       integer;               -- 189: the unit's cycle week on p_today
  v_cwu      record;                -- 189: the unit's anchor and length
  v_cwr      record;                -- 189: the programme_weeks row
  v_cwb      jsonb;                 -- 189: the block both audiences may share
  v_cws      date;                  -- 189: first day of that cycle week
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

  -- 189: this week's curriculum. The unit's cycle week (_cycle_week, the app's
  -- cycleWeekForDate) -> its programme_weeks row by unit_id and week_index only
  -- (legacy rows with week_start set count too); ties: week_start nulls first,
  -- created_at, id. Topics are stand_up / ground items ({t, video} or plain
  -- text), blanks dropped. Audience from programs: Kids -> kids; Fundamentals,
  -- Mixed or Advanced -> adult; no tags -> both. Null for an audience when there
  -- is no anchor, no row, the week is not for it, or it has no theme and no topics.
  -- Never breaks the payload: on any error the block stays null.
  begin
    v_cw := public._cycle_week(v_unit, p_today);
    if v_cw is not null then
      select u.cycle_anchor_date as anchor, greatest(1, coalesce(nullif(u.cycle_length_weeks, 0), 18)) as len
        into v_cwu from public.units u where u.id = v_unit;
      select pw.theme, coalesce(pw.programs, '{}'::text[]) as programs,
             (select coalesce(jsonb_agg(q.t order by q.o), '[]'::jsonb)
                from (select btrim(coalesce(e.x ->> 't', e.x #>> '{}')) as t, e.o
                        from jsonb_array_elements(case when jsonb_typeof(pw.stand_up) = 'array' then pw.stand_up else '[]'::jsonb end)
                             with ordinality e(x, o)) q
               where coalesce(q.t, '') <> '') as stand_up,
             (select coalesce(jsonb_agg(q.t order by q.o), '[]'::jsonb)
                from (select btrim(coalesce(e.x ->> 't', e.x #>> '{}')) as t, e.o
                        from jsonb_array_elements(case when jsonb_typeof(pw.ground) = 'array' then pw.ground else '[]'::jsonb end)
                             with ordinality e(x, o)) q
               where coalesce(q.t, '') <> '') as ground
        into v_cwr
        from public.programme_weeks pw
       where pw.unit_id = v_unit and pw.week_index = v_cw
       order by pw.week_start nulls first, pw.created_at, pw.id
       limit 1;
      if found and (nullif(btrim(coalesce(v_cwr.theme, '')), '') is not null
                    or jsonb_array_length(v_cwr.stand_up) > 0 or jsonb_array_length(v_cwr.ground) > 0) then
        v_cws := v_cwu.anchor + 7 * floor((p_today - v_cwu.anchor) / 7.0)::integer;
        v_cwb := jsonb_build_object('week', v_cw, 'of', v_cwu.len,
                   'theme', nullif(btrim(coalesce(v_cwr.theme, '')), ''),
                   'stand_up', v_cwr.stand_up, 'ground', v_cwr.ground,
                   'starts_on', v_cws, 'ends_on', v_cws + 6);
        v_curr := jsonb_build_object(
          'adult', case when cardinality(v_cwr.programs) = 0
                          or v_cwr.programs && array['Fundamentals', 'Mixed', 'Advanced']::text[] then v_cwb end,
          'kids',  case when cardinality(v_cwr.programs) = 0 or 'Kids' = any (v_cwr.programs) then v_cwb end);
      end if;
    end if;
  exception when others then
    v_curr := jsonb_build_object('adult', null, 'kids', null);
    raise warning '189 tv curriculum skipped: % (%)', sqlerrm, sqlstate;
  end;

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
    if v_curr -> 'kids' <> 'null'::jsonb then v_screens := v_screens || 'curriculum_week_kids'::text; v_weights := v_weights || 1.0; end if;   -- 189
    if v_phase = 'live' and jsonb_array_length(v_rules) > 0 then v_screens := v_screens || 'rules'::text; v_weights := v_weights || 1.0; end if;
    if v_bat_k then v_screens := v_screens || 'battle_kids'::text; v_weights := v_weights || 1.0; end if;
  elsif v_focus = 'adult' then
    v_screens := array['race_adults'];
    v_weights := array[1.5];
    if v_chase -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'chase_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_curr -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'curriculum_week_adults'::text; v_weights := v_weights || 1.0; end if; -- 189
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
    if v_curr -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'curriculum_week_adults'::text; v_weights := v_weights || 1.0; end if; -- 189
    if v_chase -> 'kids'  <> 'null'::jsonb then v_screens := v_screens || 'chase_kids'::text;   v_weights := v_weights || 1.0; end if;
    if v_curr -> 'kids' <> 'null'::jsonb then v_screens := v_screens || 'curriculum_week_kids'::text; v_weights := v_weights || 1.0; end if;   -- 189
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
    'curriculum', v_curr,                                                        -- 189
    'playlist', v_play);
end;
$function$

;
do $$
begin
  if md5((select prosrc from pg_proc where proname = 'tv189' and pronamespace = pg_my_temp_schema()))
     <> 'c4a6ad42f787b97edf6d34e5130f275a' then
    raise exception 'FAIL setup: the pre-199 copy is not 189''s text';
  end if;
end $$;

-- the playlist's screen names, in order
create function pg_temp.scr(p jsonb) returns text language sql as $f$
  select coalesce(string_agg(x ->> 'screen', ',' order by o), '') from jsonb_array_elements(coalesce(p -> 'playlist', '[]'::jsonb)) with ordinality t(x, o)
$f$;
create function pg_temp.scr_wo_ch(p jsonb) returns text language sql as $f$
  select coalesce(string_agg(x ->> 'screen', ',' order by o), '') from jsonb_array_elements(coalesce(p -> 'playlist', '[]'::jsonb)) with ordinality t(x, o)
   where x ->> 'screen' not like 'challenge\_%'
$f$;
create function pg_temp.scr_ch(p jsonb) returns text language sql as $f$
  select coalesce(string_agg(x ->> 'screen', ',' order by o), '') from jsonb_array_elements(coalesce(p -> 'playlist', '[]'::jsonb)) with ordinality t(x, o)
   where x ->> 'screen' like 'challenge\_%'
$f$;
-- every TV (one per unit): the live payload equals the 189 one, except the playlist
-- (compared without the challenge screens) and the 'challenge' key; with p_mode 'same'
-- the whole payload must be identical. Returns the units that differ ('' = none).
create function pg_temp.tv_diff(p_today date, p_now time, p_mode text, p_units uuid[]) returns text language plpgsql as $f$
declare r record; a jsonb; b jsonb; v_bad text := '';
begin
  for r in select s.id, s.unit_id, u.name from public.tv_screens s join public.units u on u.id = s.unit_id
            where s.name like 'zz199 %' order by u.name loop
    a := public._tv_payload(r.id, p_today, p_now) - 'generated_at';
    b := pg_temp.tv189(r.id, p_today, p_now) - 'generated_at';
    -- a NULL in p_units can never put a TV in the event branch: membership defaults to false
    if p_mode = 'same' or not coalesce(r.unit_id = any(coalesce(p_units, '{}')), false) then
      if a is distinct from b then v_bad := v_bad || r.name || ' (changed) '; end if;
    else
      if (a - 'playlist' - 'challenge') is distinct from (b - 'playlist')
         or pg_temp.scr_wo_ch(a) <> pg_temp.scr(b)
         or (select sum((x ->> 'seconds')::int) from jsonb_array_elements(a -> 'playlist') x) <> 90
         or a -> 'challenge' is null then
        v_bad := v_bad || r.name || ' (in event: wrong) ';
      end if;
    end if;
  end loop;
  return v_bad;
end $f$;

do $$
declare
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  stf uuid; stf_email text;                       -- staff
  ad uuid; ad_email text; ad_sid uuid;            -- approved adult member with an account
  ad2 uuid; ad2_email text;                       -- another approved adult (a peer)
  pa uuid; pa_email text; kid uuid;               -- parent + their kid (active, 'manage')
  v_units uuid[];
  ev uuid; ev_up uuid; ev_far uuid;
  e_ad uuid; e_kid uuid; e_g1 uuid; e_g2 uuid; e_g3 uuid; e_g4 uuid;
  f_main uuid; f_ad2 uuid; f_kid uuid;
  v_got text; v_n int; v_exp int; v_j jsonb; v_post uuid; v_kidname text; v_mf uuid;
  t jsonb; i int; e1 uuid; e2 uuid; v_unit_out uuid; v_scr_nb text; v_tv_nb jsonb;
begin
  -- ---------------- people ----------------
  select u.id, u.email into stf, stf_email from public.users u
   where u.status = 'approved' and u.role in ('instructor','admin')
     and exists (select 1 from public.staff s where s.user_id = u.id and s.active is not false)
   order by u.created_at limit 1;
  select u.id, u.email, s.id into ad, ad_email, ad_sid from public.users u
    join public.students s on s.user_id = u.id and s.active is not false and s.prog = 'adult' and s.unit_id is not null
   where u.status = 'approved' and u.role = 'student'
   order by u.created_at limit 1;
  select u.id, u.email, g.student_id into pa, pa_email, kid from public.users u
    join public.guardianships g on g.guardian_user_id = u.id and g.status = 'active' and g.access = 'manage'
    join public.students s on s.id = g.student_id and s.prog = 'kids' and s.active is not false and s.unit_id is not null
   where u.status = 'approved'
     and not exists (select 1 from public.students me where me.user_id = u.id)
   order by u.created_at limit 1;
  -- a peer: any other approved non-staff user who is not the kid's guardian
  select u.id, u.email into ad2, ad2_email from public.users u
   where u.status = 'approved' and u.role in ('student','parent') and u.id <> ad
     and not exists (select 1 from public.staff st where st.user_id = u.id)
     and not exists (select 1 from public.guardianships g where g.guardian_user_id = u.id and g.student_id = kid and g.status = 'active')
   order by u.created_at limit 1;
  if stf is null or ad is null or pa is null or ad2 is null then
    raise exception 'FAIL setup: need staff (%), an approved adult and a peer (%, %), a parent with a kid (%)', stf, ad, ad2, pa;
  end if;
  select array_agg(distinct unit_id) into v_units from public.students where id in (ad_sid, kid);
  v_kidname := public._challenge_display_name(null);   -- warm-up (null-safe)
  perform pg_temp.ok('INFO staff ' || stf_email || ', adult ' || ad_email || ', peer ' || ad2_email
                     || ', parent ' || pa_email || ', gyms ' || array_length(v_units, 1));

  -- one TV per unit, made here
  insert into public.tv_screens (name, unit_id, token_hash, active)
  select 'zz199 ' || u.name, u.id, encode(sha256(convert_to('zz199-' || u.id::text, 'UTF8')), 'hex'), true from public.units u;

  -- T0. Before any Challenge Day: every TV is exactly the 189 payload (two times of day)
  perform pg_temp.expect('T0a no event: every TV identical to 189 (03:00)', pg_temp.tv_diff(v_today, '03:00', 'same', null), '');
  perform pg_temp.expect('T0b no event: every TV identical to 189 (18:30)', pg_temp.tv_diff(v_today, '18:30', 'same', null), '');

  -- ---------------- fixtures: yesterday's Challenge Day ----------------
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz199 Challenge Day', v_today - 1, 'challenge_day', v_units, v_today - 4, v_today - 2) returning id into ev;
  insert into public.challenge_entries (event_id, student_id, weight_kg, height_cm, created_via) values (ev, ad_sid, 80, 180, 'staff') returning id into e_ad;
  insert into public.challenge_entries (event_id, student_id, weight_kg, created_via) values (ev, kid, 30, 'staff') returning id into e_kid;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, weight_kg, height_cm, guest_age, created_via)
    values (ev, 'Zed Guest', 'Other Gym', 'blue', 'adult', 82, 178, 30, 'staff') returning id into e_g1;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, weight_kg, created_via)
    values (ev, 'Kid Guest', 'Other Gym', 'white', 'kids', 31, 'staff') returning id into e_g2;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev, 'Amy Guest', 'Other Gym', 'white', 'adult', 'staff') returning id into e_g3;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev, 'Bea Guest', 'Other Gym', 'white', 'adult', 'staff') returning id into e_g4;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, billing, bout_order, start_time)
    values (ev, e_ad, e_g1, 'sent', now(), 'confirmed', 'confirmed', 'main', 3, '12:20') returning id into f_main;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, bout_order, start_time)
    values (ev, e_g3, e_g4, 'sent', now(), 'confirmed', 'confirmed', 2, '10:30') returning id into f_ad2;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, bout_order, start_time)
    values (ev, e_kid, e_g2, 'sent', now(), 'confirmed', 'confirmed', 1, '10:00') returning id into f_kid;
  v_kidname := public._challenge_display_name(e_kid);

  -- ---------------- R. results: staff only ----------------
  v_got := pg_temp.as_val(ad, ad_email, format('select public.challenge_set_result(%L, %L, %L, null)::text', f_main, e_ad, 'submission'));
  perform pg_temp.expect_like('R1 a member cannot set a result', v_got, 'ERR 42501%Staff only%');
  v_got := pg_temp.as_val(pa, pa_email, format('select public.challenge_close_day(%L)::text', ev));
  perform pg_temp.expect_like('R2 a parent cannot close the day', v_got, 'ERR 42501%Staff only%');
  v_got := pg_temp.as_role('anon', format('select public.challenge_set_result(%L, %L, %L, null)::text', f_main, e_ad, 'submission'));
  perform pg_temp.expect_like('R3 anon cannot set a result', v_got, 'ERR 42501%permission denied%');
  v_got := pg_temp.as_val(ad, ad_email, format('select public.challenge_clear_result(%L)::text', f_main));
  perform pg_temp.expect_like('R4 a member cannot clear a result', v_got, 'ERR 42501%Staff only%');
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_set_result(%L, %L, %L, null)::text', f_main, e_g2, 'points'));
  perform pg_temp.expect_like('R5 the winner must be in the fight', v_got, 'ERR %Pick who won%');
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_set_result(%L, %L, %L, %L)::text', f_main, e_ad, 'submission', 'Rear naked choke'));
  perform pg_temp.expect_like('R6 staff set a win by submission', v_got, '%"method": "submission"%');
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_set_result(%L, %L, %L, %L)::text', f_ad2, e_g3, 'draw', '3 to 3'));
  perform pg_temp.expect('R7 a draw stores no winner and no detail',
    (select coalesce(result_winner_entry::text, 'null') || '/' || result_method || '/' || coalesce(result_detail, 'null') from public.challenge_fights where id = f_ad2), 'null/draw/null');

  -- C. close refuses while a result is missing
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_close_day(%L)::text', ev));
  perform pg_temp.expect_like('C1 close refused: a result is missing', v_got, 'ERR %1 fight still need%');
  perform pg_temp.expect('C2 refused close stamped nothing',
    (select coalesce(challenge_closed_at::text, 'open') from public.events where id = ev), 'open');

  -- results hidden from members until the day is closed; staff see them
  v_got := pg_temp.as_val(ad, ad_email, format('select jsonb_array_length(public.challenge_results(%L) -> ''fights'')::text', ev));
  perform pg_temp.expect('C3 a member sees no result before the close', v_got, '0');
  v_got := pg_temp.as_val(stf, stf_email, format('select jsonb_array_length(public.challenge_results(%L) -> ''fights'')::text', ev));
  perform pg_temp.expect('C4 staff see the results before the close', v_got, '2');
  v_got := pg_temp.as_val(ad, ad_email, format('select (public.fight_record(%L) ->> ''total'')', ad_sid));
  perform pg_temp.expect('C5 an open day does not count on the record', v_got, '0');

  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_set_result(%L, %L, %L, %L)::text', f_kid, e_g2, 'points', '6 to 2'));
  perform pg_temp.expect_like('C6 the kids fight gets its result', v_got, '%points%');

  -- expected notifications: every student fighter's recipients (191's route)
  select count(*) into v_exp from (select distinct s.sid, r.user_id from (values (ad_sid), (kid)) s(sid) cross join lateral public._competition_notify_recipients(s.sid) r) x;
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_close_day(%L)::text', ev));
  perform pg_temp.expect_like('C7 staff close the day', v_got, '%"already": false%');
  perform pg_temp.expect('C8 one challenge_result notification per recipient',
    (select count(*)::text from public.notifications where type = 'challenge_result' and metadata ->> 'event_id' = ev::text), v_exp::text);
  perform pg_temp.expect('C9 the parent is told the kid''s result',
    (select count(*)::text from public.notifications where type = 'challenge_result' and user_id = pa
        and related_entity_type = 'challenge_fight' and related_entity_id = f_kid and title like '%''s Challenge Day result' and body like 'Loss by points · 6 to 2 · vs Kid G.'), '1');
  perform pg_temp.expect('C10 one Wall item', (select count(*)::text from public.challenge_result_posts where event_id = ev), '1');
  select id into v_post from public.challenge_result_posts where event_id = ev;
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_close_day(%L)::text', ev));
  perform pg_temp.expect_like('C11 closing again is a no-op', v_got, '%"already": true%');
  perform pg_temp.expect('C12 still one Wall item and the same notifications',
    (select count(*) from public.challenge_result_posts where event_id = ev)::text || '/'
      || (select count(*) from public.notifications where type = 'challenge_result' and metadata ->> 'event_id' = ev::text)::text, '1/' || v_exp);

  -- W. the Wall: adults only
  v_got := pg_temp.as_val(ad, ad_email, format('select jsonb_array_length(fights)::text from public.challenge_results_feed() where id = %L', v_post));
  perform pg_temp.expect('W1 the Wall card holds the 2 adult fights', v_got, '2');
  v_got := pg_temp.as_val(ad, ad_email, format('select fights::text from public.challenge_results_feed() where id = %L', v_post));
  perform pg_temp.expect('W2 no kid on the Wall card (no kid name, entry or student)',
    (position(v_kidname in v_got) = 0 and position('Kid Guest' in v_got) = 0 and position(kid::text in v_got) = 0 and position(f_kid::text in v_got) = 0)::text, 'true');
  v_got := pg_temp.as_val(ad, ad_email, format('select (fights -> 0 ->> ''billing'') || ''/'' || (fights -> 0 ->> ''winner'') from public.challenge_results_feed() where id = %L', v_post));
  perform pg_temp.expect('W3 main event first, its winner side', v_got, 'main/a');
  v_got := pg_temp.as_val(ad, ad_email, format('select public.toggle_oss(''challenge_results'', %L)::text', v_post));
  perform pg_temp.expect_like('W4 a member gives Oss to the card', v_got, '%"reacted": true%');
  v_got := pg_temp.as_val(ad, ad_email, format('select count(*)::text from public.wall_reactions where target_type = ''challenge_results'' and target_id = %L', v_post));
  perform pg_temp.expect('W5 the member reads the Oss back', v_got, '1');
  v_got := pg_temp.as_val(ad, ad_email, format('select public.toggle_oss(''challenge_results'', %L)::text', gen_random_uuid()));
  perform pg_temp.expect_like('W6 an unknown card is not visible', v_got, 'ERR %target not visible%');
  v_got := pg_temp.as_val(ad, ad_email, format('select public.toggle_oss(''race_start'', %L)::text', gen_random_uuid()));
  perform pg_temp.expect_like('W7 the other Oss types still answer as before', v_got, 'ERR %target not visible%');
  v_got := pg_temp.as_val(ad, ad_email, 'select jsonb_array_length(public.challenge_results(''' || ev || ''') -> ''fights'')::text');
  perform pg_temp.expect('W8 a member sees the adult results once closed, not the kid''s', v_got, '2');
  v_got := pg_temp.as_val(pa, pa_email, 'select jsonb_array_length(public.challenge_results(''' || ev || ''') -> ''fights'')::text');
  perform pg_temp.expect('W9 the parent also sees their kid''s result', v_got, '3');
  v_got := pg_temp.as_val(stf, stf_email, 'select jsonb_array_length(public.challenge_results(''' || ev || ''') -> ''fights'')::text');
  perform pg_temp.expect('W10 staff see every result', v_got, '3');

  -- F. fight records
  v_got := pg_temp.as_val(ad, ad_email, format('select (public.fight_record(%L) ->> ''wins'') || ''/'' || jsonb_array_length(public.fight_record(%L) -> ''challenge'')', ad_sid, ad_sid));
  perform pg_temp.expect('F1 the closed day is on the record', v_got, '1/1');
  v_got := pg_temp.as_val(ad, ad_email, format('select public.member_fight_add(%L, %L, %L, %L, %L, %L)::text', ad_sid, v_today - 30, 'NSW State Open', 'Daniel Price', 'loss', 'points'));
  perform pg_temp.expect_like('F2 a member adds an outside fight', v_got, '________-%');
  v_got := pg_temp.as_val(ad, ad_email, format('select (public.fight_record(%L) ->> ''total'') || ''/'' || (public.fight_record(%L) ->> ''losses'') || ''/'' || jsonb_array_length(public.fight_record(%L) -> ''other'')', ad_sid, ad_sid, ad_sid));
  perform pg_temp.expect('F3 outside fights count in the totals, listed apart', v_got, '2/1/1');
  v_got := pg_temp.as_val(ad2, ad2_email, format('select (public.fight_record(%L) ->> ''total'') || ''/'' || (public.fight_record(%L) ->> ''can_edit'')', ad_sid, ad_sid));
  perform pg_temp.expect('F4 a peer sees an adult''s record, read only', v_got, '2/false');
  v_got := pg_temp.as_val(ad2, ad2_email, format('select coalesce(public.fight_record(%L)::text, ''null'')', kid));
  perform pg_temp.expect('F5 a peer does not see a kid''s record', v_got, 'null');
  v_got := pg_temp.as_val(pa, pa_email, format('select (public.fight_record(%L) ->> ''losses'') || ''/'' || (public.fight_record(%L) ->> ''can_edit'')', kid, kid));
  perform pg_temp.expect('F6 the guardian sees their kid''s record', v_got, '1/true');
  v_got := pg_temp.as_val(stf, stf_email, format('select (public.fight_record(%L) ->> ''total'')', kid));
  perform pg_temp.expect('F7 staff see a kid''s record', v_got, '1');
  v_got := pg_temp.as_role('anon', format('select public.fight_record(%L)::text', ad_sid));
  perform pg_temp.expect_like('F8 anon cannot read a record', v_got, 'ERR 42501%');
  v_got := pg_temp.as_val(ad, ad_email, format('select count(*)::text from public.member_fights'));
  perform pg_temp.expect_like('F9 member_fights is not readable directly', v_got, 'ERR 42501%');
  v_got := pg_temp.as_val(ad2, ad2_email, format('select public.member_fight_add(%L, %L, %L, null, %L, %L)::text', ad_sid, v_today, 'X Open', 'win', 'points'));
  perform pg_temp.expect_like('F10 a peer cannot add to someone else''s record', v_got, 'ERR 42501%');
  v_got := pg_temp.as_val(ad, ad_email, format('select public.member_fight_add(%L, %L, %L, null, %L, %L)::text', kid, v_today, 'X Open', 'win', 'points'));
  perform pg_temp.expect_like('F11 a non-guardian cannot add for a kid', v_got, 'ERR 42501%');
  v_got := pg_temp.as_val(pa, pa_email, format('select public.member_fight_add(%L, %L, %L, null, %L, %L)::text', kid, v_today - 3, 'Kids Open', 'win', 'submission'));
  perform pg_temp.expect_like('F12 the guardian adds a fight for the kid', v_got, '________-%');
  v_mf := v_got::uuid;
  v_got := pg_temp.as_val(ad2, ad2_email, format('select public.member_fight_remove(%L)::text', v_mf));
  perform pg_temp.expect_like('F13 a peer cannot remove it', v_got, 'ERR 42501%');
  v_got := pg_temp.as_val(pa, pa_email, format('select public.member_fight_remove(%L)::text', v_mf));
  perform pg_temp.expect('F14 the guardian removes it', v_got, 'true');

  -- K. a correction after the close: everything derived follows, no new notification
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_clear_result(%L)::text', f_main));
  perform pg_temp.expect_like('K1 a closed result cannot be cleared', v_got, 'ERR %change the result instead%');
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_set_result(%L, %L, %L, %L)::text', f_main, e_g1, 'decision', null));
  perform pg_temp.expect_like('K2 staff correct the main event', v_got, '%decision%');
  v_got := pg_temp.as_val(ad, ad_email, format('select (public.fight_record(%L) ->> ''wins'') || ''/'' || (public.fight_record(%L) ->> ''losses'')', ad_sid, ad_sid));
  perform pg_temp.expect('K3 the record follows the correction', v_got, '0/2');
  v_got := pg_temp.as_val(ad, ad_email, format('select fights -> 0 ->> ''winner'' from public.challenge_results_feed() where id = %L', v_post));
  perform pg_temp.expect('K4 the Wall card follows the correction', v_got, 'b');
  perform pg_temp.expect('K5 no new notification on a correction',
    (select count(*)::text from public.notifications where type = 'challenge_result' and metadata ->> 'event_id' = ev::text), v_exp::text);

  -- T. the TV
  -- results phase: units in the event show challenge_results, the rest are untouched
  perform pg_temp.expect('T1 after the day: only the event''s units change, the rest is 189''s payload',
    pg_temp.tv_diff(v_today, '03:00', 'ch', v_units), '');
  select s.id into e1 from public.tv_screens s where s.unit_id = v_units[1] and s.name like 'zz199 %';
  t := public._tv_payload(e1, v_today, '03:00');
  perform pg_temp.expect('T2 results phase screens', pg_temp.scr_ch(t), 'challenge_results');
  perform pg_temp.expect('T3 results: adults only, no kid',
    (t -> 'challenge' ->> 'phase') || '/' || jsonb_array_length(t -> 'challenge' -> 'results') || '/'
      || jsonb_array_length(t -> 'challenge' -> 'kids') || '/' || (position(v_kidname in (t -> 'challenge')::text) = 0)::text, 'results/2/0/true');
  t := public._tv_payload(e1, v_today + 6, '03:00');          -- the event was yesterday: day 7 after it
  perform pg_temp.expect('T4 results still 7 days after the day', pg_temp.scr_ch(t), 'challenge_results');
  perform pg_temp.expect('T5 gone on day 8: every TV is 189''s payload again', pg_temp.tv_diff(v_today + 7, '03:00', 'same', null), '');

  -- before the day: a confirmed card, a kids fight, and 15 regular adult fights (2 pages)
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz199 Next Challenge Day', v_today + 3, 'challenge_day', v_units, v_today + 1, v_today + 2) returning id into ev_up;
  insert into public.challenge_entries (event_id, student_id, weight_kg, height_cm, created_via) values (ev_up, ad_sid, 80, 180, 'staff') returning id into e_ad;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, weight_kg, height_cm, guest_age, created_via)
    values (ev_up, 'Zed Guest', 'Other Gym', 'blue', 'adult', 82, 178, 30, 'staff') returning id into e_g1;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, billing, start_time)
    values (ev_up, e_ad, e_g1, 'sent', now(), 'confirmed', 'confirmed', 'main', '12:20');
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev_up, kid, 'staff') returning id into e_kid;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev_up, 'Kid Guest', 'Other Gym', 'white', 'kids', 'staff') returning id into e_g2;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, start_time)
    values (ev_up, e_kid, e_g2, 'sent', now(), 'confirmed', 'confirmed', '10:00');
  for i in 1 .. 15 loop
    insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
      values (ev_up, 'A' || i, 'Gym A', 'white', 'adult', 'staff') returning id into e1;
    insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
      values (ev_up, 'B' || i, 'Gym B', 'white', 'adult', 'staff') returning id into e2;
    insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, bout_order)
      values (ev_up, e1, e2, 'sent', now(), 'confirmed', 'confirmed', i);
  end loop;
  -- a draft fight never shows
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev_up, 'Draft A', 'Gym A', 'white', 'adult', 'staff') returning id into e1;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev_up, 'Draft B', 'Gym B', 'white', 'adult', 'staff') returning id into e2;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state) values (ev_up, e1, e2, 'draft');

  perform pg_temp.expect('T6 before the day: only the event''s units change, the rest is 189''s payload',
    pg_temp.tv_diff(v_today, '03:00', 'ch', v_units), '');
  select s.id into e1 from public.tv_screens s where s.unit_id = v_units[1] and s.name like 'zz199 %';
  t := public._tv_payload(e1, v_today, '03:00');
  perform pg_temp.expect('T7 card screens, 14 a page', pg_temp.scr_ch(t),
    'challenge_main,challenge_card_adults,challenge_card_p2_adults,challenge_card_kids');
  perform pg_temp.expect('T8 counts: 15 regular adults (draft left out), 1 kids, total 17',
    jsonb_array_length(t -> 'challenge' -> 'adults') || '/' || jsonb_array_length(t -> 'challenge' -> 'kids') || '/' || (t -> 'challenge' ->> 'total'), '15/1/17');
  perform pg_temp.expect('T9 a kid on the TV: first name and initial, no photo, no record',
    (t -> 'challenge' -> 'kids' -> 0 -> 'a' ->> 'name') || '/' || coalesce(t -> 'challenge' -> 'kids' -> 0 -> 'a' ->> 'photo_path', 'nophoto')
      || '/' || coalesce(t -> 'challenge' -> 'kids' -> 0 -> 'a' ->> 'record', 'norecord') || '/' || (t -> 'challenge' -> 'kids' -> 0 -> 'a' ->> 'minor'),
    v_kidname || '/nophoto/norecord/true');
  perform pg_temp.expect('T10 main event tape: the guest''s age, height, weight; the member''s record',
    (t -> 'challenge' -> 'main' -> 'b' ->> 'age') || '/' || (t -> 'challenge' -> 'main' -> 'b' ->> 'height_cm') || '/' || (t -> 'challenge' -> 'main' -> 'b' ->> 'weight_kg')
      || '/' || coalesce(t -> 'challenge' -> 'main' -> 'a' -> 'record' ->> 'losses', 'none'), '30/178/82/2');
  -- a kids class running: only the kids card (focus); the playlist still sums 90
  -- the no-board branch: with no active competition, the challenge screens alone
  begin
    update public.competitions set status = 'draft' where status = 'active';
    v_tv_nb := public._tv_payload(e1, v_today, '03:00');
    v_scr_nb := pg_temp.tv_diff(v_today, '03:00', 'ch', v_units);
    raise exception using errcode = 'P0001', message = 'zz199 undo';
  exception when raise_exception then
    if sqlerrm <> 'zz199 undo' then raise; end if;
  end;
  perform pg_temp.expect('T11 no board: the challenge screens alone, 90 seconds',
    pg_temp.scr(v_tv_nb) || '/' || (select sum((x ->> 'seconds')::int) from jsonb_array_elements(v_tv_nb -> 'playlist') x),
    'challenge_main,challenge_card_adults,challenge_card_p2_adults,challenge_card_kids/90');
  perform pg_temp.expect('T12 no board: TVs outside the event identical to 189 (empty playlist)', v_scr_nb, '');

  -- an event for other units only: these units' TVs do not show it
  -- a unit made here (rolled back), with its own TV: production may have no third unit
  insert into public.units (name) values ('zz199 Other unit') returning id into v_unit_out;
  insert into public.tv_screens (name, unit_id, token_hash, active)
  values ('zz199 Other unit', v_unit_out, encode(sha256(convert_to('zz199-' || v_unit_out::text, 'UTF8')), 'hex'), true);
  update public.events set unit_ids = array[v_unit_out] where id in (ev_up, ev);
  perform pg_temp.expect('T13 moved to another unit: the first units are 189''s again',
    pg_temp.tv_diff(v_today, '03:00', 'ch', array[v_unit_out]), '');
  select s.id into e1 from public.tv_screens s where s.unit_id = v_unit_out and s.name like 'zz199 %';
  perform pg_temp.expect('T13b the other unit''s TV now shows the card',
    pg_temp.scr_ch(public._tv_payload(e1, v_today, '03:00')),
    'challenge_main,challenge_card_adults,challenge_card_p2_adults,challenge_card_kids');
  update public.events set unit_ids = v_units where id in (ev_up, ev);

  -- only TVs, members never: anon / authenticated cannot call the TV block
  v_got := pg_temp.as_val(ad, ad_email, format('select public._tv_challenge(%L, %L)::text', v_units[1], v_today));
  perform pg_temp.expect_like('T14 members cannot call _tv_challenge', v_got, 'ERR 42501%');
end $$;

select line as "199 verify" from v199 order by n;

rollback;
