-- 205_title_streak.sql
-- Title win streak: one source for "how many closed months in a row was this person 1st".
--   A. public._month_title_streak(competition, month, student) -> (streak, is_latest). New,
--      internal (same owner, SECURITY DEFINER, search_path and grants as _month_title_rows).
--   B. _month_title_rows, competition_month_titles, my_month_title_share: + streak integer,
--      is_latest boolean as their LAST two columns. A return type change needs DROP + CREATE:
--      bodies otherwise exactly the live text (174 / 182), grants re-applied from a snapshot.
--   C. _tv_payload: the live 199 text plus one 'streak' key on last month's rows (null for a
--      hidden member). Every other line unchanged.
-- Rules (decided): per competition + frozen unit + audience; a tie counts for everyone tied;
-- a month with no close or a division with no 1st is skipped (c_skip_empty in A); someone
-- else's 1st, a move to another unit or audience, or another competition starts again at 1.
-- No table, no RLS, no data change. One transaction: a preflight md5 of every function it
-- replaces (stops on anything unexpected), a postflight of owner, grants, SECURITY,
-- search_path, volatility, result columns and md5 of every function it touches.
-- Re-runnable: the preflight also accepts the 205 bodies.
-- Rollback: 205_title_streak_rollback.sql. Verify: 205_title_streak_verify.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight: the bodies this file was written against (174 / 182 / 199), or 205's
-- ---------------------------------------------------------------------------
do $$
declare r record; v_md5 text;
begin
  for r in select * from (values
             ('public._month_title_rows(uuid, date)', array['2511915ec6c92775b9519d24983da07e', 'b71adfac7a726801207d3d66591bb82e']),
             ('public.competition_month_titles()', array['9ae8a742af9d8c7b6fd212b212845bc9', 'da5d465423f36b4cc783f00ec8ce25b2']),
             ('public.my_month_title_share(uuid, date)', array['40280eabf6b2aace241309b3e130e8ce', '47f40e42e3dff60c48eee21404ce6d63']),
             ('public._tv_payload(uuid, date, time without time zone)', array['f4a69fba1572df9e378624d8d2fd6312', '6e37b2db957b4cfea54206107a8b6f2e'])) v(fn, ok) loop
    v_md5 := md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure(r.fn)), ''));
    if not (v_md5 = any (r.ok)) then
      raise exception '205 preflight: % body md5 is %, expected one of %; stop and compare', r.fn, v_md5, r.ok;
    end if;
  end loop;
end $$;

-- owner, grants and attributes of the four functions as they are now
create temp table acl205 on commit drop as
select v.fn, p.proowner, p.proacl, p.prosecdef, p.provolatile, p.proconfig
  from (values ('public._month_title_rows(uuid, date)'), ('public.competition_month_titles()'),
               ('public.my_month_title_share(uuid, date)'), ('public._tv_payload(uuid, date, time without time zone)')) v(fn)
  join pg_proc p on p.oid = to_regprocedure(v.fn);
do $$
begin
  if (select count(*) from acl205) <> 4 then raise exception '205 preflight: a function is missing'; end if;
end $$;

-- ---------------------------------------------------------------------------
-- A. _month_title_streak
-- ---------------------------------------------------------------------------
create or replace function public._month_title_streak(p_competition uuid, p_from date, p_student uuid)
returns table (
  streak    integer,
  is_latest boolean
)
language plpgsql
stable
security definer
set search_path = public
as $$
-- 205: the one source of a title run. streak = the closed months of this competition,
-- counted back from p_from, in which p_student was 1st (prize_rank 1, points > 0, the
-- rule of _month_title_rows; a tie counts for everyone tied) in the same division
-- (frozen unit + audience). Null when p_student was not 1st in p_from.
--   * an earlier close where someone else was 1st there ends the run;
--   * an earlier close where p_student is in another unit or audience (moved gym, a kid
--     now adult) ends the run;
--   * a month with no close is not in competition_month_closes, so it is skipped;
--   * a close where that division has no 1st: c_skip_empty (skip = the run goes on).
-- Another competition never counts (a new race starts again at 1).
-- is_latest: p_from is this competition's most recent close and the competition is
-- still active (an archived race closes no more months, so its last champion is not
-- the current one).
declare
  c_skip_empty constant boolean := true;   -- false: a month whose division has no 1st ends the run
  v_unit  uuid;
  v_aud   text;
  v_n     integer := 0;
  v_mine  boolean;
  v_other boolean;
  r       record;
begin
  is_latest := coalesce(p_from = (select max(m.period_from) from public.competition_month_closes m
                                    where m.competition_id = p_competition)
                        and exists (select 1 from public.competitions x
                                     where x.id = p_competition and x.status = 'active'), false);
  select (cr.payload ->> 'unit_id')::uuid, (cr.payload ->> 'audience')::text
    into v_unit, v_aud
    from public.competition_month_closes m
    join public.competition_results cr
      on cr.competition_id = m.competition_id and cr.period_from = m.period_from and cr.period_to = m.period_to
   where m.competition_id = p_competition and m.period_from = p_from
     and cr.student_id = p_student and cr.points > 0 and cr.prize_rank = 1;
  if not found then
    streak := null;
    return next;
    return;
  end if;
  for r in select m.period_from, m.period_to
             from public.competition_month_closes m
            where m.competition_id = p_competition and m.period_from <= p_from
            order by m.period_from desc loop
    select coalesce(bool_or(cr.student_id = p_student), false), coalesce(bool_or(cr.student_id <> p_student), false)
      into v_mine, v_other
      from public.competition_results cr
     where cr.competition_id = p_competition and cr.period_from = r.period_from and cr.period_to = r.period_to
       and cr.points > 0 and cr.prize_rank = 1
       and (cr.payload ->> 'unit_id')::uuid is not distinct from v_unit
       and (cr.payload ->> 'audience')::text is not distinct from v_aud;
    if v_mine then
      v_n := v_n + 1;
      continue;
    end if;
    exit when v_other;
    exit when exists (select 1 from public.competition_results cr
                       where cr.competition_id = p_competition and cr.period_from = r.period_from
                         and cr.period_to = r.period_to and cr.student_id = p_student
                         and ((cr.payload ->> 'unit_id')::uuid is distinct from v_unit
                              or (cr.payload ->> 'audience')::text is distinct from v_aud));
    exit when not c_skip_empty;
  end loop;
  streak := v_n;
  return next;
end;
$$;

-- ---------------------------------------------------------------------------
-- B. The three title functions, + streak, is_latest (DROP + CREATE: new result columns)
-- ---------------------------------------------------------------------------
-- No view or BEGIN ATOMIC body depends on them (callers are plpgsql / sql bodies, resolved
-- at call time: _month_champions, _tv_payload, competition_month_titles), so no CASCADE.
drop function public.competition_month_titles();
drop function public.my_month_title_share(uuid, date);
drop function public._month_title_rows(uuid, date);

-- Raw rows (no Anonymous, no visibility): internal. place = prize_rank.
create function public._month_title_rows(p_competition uuid, p_from date)
returns table (
  competition_id     uuid,
  period_from        date,
  period_to          date,
  published_at       timestamptz,
  division_id        uuid,
  division_label     text,
  unit_id            uuid,
  audience           text,
  place              integer,
  student_id         uuid,
  display_name       text,
  minor              boolean,
  photo_url          text,
  belt               text,
  degree             integer,
  points             numeric,
  leaderboard_hidden boolean,
  rank               integer,
  streak             integer,       -- 205
  is_latest          boolean        -- 205
)
language sql
stable
security definer
set search_path = public
as $function$
  -- 174: 172's _month_champions filters, both audiences
  -- 205: + streak, is_latest (_month_title_streak), the last two columns
  select m.competition_id, m.period_from, m.period_to, m.published_at,
         cr.division_id, (cr.payload ->> 'division_label')::text, (cr.payload ->> 'unit_id')::uuid,
         (cr.payload ->> 'audience')::text,
         cr.prize_rank,
         cr.student_id,
         (cr.payload ->> 'display_name')::text,
         coalesce((cr.payload ->> 'minor')::boolean, false),
         (cr.payload ->> 'photo_url')::text,
         (cr.payload ->> 'belt')::text,
         (cr.payload ->> 'degree')::integer,
         cr.points,
         coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false),
         cr.rank,
         k.streak,
         k.is_latest
    from public.competition_month_closes m
    join public.competition_results cr
      on cr.competition_id = m.competition_id and cr.period_from = m.period_from and cr.period_to = m.period_to
   cross join lateral public._month_title_streak(m.competition_id, m.period_from, cr.student_id) k
   where m.competition_id = p_competition and m.period_from = p_from
     and cr.points > 0
     and cr.prize_rank between 1 and 3
   order by 7, 8, 9, 18, 11
$function$;

create function public.competition_month_titles()
returns table (
  competition_id uuid,
  period_from    date,
  title_month    text,
  division_id    uuid,
  division_label text,
  unit_id        uuid,
  audience       text,
  place          integer,
  student_id     uuid,
  display_name   text,
  minor          boolean,
  belt           text,
  degree         integer,
  points         numeric,
  published_at   timestamptz,
  photo_url      text,
  streak         integer,           -- 205
  is_latest      boolean            -- 205
)
language plpgsql
stable
security definer
set search_path = public
as $function$
declare
  v_staff boolean := coalesce(public.is_staff(), false) or coalesce(public.is_admin(), false);
  v_mine  uuid[];   -- the caller's own students rows and their guardian kids (166)
begin
  if coalesce(public.current_status(), '') <> 'approved' then
    raise exception 'not allowed' using errcode = 'insufficient_privilege';
  end if;
  v_mine := array(select s.id from public.students s where s.user_id = auth.uid())
            || coalesce(public.guardian_student_ids(), array[]::uuid[]);
  return query
    select t.competition_id, t.period_from, to_char(t.period_from, 'FMMonth')::text,
           t.division_id, t.division_label, t.unit_id, t.audience, t.place,
           t.student_id, t.display_name, t.minor, t.belt, t.degree, t.points, t.published_at,
           (case when t.minor then null else t.photo_url end)::text,                 -- never a minor's photo
           t.streak, t.is_latest                                                      -- 205
      from public.competition_month_closes m
      join public.competitions x on x.id = m.competition_id and x.kind = 'monthly' and x.status <> 'draft'
     cross join lateral public._month_title_rows(m.competition_id, m.period_from) t
     where (t.leaderboard_hidden is not true or v_staff or t.student_id = any (v_mine))   -- hidden: omitted, not Anonymous
       and public._competition_division_visible(t.audience, t.unit_id, v_staff, v_mine)  -- kids: 166's rule
     order by t.period_from desc, t.unit_id, t.audience, t.place, t.display_name;
end;
$function$;

create function public.my_month_title_share(p_competition uuid, p_month date)
returns table (
  competition_id uuid,
  period_from    date,
  title_month    text,
  place          integer,
  display_name   text,
  belt           text,
  degree         integer,
  photo_url      text,
  unit_id        uuid,
  unit_name      text,
  classes        integer,
  division_label text,
  streak         integer,           -- 205
  is_latest      boolean            -- 205
)
language sql
stable
security definer
set search_path = public
as $function$
  select m.competition_id, m.period_from, to_char(m.period_from, 'FMMonth')::text,
         cr.prize_rank,
         (cr.payload ->> 'display_name')::text,
         (cr.payload ->> 'belt')::text,
         (cr.payload ->> 'degree')::integer,
         (cr.payload ->> 'photo_url')::text,
         (cr.payload ->> 'unit_id')::uuid,
         u.name::text,
         (cr.payload ->> 'classes_count')::integer,
         (cr.payload ->> 'division_label')::text,
         k.streak,                                                                   -- 205
         k.is_latest
    from public.competition_month_closes m
    join public.competitions x on x.id = m.competition_id and x.kind = 'monthly' and x.status <> 'draft'
    join public.competition_results cr
      on cr.competition_id = m.competition_id and cr.period_from = m.period_from and cr.period_to = m.period_to
    join public.students s on s.id = cr.student_id and s.user_id = auth.uid()       -- the caller's own row only
    left join public.units u on u.id = (cr.payload ->> 'unit_id')::uuid
   cross join lateral public._month_title_streak(m.competition_id, m.period_from, cr.student_id) k   -- 205
   where m.competition_id = p_competition
     and m.period_from = date_trunc('month', p_month)::date
     and coalesce(public.current_status(), '') = 'approved'
     and cr.points > 0
     and cr.prize_rank between 1 and 3
     and coalesce((cr.payload ->> 'prize_eligible')::boolean, true)
     and cr.payload ->> 'audience' = 'adult'
     and not coalesce((cr.payload ->> 'minor')::boolean, false)                     -- never a kid / minor
   order by cr.prize_rank, u.name;
$function$;

-- ---------------------------------------------------------------------------
-- C. _tv_payload: 199's live text + 'streak' on last month's rows
-- ---------------------------------------------------------------------------
create or replace function public._tv_payload(p_screen uuid, p_today date, p_now time without time zone)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $function$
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
  v_chal     jsonb;                 -- 199: the Challenge Day block (null = none)
  v_chs      text[];                -- 199: its screens for this playlist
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
    -- 199: no board, but a Challenge Day for this unit: its screens alone
    v_chal := public._tv_challenge(v_unit, p_today);
    if v_chal is not null then
      v_chs := array(select x from jsonb_array_elements_text(v_chal -> 'screens') with ordinality t(x, o) order by o);
      select jsonb_agg(jsonb_build_object('screen', v_chs[n],
               'seconds', 90 / array_length(v_chs, 1) + case when n <= 90 % array_length(v_chs, 1) then 1 else 0 end) order by n)
        into v_play from generate_subscripts(v_chs, 1) n;
      return jsonb_build_object('generated_at', now(), 'today', p_today,
        'unit', jsonb_build_object('name', v_unit_nm), 'theme', null, 'competition', null,
        'playlist', v_play, 'challenge', v_chal);
    end if;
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
  -- 205: 'streak' = the 1st place's title run (_month_title_streak); null for places
  -- 2-3 and always null for a hidden (Anonymous) member.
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
                   || jsonb_build_object('place', t.place,
                        'streak', case when t.leaderboard_hidden then null else t.streak end) as o   -- 205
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

  -- 199: Challenge Day screens right after the races and the Cup (focus: kids -> the
  -- kids card only, adult -> everything but it). None: nothing changes.
  v_chal := public._tv_challenge(v_unit, p_today);
  if v_chal is not null then
    v_chs := array(select x from jsonb_array_elements_text(v_chal -> 'screens') with ordinality t(x, o)
                    where not ((coalesce(v_focus, '') = 'kids' and x not like '%\_kids') or (coalesce(v_focus, '') = 'adult' and x like '%\_kids'))
                    order by o);
    if coalesce(array_length(v_chs, 1), 0) > 0 then
      v_nr := (select count(*) from unnest(v_screens) x where x like 'race\_%' or x like 'cup\_%');
      v_screens := v_screens[1:v_nr] || v_chs || v_screens[v_nr + 1:];
      v_weights := v_weights[1:v_nr] || array(select 1.2::numeric from unnest(v_chs)) || v_weights[v_nr + 1:];
    else
      v_chal := null;
    end if;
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
    'playlist', v_play)
    || case when v_chal is null then '{}'::jsonb else jsonb_build_object('challenge', v_chal) end;   -- 199
end;
$function$;

-- ---------------------------------------------------------------------------
-- D. Privileges: exactly what each function had (snapshot above); the new
--    _month_title_streak gets _month_title_rows' owner and grants (internal).
-- ---------------------------------------------------------------------------
do $$
declare r record; g record; v_fn regprocedure;
begin
  for r in select a.fn, a.proowner, a.proacl from acl205 a where a.fn <> 'public._tv_payload(uuid, date, time without time zone)'
           union all
           select 'public._month_title_streak(uuid, date, uuid)', a.proowner, a.proacl from acl205 a where a.fn = 'public._month_title_rows(uuid, date)' loop
    v_fn := to_regprocedure(r.fn);
    execute format('alter function %s owner to %I', v_fn, (select rolname from pg_roles where oid = r.proowner));
    execute format('revoke all on function %s from public', v_fn);
    for g in select rolname from pg_roles where rolname in ('anon', 'authenticated', 'service_role') loop
      execute format('revoke all on function %s from %I', v_fn, g.rolname);
    end loop;
    for g in select e.grantee, e.privilege_type, e.is_grantable
               from aclexplode(coalesce(r.proacl, acldefault('f', r.proowner))) e
              where e.grantee <> r.proowner loop
      execute format('grant %s on function %s to %s%s', g.privilege_type, v_fn,
                     case when g.grantee = 0 then 'public' else quote_ident((select rolname from pg_roles where oid = g.grantee)) end,
                     case when g.is_grantable then ' with grant option' else '' end);
    end loop;
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- E. Postflight
-- ---------------------------------------------------------------------------
do $$
declare r record; p record; v_md5 text; v_cols text;
begin
  for r in select a.*, a.fn as want_fn from acl205 a
           union all
           select 'public._month_title_streak(uuid, date, uuid)', a.proowner, a.proacl, a.prosecdef, 's'::"char", a.proconfig, 'public._month_title_streak(uuid, date, uuid)'
             from acl205 a where a.fn = 'public._month_title_rows(uuid, date)' loop
    select * into p from pg_proc where oid = to_regprocedure(r.fn);
    if p.oid is null then raise exception '205 postflight: % missing', r.fn; end if;
    if p.proowner <> r.proowner then raise exception '205 postflight: owner of % changed', r.fn; end if;
    if p.prosecdef is distinct from r.prosecdef or not p.prosecdef then raise exception '205 postflight: SECURITY of % changed', r.fn; end if;
    if p.proconfig is distinct from r.proconfig then raise exception '205 postflight: search_path of % changed (%)', r.fn, p.proconfig; end if;
    if p.provolatile is distinct from r.provolatile then raise exception '205 postflight: volatility of % changed', r.fn; end if;
    if array(select (e.grantee, e.privilege_type, e.is_grantable)::text from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) e order by 1)
       is distinct from
       array(select (e.grantee, e.privilege_type, e.is_grantable)::text from aclexplode(coalesce(r.proacl, acldefault('f', r.proowner))) e order by 1) then
      raise exception '205 postflight: grants of % changed: % -> %', r.fn, r.proacl, p.proacl;
    end if;
  end loop;
  for r in select * from (values
             ('public._month_title_streak(uuid, date, uuid)', 'd6103e33bace274dd1236be76f1977ee'),
             ('public._month_title_rows(uuid, date)', 'b71adfac7a726801207d3d66591bb82e'),
             ('public.competition_month_titles()', 'da5d465423f36b4cc783f00ec8ce25b2'),
             ('public.my_month_title_share(uuid, date)', '47f40e42e3dff60c48eee21404ce6d63'),
             ('public._tv_payload(uuid, date, time without time zone)', '6e37b2db957b4cfea54206107a8b6f2e')) v(fn, md5) loop
    v_md5 := md5((select prosrc from pg_proc where oid = to_regprocedure(r.fn)));
    if v_md5 <> r.md5 then raise exception '205 postflight: % md5 %', r.fn, v_md5; end if;
  end loop;
  -- the last two result columns of the three title functions
  for r in select unnest(array['public._month_title_rows(uuid, date)', 'public.competition_month_titles()', 'public.my_month_title_share(uuid, date)']) fn loop
    select string_agg(n || ' ' || format_type(t, null), ', ' order by o) into v_cols
      from (select n, t, o from pg_proc pp,
                   unnest(pp.proallargtypes, pp.proargnames, pp.proargmodes) with ordinality u(t, n, m, o)
             where pp.oid = to_regprocedure(r.fn) and u.m = 't'
             order by o desc limit 2) x;
    if v_cols <> 'streak integer, is_latest boolean' then
      raise exception '205 postflight: % ends with %', r.fn, v_cols;
    end if;
  end loop;
  raise notice '205 applied';
end $$;

commit;
