-- 201_challenge_fight_week
-- Challenge Day "Fight week" nudge. In the week before a Challenge Day, at 09:00 Sydney,
-- everyone in a CONFIRMED fight is told once: the fighter, and the guardians of a kid.
--
--   A. challenge_entries.fight_week_notified_at (timestamptz, null): the once-only stamp.
--   B. notifications.type gains 'challenge_fight_week' (199's list + this one). Its
--      related entity is 191/197's 'event' (the tap opens the event card).
--   C. public.challenge_fight_week_notify(p_now timestamptz default now()) returns integer
--      (how many notifications were created). Called with no argument by the schedule;
--      p_now only lets the verify script pick the hour. SECURITY DEFINER, path pinned,
--      runnable by neither anon nor authenticated.
--        * 0 unless the Sydney hour at p_now is 9.
--        * Every entry with a student (guests are skipped), not withdrawn, not stamped,
--          in a sent fight whose status (191's challenge_fight_status) is 'confirmed', on
--          a challenge_day event not closed (199's challenge_closed_at) whose date minus
--          the Sydney date at p_now is 0 to 6.
--        * Each recipient of _competition_notify_recipients(student) gets
--          create_notification('challenge_fight_week', 'Fight week',
--            'You vs <opponent> · Sat 13 Dec · 11:20', 'event', <event id>, {event_id}).
--          A guardian reads the child's first name instead of 'You'. The opponent is
--          191's _challenge_display_name (a kid is "First L."). The time only when set.
--        * Then the entry is stamped. One failing recipient is a WARNING, as in
--          challenge_announce; the entry is still stamped (no retry storm).
--   D. pg_cron job 'challenge-fight-week', hourly at minute 5 (UTC; the hour test is in
--      Sydney time inside the function, as 172's monthly-close does). Unscheduled first
--      when it exists, so re-running this file is safe.
--
-- Additive, backward compatible: the app before this build ignores the new column and
-- type. One transaction. Re-runnable (the preflight accepts 199's or 201's type list).
-- Verify: 201_challenge_fight_week_verify.sql. Undo: 201_challenge_fight_week_rollback.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight
-- ---------------------------------------------------------------------------
do $$
declare v_vals text[]; v_199 text[]; v_201 text[];
begin
  if to_regnamespace('cron') is null or to_regprocedure('cron.schedule(text, text, text)') is null then
    raise exception '201 preflight: pg_cron is not installed (the scheduler of 172 and 176). Enable it first.';
  end if;
  if to_regclass('public.challenge_entries') is null
     or to_regprocedure('public.challenge_fight_status(public.challenge_fights)') is null
     or to_regprocedure('public._challenge_display_name(uuid)') is null
     or to_regprocedure('public._competition_notify_recipients(uuid)') is null
     or to_regprocedure('public.create_notification(uuid, text, text, text, text, uuid, jsonb, boolean)') is null then
    raise exception '201 preflight: 191 / 154 pieces missing';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'events' and column_name = 'challenge_closed_at') then
    raise exception '201 preflight: events.challenge_closed_at missing (apply 199 first)';
  end if;
  select array_agg(m[1] order by m[1]) into v_vals
    from regexp_matches((select pg_get_constraintdef(oid) from pg_constraint
                          where conname = 'notifications_type_check'
                            and conrelid = 'public.notifications'::regclass), '''([a-z_]+)''', 'g') m;
  v_199 := array['admin_message','challenge_fight_confirmed','challenge_looking_again','challenge_open',
                 'challenge_opponent_found','challenge_pull_out','challenge_result','competition_points',
                 'competition_result','feedback_received','guardian_request','photo_approved',
                 'photo_rejected','promotion'];
  select array_agg(x order by x) into v_201 from unnest(v_199 || array['challenge_fight_week']) x;
  if not (v_vals = v_199 or v_vals = v_201) then
    raise exception '201 preflight: notifications_type_check is not 199''s list: %', v_vals;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- A. The once-only stamp
-- ---------------------------------------------------------------------------
alter table public.challenge_entries add column if not exists fight_week_notified_at timestamptz;

-- ---------------------------------------------------------------------------
-- B. notifications: 199's values + challenge_fight_week
-- ---------------------------------------------------------------------------
alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type = any (array[
  'photo_approved','photo_rejected','feedback_received','promotion','admin_message',
  'guardian_request','competition_points','competition_result',
  'challenge_opponent_found','challenge_looking_again','challenge_fight_confirmed','challenge_pull_out',
  'challenge_open',
  'challenge_result',
  'challenge_fight_week'                                                  -- 201
]::text[]));

-- ---------------------------------------------------------------------------
-- C. challenge_fight_week_notify
-- ---------------------------------------------------------------------------
create or replace function public.challenge_fight_week_notify(p_now timestamptz default now())
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_local timestamp := p_now at time zone 'Australia/Sydney';
  v_today date      := (p_now at time zone 'Australia/Sydney')::date;
  v_count integer   := 0;
  v_first text;
  v_opp   text;
  v_tail  text;
  v_id    uuid;
  r       record;
  n       record;
begin
  if extract(hour from v_local) <> 9 then
    return 0;
  end if;

  for r in
    select e.id as entry_id, e.student_id, ev.id as event_id, ev."date" as ev_date, f.start_time,
           case when f.entry_a = e.id then f.entry_b else f.entry_a end as opp_entry
      from public.challenge_fights f
      join public.events ev on ev.id = f.event_id
      join public.challenge_entries e on e.id in (f.entry_a, f.entry_b)
     where f.state = 'sent'
       and public.challenge_fight_status(f) = 'confirmed'
       and ev.type = 'challenge_day'
       and ev.challenge_closed_at is null
       and ev."date" - v_today between 0 and 6
       and e.student_id is not null
       and e.withdrawn_at is null
       and e.fight_week_notified_at is null
     order by ev."date", e.id
  loop
    select coalesce(nullif(btrim(s.first_name),''), split_part(btrim(s.full_name),' ',1))
      into v_first from public.students s where s.id = r.student_id;
    v_opp  := coalesce(public._challenge_display_name(r.opp_entry), 'your opponent');
    v_tail := ' vs ' || v_opp || ' · ' || to_char(r.ev_date, 'Dy FMDD Mon')
           || coalesce(' · ' || to_char(r.start_time, 'HH24:MI'), '');

    for n in select * from public._competition_notify_recipients(r.student_id) loop
      begin
        v_id := public.create_notification(
          n.user_id, 'challenge_fight_week', 'Fight week',
          case when n.is_guardian then coalesce(v_first, 'Your child') else 'You' end || v_tail,
          'event', r.event_id,
          jsonb_build_object('event_id', r.event_id), false);
        if v_id is not null then v_count := v_count + 1; end if;
      exception when others then
        raise warning 'challenge fight week notify failed: %', sqlerrm;
      end;
    end loop;

    update public.challenge_entries set fight_week_notified_at = now() where id = r.entry_id;
  end loop;

  return v_count;
end $$;

revoke all on function public.challenge_fight_week_notify(timestamptz) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- D. The schedule: hourly at minute 5 (unschedule first: re-running is safe)
-- ---------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from cron.job where jobname = 'challenge-fight-week') then
    perform cron.unschedule('challenge-fight-week');
  end if;
end $$;
select cron.schedule('challenge-fight-week', '5 * * * *', 'select public.challenge_fight_week_notify()');

-- ---------------------------------------------------------------------------
-- Postflight
-- ---------------------------------------------------------------------------
do $$
declare v_p pg_proc%rowtype; v_n int;
begin
  select * into v_p from pg_proc where oid = 'public.challenge_fight_week_notify(timestamptz)'::regprocedure;
  if not v_p.prosecdef or not (v_p.proconfig @> array['search_path=public, pg_temp']) then
    raise exception '201 postflight: security definer / search_path';
  end if;
  if has_function_privilege('anon', 'public.challenge_fight_week_notify(timestamptz)', 'execute')
     or has_function_privilege('authenticated', 'public.challenge_fight_week_notify(timestamptz)', 'execute') then
    raise exception '201 postflight: anon or authenticated can run challenge_fight_week_notify';
  end if;
  select count(*) into v_n from cron.job
   where jobname = 'challenge-fight-week' and schedule = '5 * * * *'
     and command = 'select public.challenge_fight_week_notify()';
  if v_n <> 1 then raise exception '201 postflight: cron job (% rows)', v_n; end if;
  raise notice '201 applied: challenge_fight_week_notify md5 %, job challenge-fight-week 5 * * * *', md5(v_p.prosrc);
end $$;

commit;
