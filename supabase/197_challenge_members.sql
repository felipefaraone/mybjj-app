-- 197_challenge_members
-- Challenge Day, Phase 2C (members). Database part:
--   A. "Tell members": events.challenge_announced_at + public.challenge_announce(event).
--      One notification (type challenge_open) per approved user who acts for an active
--      student of the event's gyms: adults themselves, kids through their guardians.
--   B. public.challenge_email_candidates(now): the "your opponent is ready" emails due,
--      read by the trial-emails Edge Function (service_role only).
--
-- Additive. No existing row changes. No policy changes. Nothing scheduled.
-- Run as ONE transaction (psql -v ON_ERROR_STOP=1 -f, or paste whole in the SQL Editor).
-- Re-runnable: the preflight accepts the constraints as 191 left them or as 197 leaves them.
-- Verify: 197_challenge_members_verify.sql. Undo: 197_challenge_members_rollback.sql.
--
-- Not changed (on purpose):
--   * email_optouts.kind stays ('all','monthly_recap','mia','trial'). The unsubscribe Edge
--     Function only accepts those kinds and is out of scope, so the challenge email's
--     unsubscribe link is signed for 'all'. email_recipients_for_student(student,'challenge')
--     already honours an 'all' opt-out (138: o.kind in ('all', p_kind)).
--   * email_sends.kind already allows 'challenge' (191 block 3).

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight
-- ---------------------------------------------------------------------------
do $$
declare
  v_def  text;
  v_vals text[];
  r      record;
begin
  foreach v_def in array array[
    'public.challenge_my_status(uuid)', 'public._challenge_require_staff()',
    'public._challenge_display_name(uuid)', 'public.challenge_entry_profile(uuid)',
    'public.challenge_fight_is_live(public.challenge_fights)',
    'public._competition_notify_recipients(uuid)', 'public.email_recipients_for_student(uuid, text)',
    'public.create_notification(uuid, text, text, text, text, uuid, jsonb, boolean)'] loop
    if to_regprocedure(v_def) is null then
      raise exception '197 preflight: % missing (apply 191 / 154 / 138 first)', v_def;
    end if;
  end loop;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'events' and column_name = 'signups_close_on') then
    raise exception '197 preflight: events.signups_close_on missing (apply 191 first)';
  end if;

  -- The notifications CHECKs must be exactly what 191 left (or what 197 leaves, on a re-run).
  for r in select * from (values
    ('notifications_type_check',
     array['admin_message','challenge_fight_confirmed','challenge_looking_again','challenge_opponent_found',
           'challenge_pull_out','competition_points','competition_result','feedback_received',
           'guardian_request','photo_approved','photo_rejected','promotion'],
     array['challenge_open']),
    ('notifications_related_entity_type_check',
     array['admin_message','challenge_fight','competition_award','competition_result','feedback',
           'guardianship','photo_approval','promotion','trial_referral'],
     array['event'])
  ) as t(conname, expected, added) loop
    select pg_get_constraintdef(c.oid) into v_def
      from pg_constraint c
     where c.conrelid = 'public.notifications'::regclass and c.conname = r.conname;
    if v_def is null then
      raise exception '197 preflight: constraint % not found on public.notifications', r.conname;
    end if;
    select array_agg(m[1] order by m[1]) into v_vals
      from regexp_matches(v_def, '''([^'']+)''', 'g') as m;
    if not (v_vals = r.expected
            or v_vals = (select array_agg(x order by x) from unnest(r.expected || r.added) x)) then
      raise exception '197 preflight: % is % (expected 191''s %)', r.conname, v_vals, r.expected;
    end if;
  end loop;

  -- email_sends must already take 'challenge' (191).
  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c
   where c.conrelid = 'public.email_sends'::regclass and c.conname = 'email_sends_kind_check';
  if position('''challenge''' in coalesce(v_def, '')) = 0 then
    raise exception '197 preflight: email_sends_kind_check has no challenge (apply 191 first)';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1. events.challenge_announced_at
-- ---------------------------------------------------------------------------
alter table public.events add column if not exists challenge_announced_at timestamptz;
comment on column public.events.challenge_announced_at is
  'When staff told members that Challenge Day sign ups are open (197, challenge_announce). Null = not yet.';

-- ---------------------------------------------------------------------------
-- 2. notifications: 191's values + challenge_open / event
-- ---------------------------------------------------------------------------
alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type = any (array[
  'photo_approved','photo_rejected','feedback_received','promotion','admin_message',
  'guardian_request','competition_points','competition_result',
  'challenge_opponent_found','challenge_looking_again','challenge_fight_confirmed','challenge_pull_out',
  'challenge_open'                                                        -- 197
]::text[]));

alter table public.notifications drop constraint notifications_related_entity_type_check;
alter table public.notifications add constraint notifications_related_entity_type_check check (related_entity_type = any (array[
  'photo_approval','feedback','promotion','admin_message','guardianship',
  'competition_award','trial_referral','competition_result',
  'challenge_fight',
  'event'                                                                 -- 197
]::text[]));

-- ---------------------------------------------------------------------------
-- 3. challenge_announce(event): staff only, once per event, today or later (Sydney).
--    Returns how many people were notified. A second call returns 0 and changes nothing.
-- ---------------------------------------------------------------------------
create or replace function public.challenge_announce(p_event uuid)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_ev    public.events%rowtype;
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  v_units text;
  v_title text := 'Challenge Day: sign ups are open';
  v_body  text;
  v_count integer := 0;
  v_id    uuid;
  r       record;
begin
  perform public._challenge_require_staff();

  select * into v_ev from public.events where id = p_event for update;
  if not found or v_ev.type is distinct from 'challenge_day' then
    raise exception 'This is not a Challenge Day event';
  end if;
  if v_ev."date" < v_today then
    raise exception 'This Challenge Day has already happened';
  end if;
  if v_ev.challenge_announced_at is not null then
    return 0;
  end if;

  select string_agg(btrim(u.name), ', ' order by btrim(u.name)) into v_units
    from public.units u where u.id = any(v_ev.unit_ids);
  v_body := to_char(v_ev."date", 'FMDay FMDD FMMonth')
         || coalesce(' · ' || nullif(v_units, ''), '') || '.'
         || coalesce(' Sign up by ' || to_char(v_ev.signups_close_on, 'Dy FMDD Mon') || '.', '');

  for r in
    select distinct n.user_id
      from public.students s
      cross join lateral public._competition_notify_recipients(s.id) n
      join public.users u on u.id = n.user_id
     where s.unit_id = any(v_ev.unit_ids)
       and s.active is not false
       and u.status = 'approved'
  loop
    begin
      v_id := public.create_notification(
        r.user_id, 'challenge_open', v_title, v_body, 'event', v_ev.id,
        jsonb_build_object('event_id', v_ev.id), false);
      if v_id is not null then v_count := v_count + 1; end if;
    exception when others then
      raise warning 'challenge announce notify failed: %', sqlerrm;
    end;
  end loop;

  update public.events set challenge_announced_at = now() where id = v_ev.id;
  return v_count;
end $$;

revoke all on function public.challenge_announce(uuid) from public, anon;
grant execute on function public.challenge_announce(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 4. challenge_email_candidates(now): one row per (fighter side still pending on a
--    sent, live fight) x recipient. period_key = the fight id. Guests and fighters
--    with no address never appear. A row with an email_sends row for the same
--    (kind, period_key, student, recipient) is gone, except a genuine failure
--    (status 'failed', error not 'sending'), which comes back as attempt_status
--    'failed' so the sender retries it. Only events today or later (Sydney, at p_now).
-- ---------------------------------------------------------------------------
create or replace function public.challenge_email_candidates(p_now timestamptz)
returns table (
  fight_id           uuid,
  entry_id           uuid,
  student_id         uuid,
  event_id           uuid,
  period_key         text,
  recipient          text,          -- lowercased, trimmed (email_recipients_for_student)
  recipient_name     text,          -- the adult's first name, or the guardian's name
  is_guardian        boolean,
  first_name         text,          -- the fighter's first name (the child's, for guardians)
  opponent_name      text,          -- adults: full name; kids: first name + initial
  opponent_gym       text,
  opponent_belt      text,          -- belt key (BA / BK), the sender turns it into a label
  opponent_degree    integer,
  opponent_prog      text,
  event_date         date,
  pullouts_close_on  date,
  unit_name          text,          -- the fighter's gym
  attempt_status     text           -- null = never tried, 'failed' = retry
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with sides as (
    select f.id as fight_id, f.event_id, f.entry_a as mine, f.entry_b as opp
      from public.challenge_fights f
     where f.state = 'sent' and public.challenge_fight_is_live(f) and f.a_response = 'pending'
    union all
    select f.id, f.event_id, f.entry_b, f.entry_a
      from public.challenge_fights f
     where f.state = 'sent' and public.challenge_fight_is_live(f) and f.b_response = 'pending'
  )
  select x.fight_id, e.id, s.id, ev.id, x.fight_id::text,
         rc.email, rc.display_name, rc.is_guardian,
         coalesce(nullif(btrim(s.first_name::text), ''), split_part(btrim(coalesce(s.full_name::text, '')), ' ', 1)),
         public._challenge_display_name(x.opp), op.gym, op.belt, op.degree, op.prog,
         ev."date", ev.pullouts_close_on, btrim(un.name),
         es.status
    from sides x
    join public.challenge_entries e on e.id = x.mine and e.student_id is not null and e.withdrawn_at is null
    join public.students s          on s.id = e.student_id and s.active is not false
    join public.events ev           on ev.id = x.event_id and ev.type = 'challenge_day'
    left join public.units un       on un.id = s.unit_id
    cross join lateral public.challenge_entry_profile(x.opp) op
    cross join lateral public.email_recipients_for_student(s.id, 'challenge') rc
    left join public.email_sends es
           on es.kind = 'challenge' and es.period_key = x.fight_id::text
          and es.student_id = s.id and lower(es.recipient_email::text) = rc.email
   where ev."date" >= (p_now at time zone 'Australia/Sydney')::date
     and (es.id is null or (es.status = 'failed' and es.error is distinct from 'sending'))
   order by ev."date", x.fight_id, rc.email
$$;

revoke all on function public.challenge_email_candidates(timestamptz) from public, anon, authenticated;
grant execute on function public.challenge_email_candidates(timestamptz) to service_role;

-- ---------------------------------------------------------------------------
-- 5. Postflight
-- ---------------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'events' and column_name = 'challenge_announced_at') then
    raise exception '197 postflight: events.challenge_announced_at missing';
  end if;
  if position('''challenge_open''' in (select pg_get_constraintdef(oid) from pg_constraint
       where conrelid = 'public.notifications'::regclass and conname = 'notifications_type_check')) = 0
     or position('''event''' in (select pg_get_constraintdef(oid) from pg_constraint
       where conrelid = 'public.notifications'::regclass and conname = 'notifications_related_entity_type_check')) = 0 then
    raise exception '197 postflight: notifications constraints not widened';
  end if;
  if not has_function_privilege('authenticated', 'public.challenge_announce(uuid)', 'execute')
     or has_function_privilege('anon', 'public.challenge_announce(uuid)', 'execute') then
    raise exception '197 postflight: challenge_announce grants wrong';
  end if;
  if not has_function_privilege('service_role', 'public.challenge_email_candidates(timestamptz)', 'execute')
     or has_function_privilege('authenticated', 'public.challenge_email_candidates(timestamptz)', 'execute')
     or has_function_privilege('anon', 'public.challenge_email_candidates(timestamptz)', 'execute') then
    raise exception '197 postflight: challenge_email_candidates grants wrong';
  end if;
end $$;

commit;
