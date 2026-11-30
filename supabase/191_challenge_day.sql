-- 191_challenge_day
-- Challenge Day in the app, Phase A (database only, no frontend change).
--
-- Applied 30 Nov 2026 in the Supabase SQL Editor in 5 blocks (each its own transaction), in this order.
-- This file is the record of what was applied. It is NOT re-runnable as is (tables and
-- constraints already exist); to undo, use 191_challenge_day_rollback.sql.
-- Verified with 191_challenge_day_verify.sql (15 checks, all pass, rolled back).
--
-- Model
--   events.type = 'challenge_day' + signups_close_on / pullouts_close_on (required for that type)
--   challenge_entries  one row per person signed up: a student, or a guest from another gym
--   challenge_fights   one row per fight; status is DERIVED by challenge_fight_status(), never stored
--   Members never read the tables: RLS is staff read only, every write and every member read
--   goes through SECURITY DEFINER RPCs that return sanitised data
--   (kids: first name + initial, no photo; exact weight only for the opponent).
--
-- Source functions (one per question)
--   challenge_fight_status(fight)   draft | proposed | confirmed | pulled_out | cancelled
--   challenge_entry_status(entry)   signed_up | opponent_found | confirmed | looking_again | withdrawn (member view)
--   challenge_entry_profile(entry)  prog, belt, degree, age, weight, height, gym (student or guest)
--   challenge_distance(a, b)        closeness score for suggestions (ranks, never filters)
--   _challenge_display_name(entry)  adult full name, kid first name + initial
--
-- Product decisions (John, 30 Nov 2026): 2 or 3 a year; all staff can set up fights; opponent sees
-- the exact weight; sign up and pull out deadlines; no limits on suggestions (kids only with kids);
-- optional pull out reason; members see the unmatched names; guests from other gyms; no kid photos.


-- ============================================================================================
-- Block 1 of 5: schema + RLS. Additive only, no existing row changes.
-- ============================================================================================
begin;

-- 1) events: Challenge Day deadlines (appended at the end of the table)
alter table public.events
  add column if not exists signups_close_on date,
  add column if not exists pullouts_close_on date;

alter table public.events
  add constraint events_challenge_deadlines_chk
  check (
    type is distinct from 'challenge_day'
    or (signups_close_on is not null
        and pullouts_close_on is not null
        and signups_close_on <= "date"
        and pullouts_close_on <= "date")
  );

-- 2) challenge_entries: one row per person signed up (a student, or a guest from another gym)
create table public.challenge_entries (
  id               uuid primary key default gen_random_uuid(),
  event_id         uuid not null references public.events(id) on delete cascade,
  student_id       uuid references public.students(id) on delete cascade,
  guest_name       text,
  guest_gym        text,
  guest_belt       text,
  guest_degree     integer,
  guest_prog       text,
  guest_age        integer,
  weight_kg        integer,
  height_cm        integer,
  created_via      text not null check (created_via in ('self','guardian','staff')),
  created_by       uuid references public.users(id) on delete set null,
  created_at       timestamptz not null default now(),
  withdrawn_at     timestamptz,
  withdrawn_by     uuid references public.users(id) on delete set null,
  withdraw_reason  text,
  constraint challenge_entries_who_chk check (
    (student_id is not null
       and guest_name is null and guest_gym is null and guest_belt is null
       and guest_degree is null and guest_prog is null and guest_age is null)
    or
    (student_id is null
       and nullif(btrim(guest_name),'') is not null
       and nullif(btrim(guest_gym),'')  is not null
       and nullif(btrim(guest_belt),'') is not null
       and guest_prog in ('adult','kids'))
  ),
  constraint challenge_entries_weight_chk check (weight_kg is null or weight_kg between 10 and 250),
  constraint challenge_entries_height_chk check (height_cm is null or height_cm between 80 and 230),
  constraint challenge_entries_age_chk    check (guest_age is null or guest_age between 3 and 99),
  constraint challenge_entries_degree_chk check (guest_degree is null or guest_degree between 0 and 10)
);
create unique index challenge_entries_event_student_uq
  on public.challenge_entries(event_id, student_id) where student_id is not null;
create index challenge_entries_event_idx on public.challenge_entries(event_id);

-- 3) challenge_fights: one row per fight. Status is DERIVED (block 2), never stored.
create table public.challenge_fights (
  id              uuid primary key default gen_random_uuid(),
  event_id        uuid not null references public.events(id) on delete cascade,
  entry_a         uuid not null references public.challenge_entries(id) on delete cascade,
  entry_b         uuid not null references public.challenge_entries(id) on delete cascade,
  state           text not null default 'draft' check (state in ('draft','sent','cancelled')),
  a_response      text not null default 'pending' check (a_response in ('pending','confirmed','declined')),
  b_response      text not null default 'pending' check (b_response in ('pending','confirmed','declined')),
  a_responded_at  timestamptz,
  a_responded_by  uuid references public.users(id) on delete set null,
  b_responded_at  timestamptz,
  b_responded_by  uuid references public.users(id) on delete set null,
  pullout_reason  text,
  pullout_late    boolean not null default false,
  bout_order      integer,
  start_time      time,
  billing         text not null default 'regular' check (billing in ('main','co_main','regular')),
  created_by      uuid references public.users(id) on delete set null,
  created_at      timestamptz not null default now(),
  sent_by         uuid references public.users(id) on delete set null,
  sent_at         timestamptz,
  updated_by      uuid references public.users(id) on delete set null,
  updated_at      timestamptz not null default now(),
  constraint challenge_fights_distinct_chk check (entry_a <> entry_b)
);
create index challenge_fights_event_idx   on public.challenge_fights(event_id);
create index challenge_fights_entry_a_idx on public.challenge_fights(entry_a);
create index challenge_fights_entry_b_idx on public.challenge_fights(entry_b);

-- 4) RLS: staff read only. Every write goes through SECURITY DEFINER RPCs.
alter table public.challenge_entries enable row level security;
alter table public.challenge_fights  enable row level security;

create policy challenge_entries_staff_select on public.challenge_entries
  for select to authenticated using (public.is_staff() or public.is_admin());
create policy challenge_fights_staff_select on public.challenge_fights
  for select to authenticated using (public.is_staff() or public.is_admin());

revoke all on public.challenge_entries, public.challenge_fights from anon;
revoke insert, update, delete, truncate on public.challenge_entries, public.challenge_fights from authenticated;

commit;


-- ============================================================================================
-- Block 2 of 5: source functions + integrity triggers. No data changes.
-- ============================================================================================
begin;

-- Belt rank inside its program. Keys are the app's BA / BK keys. Unknown belt -> null.
create or replace function public.challenge_belt_rank(p_belt text, p_prog text)
returns integer language sql immutable set search_path = public as $$
  select case when p_prog = 'kids' then
    array_position(array['white','grey/white','grey','grey/black','yellow/white','yellow','yellow/black',
                         'orange/white','orange','orange/black','green/white','green','green/black'],
                   lower(btrim(p_belt)))
  else
    array_position(array['white','blue','purple','brown','black'], lower(btrim(p_belt)))
  end
$$;

-- SOURCE: everything about one fighter, student or guest.
create or replace function public.challenge_entry_profile(p_entry uuid)
returns table(entry_id uuid, event_id uuid, student_id uuid, is_guest boolean, prog text, belt text,
              degree integer, age integer, weight_kg integer, height_cm integer, gym text, unit_id uuid,
              withdrawn boolean)
language sql stable security definer set search_path = public as $$
  select e.id, e.event_id, e.student_id, (e.student_id is null),
         coalesce(s.prog, e.guest_prog),
         coalesce(s.belt, e.guest_belt),
         coalesce(s.degree, e.guest_degree, 0),
         case when s.id is not null then date_part('year', age(s.date_of_birth))::int else e.guest_age end,
         coalesce(e.weight_kg, s.weight_kg),
         coalesce(e.height_cm, s.height_cm),
         coalesce(u.name, e.guest_gym),
         s.unit_id,
         (e.withdrawn_at is not null)
    from public.challenge_entries e
    left join public.students s on s.id = e.student_id
    left join public.units u on u.id = s.unit_id
   where e.id = p_entry
$$;

-- SOURCE: fight status. Derived, never stored.
create or replace function public.challenge_fight_status(f public.challenge_fights)
returns text language sql immutable set search_path = public as $$
  select case
    when f.state = 'cancelled' then 'cancelled'
    when f.a_response = 'declined' or f.b_response = 'declined' then 'pulled_out'
    when f.state = 'draft' then 'draft'
    when f.a_response = 'confirmed' and f.b_response = 'confirmed' then 'confirmed'
    else 'proposed'
  end
$$;

create or replace function public.challenge_fight_is_live(f public.challenge_fights)
returns boolean language sql immutable set search_path = public as $$
  select public.challenge_fight_status(f) in ('draft','proposed','confirmed')
$$;

-- SOURCE: what the member sees. Drafts are invisible to members.
create or replace function public.challenge_entry_status(p_entry uuid)
returns text language plpgsql stable security definer set search_path = public as $$
declare
  v_withdrawn boolean;
  v_live text;
  v_last public.challenge_fights%rowtype;
begin
  select (withdrawn_at is not null) into v_withdrawn from public.challenge_entries where id = p_entry;
  if v_withdrawn is null then return null; end if;
  if v_withdrawn then return 'withdrawn'; end if;

  select public.challenge_fight_status(f) into v_live
    from public.challenge_fights f
   where (f.entry_a = p_entry or f.entry_b = p_entry)
     and f.state = 'sent' and public.challenge_fight_is_live(f)
   order by f.sent_at desc nulls last
   limit 1;
  if v_live = 'confirmed' then return 'confirmed'; end if;
  if v_live = 'proposed'  then return 'opponent_found'; end if;

  select f.* into v_last
    from public.challenge_fights f
   where (f.entry_a = p_entry or f.entry_b = p_entry) and f.state in ('sent','cancelled') and f.sent_at is not null
   order by f.sent_at desc nulls last
   limit 1;
  if found and public.challenge_fight_status(v_last) in ('pulled_out','cancelled') then
    return 'looking_again';
  end if;
  return 'signed_up';
end $$;

-- SOURCE: closeness score for suggestions (lower = closer). Ranks only, never filters.
-- 1 belt = 10, 1 stripe = 2, 1 kg = 1, 1 year = 1 (3 for kids), 4 cm = 1. Missing data adds a fixed penalty.
create or replace function public.challenge_distance(p_a uuid, p_b uuid)
returns numeric language sql stable security definer set search_path = public as $$
  with a as (select * from public.challenge_entry_profile(p_a)),
       b as (select * from public.challenge_entry_profile(p_b))
  select
      coalesce(abs( (public.challenge_belt_rank(a.belt,a.prog)*10 + least(a.degree,4)*2)
                  - (public.challenge_belt_rank(b.belt,b.prog)*10 + least(b.degree,4)*2))::numeric, 20)
    + coalesce(abs(a.weight_kg - b.weight_kg)::numeric, 15)
    + coalesce(abs(a.age - b.age)::numeric * case when a.prog = 'kids' then 3 else 1 end, 6)
    + coalesce(abs(a.height_cm - b.height_cm)::numeric / 4, 4)
  from a, b
$$;

-- Guard: entries only on Challenge Day events.
create or replace function public._challenge_entry_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.events ev where ev.id = new.event_id and ev.type = 'challenge_day') then
    raise exception 'challenge entry: event is not a Challenge Day' using errcode = 'check_violation';
  end if;
  return new;
end $$;

create trigger trg_challenge_entry_guard
  before insert or update of event_id on public.challenge_entries
  for each row execute function public._challenge_entry_guard();

-- Guard: same event, kids only with kids, one live fight per fighter, no withdrawn fighter.
create or replace function public._challenge_fight_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare pa record; pb record;
begin
  perform pg_advisory_xact_lock(hashtext('challenge_fight:' || new.event_id::text));
  select * into pa from public.challenge_entry_profile(new.entry_a);
  select * into pb from public.challenge_entry_profile(new.entry_b);
  if pa.entry_id is null or pb.entry_id is null then
    raise exception 'challenge fight: entry not found' using errcode = 'check_violation';
  end if;
  if pa.event_id <> new.event_id or pb.event_id <> new.event_id then
    raise exception 'challenge fight: both fighters must be in this event' using errcode = 'check_violation';
  end if;
  if pa.prog is distinct from pb.prog then
    raise exception 'challenge fight: kids are only matched with kids' using errcode = 'check_violation';
  end if;
  if public.challenge_fight_is_live(new) then
    if pa.withdrawn or pb.withdrawn then
      raise exception 'challenge fight: a fighter has withdrawn' using errcode = 'check_violation';
    end if;
    if exists (select 1 from public.challenge_fights f
                where f.id <> new.id and public.challenge_fight_is_live(f)
                  and (f.entry_a in (new.entry_a, new.entry_b) or f.entry_b in (new.entry_a, new.entry_b))) then
      raise exception 'challenge fight: a fighter already has a fight' using errcode = 'check_violation';
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

create trigger trg_challenge_fight_guard
  before insert or update on public.challenge_fights
  for each row execute function public._challenge_fight_guard();

-- Internal helpers: not callable from the app.
revoke execute on function public.challenge_entry_profile(uuid)          from public, anon, authenticated;
revoke execute on function public.challenge_entry_status(uuid)           from public, anon, authenticated;
revoke execute on function public.challenge_distance(uuid, uuid)         from public, anon, authenticated;
revoke execute on function public._challenge_entry_guard()               from public, anon, authenticated;
revoke execute on function public._challenge_fight_guard()               from public, anon, authenticated;

commit;


-- ============================================================================================
-- Block 3 of 5: notification + email kinds, lock the old Competing list on Challenge Day.
-- ============================================================================================
begin;

-- 1) notifications: same values as before + Challenge Day ones
alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type = any (array[
  'photo_approved','photo_rejected','feedback_received','promotion','admin_message',
  'guardian_request','competition_points','competition_result',
  'challenge_opponent_found','challenge_looking_again','challenge_fight_confirmed','challenge_pull_out'
]::text[]));

alter table public.notifications drop constraint notifications_related_entity_type_check;
alter table public.notifications add constraint notifications_related_entity_type_check check (related_entity_type = any (array[
  'photo_approval','feedback','promotion','admin_message','guardianship',
  'competition_award','trial_referral','competition_result',
  'challenge_fight'
]::text[]));

-- 2) email_sends: Challenge Day emails count in the same daily budget
alter table public.email_sends drop constraint email_sends_kind_check;
alter table public.email_sends add constraint email_sends_kind_check
  check (kind = any (array['monthly_recap','mia','trial','challenge']::text[]));

-- 3) On a Challenge Day event, Competing comes from challenge_entries. The old list cannot change.
create or replace function public._events_challenge_competing_lock()
returns trigger language plpgsql set search_path = public as $$
begin
  if new.type = 'challenge_day'
     and new.competing_legacy_ids is distinct from old.competing_legacy_ids then
    raise exception 'On Challenge Day, sign up through the Challenge Day sign up' using errcode = 'check_violation';
  end if;
  return new;
end $$;

create trigger trg_events_challenge_competing_lock
  before update of competing_legacy_ids on public.events
  for each row execute function public._events_challenge_competing_lock();

commit;


-- ============================================================================================
-- Block 4 of 5: member and parent RPCs + internal helpers.
-- ============================================================================================
begin;

-- INTERNAL: who the caller acts for (self + kids with an active 'manage' guardianship)
create or replace function public._challenge_actable_students()
returns table(student_id uuid, via text)
language sql stable security definer set search_path = public as $$
  select s.id, 'self'::text
    from public.students s
   where s.user_id = auth.uid() and s.active is not false
  union
  select g.student_id, 'guardian'::text
    from public.guardianships g
    join public.students s on s.id = g.student_id
   where g.guardian_user_id = auth.uid() and g.status = 'active' and g.access = 'manage'
     and s.active is not false
$$;

-- SOURCE: display name. Adults: full name. Kids: first name + last initial.
create or replace function public._challenge_display_name(p_entry uuid)
returns text language sql stable security definer set search_path = public as $$
  select case
    when coalesce(s.prog, e.guest_prog) = 'kids' then
      coalesce(nullif(btrim(s.first_name),''), split_part(btrim(coalesce(s.full_name, e.guest_name)),' ',1))
      || case when position(' ' in btrim(coalesce(s.full_name, e.guest_name))) > 0
              then ' ' || upper(left(regexp_replace(btrim(coalesce(s.full_name, e.guest_name)), '^.*\s', ''), 1)) || '.'
              else '' end
    else coalesce(nullif(btrim(s.full_name),''), btrim(e.guest_name))
  end
  from public.challenge_entries e
  left join public.students s on s.id = e.student_id
  where e.id = p_entry
$$;

-- INTERNAL: notify a fighter (the student and their active guardians). Guests get nothing.
create or replace function public._challenge_notify_fighter(
  p_entry uuid, p_type text, p_fight uuid, p_title_self text, p_title_guardian text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
declare r record; v_student uuid; v_first text;
begin
  select e.student_id, coalesce(nullif(btrim(s.first_name),''), split_part(btrim(s.full_name),' ',1))
    into v_student, v_first
    from public.challenge_entries e left join public.students s on s.id = e.student_id
   where e.id = p_entry;
  if v_student is null then return; end if;
  for r in select * from public._competition_notify_recipients(v_student) loop
    begin
      perform public.create_notification(
        r.user_id, p_type,
        case when r.is_guardian then replace(p_title_guardian, '{name}', coalesce(v_first, 'Your child')) else p_title_self end,
        p_body, 'challenge_fight', p_fight,
        jsonb_build_object('fight_id', p_fight, 'entry_id', p_entry, 'student_id', v_student), false);
    exception when others then
      raise warning 'challenge notify (fighter) failed: %', sqlerrm;
    end;
  end loop;
end $$;

-- INTERNAL: notify staff and owners of the event's gyms
create or replace function public._challenge_notify_staff(p_event uuid, p_type text, p_fight uuid, p_title text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
declare r record;
begin
  for r in
    select distinct x.user_id from (
      select st.user_id from public.staff st, public.events ev
       where ev.id = p_event and st.user_id is not null and st.active is not false and st.unit_id = any(ev.unit_ids)
      union
      select uo.user_id from public.unit_owners uo, public.events ev
       where ev.id = p_event and uo.unit_id = any(ev.unit_ids)
    ) x where x.user_id is not null
  loop
    begin
      perform public.create_notification(
        r.user_id, p_type, p_title, p_body, 'challenge_fight', p_fight,
        jsonb_build_object('event_id', p_event, 'fight_id', p_fight), false);
    exception when others then
      raise warning 'challenge notify (staff) failed: %', sqlerrm;
    end;
  end loop;
end $$;

-- INTERNAL: once both sides confirmed, tell both fighters
create or replace function public._challenge_after_confirm(p_fight uuid)
returns void language plpgsql security definer set search_path = public as $$
declare f public.challenge_fights%rowtype; v_date text;
begin
  select * into f from public.challenge_fights where id = p_fight;
  if not found or public.challenge_fight_status(f) <> 'confirmed' then return; end if;
  select to_char(ev."date", 'FMDay FMDD FMMonth') into v_date from public.events ev where ev.id = f.event_id;
  perform public._challenge_notify_fighter(f.entry_a, 'challenge_fight_confirmed', f.id,
    'Your Challenge Day fight is confirmed', '{name}''s Challenge Day fight is confirmed',
    'vs ' || public._challenge_display_name(f.entry_b) || coalesce(' · ' || v_date, ''));
  perform public._challenge_notify_fighter(f.entry_b, 'challenge_fight_confirmed', f.id,
    'Your Challenge Day fight is confirmed', '{name}''s Challenge Day fight is confirmed',
    'vs ' || public._challenge_display_name(f.entry_a) || coalesce(' · ' || v_date, ''));
end $$;

-- INTERNAL: pull out (member and staff). Declines the live fight, withdraws the entry.
create or replace function public._challenge_pull_out(p_entry uuid, p_reason text, p_actor uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_e public.challenge_entries%rowtype;
  v_ev public.events%rowtype;
  f public.challenge_fights%rowtype;
  v_fight uuid;
  v_other uuid;
  v_late boolean;
  v_reason text := nullif(btrim(p_reason), '');
  v_name text;
begin
  select * into v_e from public.challenge_entries where id = p_entry for update;
  if not found or v_e.withdrawn_at is not null then return; end if;
  select * into v_ev from public.events where id = v_e.event_id;
  v_late := v_ev.pullouts_close_on is not null
            and (now() at time zone 'Australia/Sydney')::date > v_ev.pullouts_close_on;
  v_name := public._challenge_display_name(p_entry);

  select * into f from public.challenge_fights x
   where (x.entry_a = p_entry or x.entry_b = p_entry) and public.challenge_fight_is_live(x)
   limit 1 for update;
  if found then
    v_fight := f.id;
    if f.state = 'draft' then
      update public.challenge_fights set state = 'cancelled', updated_by = p_actor where id = f.id;
    else
      if f.entry_a = p_entry then
        update public.challenge_fights
           set a_response = 'declined', a_responded_at = now(), a_responded_by = p_actor,
               pullout_reason = v_reason, pullout_late = v_late, updated_by = p_actor
         where id = f.id;
        v_other := f.entry_b;
      else
        update public.challenge_fights
           set b_response = 'declined', b_responded_at = now(), b_responded_by = p_actor,
               pullout_reason = v_reason, pullout_late = v_late, updated_by = p_actor
         where id = f.id;
        v_other := f.entry_a;
      end if;
      perform public._challenge_notify_fighter(v_other, 'challenge_looking_again', f.id,
        'Your Challenge Day opponent pulled out', '{name}''s Challenge Day opponent pulled out',
        'A coach is finding you someone new.');
    end if;
  end if;

  update public.challenge_entries
     set withdrawn_at = now(), withdrawn_by = p_actor, withdraw_reason = v_reason
   where id = p_entry;

  perform public._challenge_notify_staff(v_e.event_id, 'challenge_pull_out', v_fight,
    v_name || ' pulled out of Challenge Day' || case when v_late then ' (late)' else '' end,
    coalesce(v_reason, 'No reason given'));
end $$;

-- RPC: sign up yourself or your kid. Weight required. Weight and height go back to the profile; DOB only fills a gap.
create or replace function public.challenge_sign_up(
  p_event uuid, p_student uuid, p_weight_kg integer, p_height_cm integer default null, p_dob date default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_via text; v_ev public.events%rowtype; v_s public.students%rowtype; v_id uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  select a.via into v_via from public._challenge_actable_students() a where a.student_id = p_student limit 1;
  if v_via is null then raise exception 'You can only sign up yourself or your own kids' using errcode = '42501'; end if;
  select * into v_ev from public.events where id = p_event;
  if not found or v_ev.type is distinct from 'challenge_day' then raise exception 'This is not a Challenge Day event'; end if;
  if (now() at time zone 'Australia/Sydney')::date > v_ev.signups_close_on then raise exception 'Sign ups are closed'; end if;
  select * into v_s from public.students where id = p_student;
  if v_s.unit_id is null or not (v_s.unit_id = any(v_ev.unit_ids)) then raise exception 'This Challenge Day is not at your gym'; end if;
  if p_weight_kg is null then raise exception 'Weight is required'; end if;

  update public.students
     set weight_kg = p_weight_kg,
         height_cm = coalesce(p_height_cm, height_cm),
         date_of_birth = coalesce(date_of_birth, p_dob)
   where id = p_student;

  insert into public.challenge_entries (event_id, student_id, weight_kg, height_cm, created_via, created_by)
  values (p_event, p_student, p_weight_kg, coalesce(p_height_cm, v_s.height_cm), v_via, auth.uid())
  on conflict (event_id, student_id) where student_id is not null
  do update set weight_kg = excluded.weight_kg,
                height_cm = excluded.height_cm,
                withdrawn_at = null, withdrawn_by = null, withdraw_reason = null
  returning id into v_id;
  return v_id;
end $$;

-- RPC: leave the event (optional reason)
create or replace function public.challenge_withdraw(p_entry uuid, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_student uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  select student_id into v_student from public.challenge_entries where id = p_entry;
  if v_student is null or not exists (select 1 from public._challenge_actable_students() a where a.student_id = v_student) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  perform public._challenge_pull_out(p_entry, p_reason, auth.uid());
end $$;

-- RPC: confirm or decline your fight. Declining = pulling out.
create or replace function public.challenge_respond(p_fight uuid, p_entry uuid, p_response text, p_reason text default null)
returns text language plpgsql security definer set search_path = public as $$
declare f public.challenge_fights%rowtype; v_student uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  select student_id into v_student from public.challenge_entries where id = p_entry;
  if v_student is null or not exists (select 1 from public._challenge_actable_students() a where a.student_id = v_student) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  select * into f from public.challenge_fights where id = p_fight for update;
  if not found or p_entry not in (f.entry_a, f.entry_b) then raise exception 'Fight not found'; end if;
  if f.state <> 'sent' or not public.challenge_fight_is_live(f) then raise exception 'This fight is no longer open'; end if;

  if p_response = 'declined' then
    perform public._challenge_pull_out(p_entry, p_reason, auth.uid());
    return 'pulled_out';
  elsif p_response <> 'confirmed' then
    raise exception 'Response must be confirmed or declined';
  end if;

  if f.entry_a = p_entry then
    update public.challenge_fights set a_response = 'confirmed', a_responded_at = now(), a_responded_by = auth.uid(), updated_by = auth.uid() where id = p_fight;
  else
    update public.challenge_fights set b_response = 'confirmed', b_responded_at = now(), b_responded_by = auth.uid(), updated_by = auth.uid() where id = p_fight;
  end if;
  perform public._challenge_after_confirm(p_fight);
  select * into f from public.challenge_fights where id = p_fight;
  return public.challenge_fight_status(f);
end $$;

-- RPC: everything the member and parent screens need, per person they act for
create or replace function public.challenge_my_status(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_ev public.events%rowtype;
  v_people jsonb := '[]'::jsonb;
  r record;
  v_entry uuid;
  v_status text;
  f public.challenge_fights%rowtype;
  v_opp uuid;
  v_side text;
  p record;
  v_fight jsonb;
  v_today date := (now() at time zone 'Australia/Sydney')::date;
begin
  select * into v_ev from public.events where id = p_event and type = 'challenge_day';
  if not found then return null; end if;

  for r in
    select a.student_id, a.via, s.full_name, s.first_name, s.prog, s.weight_kg, s.height_cm, s.date_of_birth
      from public._challenge_actable_students() a
      join public.students s on s.id = a.student_id
     where s.unit_id = any(v_ev.unit_ids)
  loop
    v_entry := null; v_status := null; v_fight := null;
    select e.id into v_entry from public.challenge_entries e where e.event_id = p_event and e.student_id = r.student_id;
    if v_entry is not null then v_status := public.challenge_entry_status(v_entry); end if;

    if v_status in ('opponent_found', 'confirmed') then
      select * into f from public.challenge_fights x
       where (x.entry_a = v_entry or x.entry_b = v_entry) and x.state = 'sent' and public.challenge_fight_is_live(x)
       order by x.sent_at desc nulls last limit 1;
      v_side := case when f.entry_a = v_entry then 'a' else 'b' end;
      v_opp  := case when v_side = 'a' then f.entry_b else f.entry_a end;
      select * into p from public.challenge_entry_profile(v_opp);
      v_fight := jsonb_build_object(
        'fight_id', f.id,
        'my_response', case when v_side = 'a' then f.a_response else f.b_response end,
        'bout_order', f.bout_order, 'start_time', f.start_time, 'billing', f.billing,
        'opponent', jsonb_build_object(
          'name', public._challenge_display_name(v_opp),
          'student_id', case when p.prog = 'adult' then p.student_id end,
          'photo_url', case when p.prog = 'adult' and p.student_id is not null
                            then (select s2.photo_url from public.students s2 where s2.id = p.student_id) end,
          'gym', p.gym, 'belt', p.belt, 'degree', p.degree, 'prog', p.prog,
          'age', p.age, 'height_cm', p.height_cm, 'weight_kg', p.weight_kg, 'is_guest', p.is_guest));
    end if;

    v_people := v_people || jsonb_build_array(jsonb_build_object(
      'student_id', r.student_id, 'via', r.via,
      'first_name', coalesce(nullif(btrim(r.first_name),''), split_part(btrim(r.full_name),' ',1)),
      'prog', r.prog, 'entry_id', v_entry, 'status', v_status,
      'profile', jsonb_build_object('weight_kg', r.weight_kg, 'height_cm', r.height_cm, 'has_dob', r.date_of_birth is not null),
      'fight', v_fight));
  end loop;

  return jsonb_build_object(
    'event_id', p_event,
    'signups_close_on', v_ev.signups_close_on,
    'pullouts_close_on', v_ev.pullouts_close_on,
    'signups_open', v_today <= v_ev.signups_close_on,
    'people', v_people);
end $$;

-- RPC: who is still without a fight. Adults see adults, parents see kids. No weight.
create or replace function public.challenge_unmatched(p_event uuid)
returns table(entry_id uuid, name text, gym text, belt text, degree integer, prog text)
language sql stable security definer set search_path = public as $$
  with ev as (select * from public.events where id = p_event and type = 'challenge_day'),
  me as (
    select a.student_id, s.prog
      from public._challenge_actable_students() a
      join public.students s on s.id = a.student_id, ev
     where s.unit_id = any(ev.unit_ids))
  select e.id, public._challenge_display_name(e.id), p.gym, p.belt, p.degree, p.prog
    from public.challenge_entries e
    join ev on ev.id = e.event_id
    cross join lateral public.challenge_entry_profile(e.id) p
   where e.withdrawn_at is null
     and p.prog in (select prog from me)
     and not exists (select 1 from me where me.student_id = e.student_id)
     and public.challenge_entry_status(e.id) in ('signed_up', 'looking_again')
   order by p.prog, 2
$$;

-- RPC: the live fight card (confirmed fights only) for anyone who can see the event
create or replace function public.challenge_fight_card(p_event uuid)
returns table(fight_id uuid, bout_order integer, start_time time, billing text, prog text,
              a_name text, a_gym text, a_belt text, a_degree integer,
              b_name text, b_gym text, b_belt text, b_degree integer, is_mine boolean)
language sql stable security definer set search_path = public as $$
  select f.id, f.bout_order, f.start_time, f.billing, pa.prog,
         public._challenge_display_name(f.entry_a), pa.gym, pa.belt, pa.degree,
         public._challenge_display_name(f.entry_b), pb.gym, pb.belt, pb.degree,
         exists (select 1 from public._challenge_actable_students() m
                  where m.student_id = pa.student_id or m.student_id = pb.student_id)
    from public.challenge_fights f
    join public.events ev on ev.id = f.event_id
    cross join lateral public.challenge_entry_profile(f.entry_a) pa
    cross join lateral public.challenge_entry_profile(f.entry_b) pb
   where f.event_id = p_event and ev.type = 'challenge_day'
     and (public.is_admin() or public.is_staff() or public.current_unit() = any(ev.unit_ids))
     and public.challenge_fight_status(f) = 'confirmed'
   order by f.bout_order nulls last, f.start_time nulls last
$$;

revoke execute on function public._challenge_actable_students()                              from public, anon, authenticated;
revoke execute on function public._challenge_display_name(uuid)                              from public, anon, authenticated;
revoke execute on function public._challenge_notify_fighter(uuid, text, uuid, text, text, text) from public, anon, authenticated;
revoke execute on function public._challenge_notify_staff(uuid, text, uuid, text, text)      from public, anon, authenticated;
revoke execute on function public._challenge_after_confirm(uuid)                             from public, anon, authenticated;
revoke execute on function public._challenge_pull_out(uuid, text, uuid)                      from public, anon, authenticated;

revoke execute on function public.challenge_sign_up(uuid, uuid, integer, integer, date)  from public, anon;
revoke execute on function public.challenge_withdraw(uuid, text)                          from public, anon;
revoke execute on function public.challenge_respond(uuid, uuid, text, text)               from public, anon;
revoke execute on function public.challenge_my_status(uuid)                               from public, anon;
revoke execute on function public.challenge_unmatched(uuid)                               from public, anon;
revoke execute on function public.challenge_fight_card(uuid)                              from public, anon;
grant  execute on function public.challenge_sign_up(uuid, uuid, integer, integer, date)  to authenticated;
grant  execute on function public.challenge_withdraw(uuid, text)                          to authenticated;
grant  execute on function public.challenge_respond(uuid, uuid, text, text)               to authenticated;
grant  execute on function public.challenge_my_status(uuid)                               to authenticated;
grant  execute on function public.challenge_unmatched(uuid)                               to authenticated;
grant  execute on function public.challenge_fight_card(uuid)                              to authenticated;

commit;


-- ============================================================================================
-- Block 5 of 5: staff RPCs.
-- ============================================================================================
begin;

-- INTERNAL: staff gate
create or replace function public._challenge_require_staff()
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null or not (public.is_staff() or public.is_admin()) then
    raise exception 'Staff only' using errcode = '42501';
  end if;
end $$;

-- RPC: the whole board for one event
create or replace function public.challenge_board(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_ev public.events%rowtype; v_entries jsonb; v_fights jsonb;
begin
  perform public._challenge_require_staff();
  select * into v_ev from public.events where id = p_event and type = 'challenge_day';
  if not found then return null; end if;

  select coalesce(jsonb_agg(q.x order by q.x->>'prog', q.x->>'name'), '[]'::jsonb) into v_entries
  from (
    select jsonb_build_object(
      'entry_id', e.id, 'student_id', e.student_id, 'is_guest', p.is_guest,
      'name', coalesce(nullif(btrim(s.full_name),''), btrim(e.guest_name)),
      'prog', p.prog, 'belt', p.belt, 'degree', p.degree, 'age', p.age,
      'weight_kg', p.weight_kg, 'height_cm', p.height_cm, 'gym', p.gym, 'unit_id', p.unit_id,
      'photo_url', case when p.prog = 'adult' then s.photo_url end,
      'has_app', (s.user_id is not null or exists (
                    select 1 from public.guardianships g
                     where g.student_id = s.id and g.status = 'active' and g.guardian_user_id is not null)),
      'created_via', e.created_via,
      'withdrawn', p.withdrawn, 'withdraw_reason', e.withdraw_reason, 'withdrawn_at', e.withdrawn_at,
      'member_status', public.challenge_entry_status(e.id),
      'live_fight_id', (select f.id from public.challenge_fights f
                         where (f.entry_a = e.id or f.entry_b = e.id) and public.challenge_fight_is_live(f) limit 1)
    ) as x
    from public.challenge_entries e
    left join public.students s on s.id = e.student_id
    cross join lateral public.challenge_entry_profile(e.id) p
    where e.event_id = p_event
  ) q;

  select coalesce(jsonb_agg(jsonb_build_object(
      'fight_id', f.id, 'entry_a', f.entry_a, 'entry_b', f.entry_b,
      'status', public.challenge_fight_status(f),
      'a_response', f.a_response, 'b_response', f.b_response,
      'bout_order', f.bout_order, 'start_time', f.start_time, 'billing', f.billing,
      'pullout_reason', f.pullout_reason, 'pullout_late', f.pullout_late,
      'created_by', uc.full_name, 'sent_by', us.full_name, 'updated_by', uu.full_name,
      'sent_at', f.sent_at, 'updated_at', f.updated_at)
    order by f.bout_order nulls last, f.created_at), '[]'::jsonb)
    into v_fights
    from public.challenge_fights f
    left join public.users uc on uc.id = f.created_by
    left join public.users us on us.id = f.sent_by
    left join public.users uu on uu.id = f.updated_by
   where f.event_id = p_event and f.state <> 'cancelled';

  return jsonb_build_object(
    'event', jsonb_build_object('id', v_ev.id, 'title', v_ev.title, 'date', v_ev."date",
                                'signups_close_on', v_ev.signups_close_on, 'pullouts_close_on', v_ev.pullouts_close_on,
                                'unit_ids', v_ev.unit_ids),
    'entries', v_entries,
    'fights', v_fights);
end $$;

-- RPC: suggestions. Everyone free in the same group, closest first. No cutoff.
create or replace function public.challenge_suggest(p_entry uuid)
returns table(entry_id uuid, name text, gym text, belt text, degree integer, prog text,
              age integer, weight_kg integer, height_cm integer, distance numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare me record;
begin
  perform public._challenge_require_staff();
  select * into me from public.challenge_entry_profile(p_entry);
  if me.entry_id is null then return; end if;
  return query
    select e.id, coalesce(nullif(btrim(s.full_name),''), btrim(e.guest_name)),
           p.gym, p.belt, p.degree, p.prog, p.age, p.weight_kg, p.height_cm,
           public.challenge_distance(p_entry, e.id)
      from public.challenge_entries e
      left join public.students s on s.id = e.student_id
      cross join lateral public.challenge_entry_profile(e.id) p
     where e.event_id = me.event_id and e.id <> p_entry and e.withdrawn_at is null
       and p.prog = me.prog
       and not exists (select 1 from public.challenge_fights f
                        where (f.entry_a = e.id or f.entry_b = e.id) and public.challenge_fight_is_live(f))
     order by 10, 2;
end $$;

-- RPC: add a student who signed up in person (any time). Given details go to the profile.
create or replace function public.challenge_add_student(
  p_event uuid, p_student uuid, p_weight_kg integer default null, p_height_cm integer default null, p_dob date default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_ev public.events%rowtype; v_s public.students%rowtype; v_id uuid;
begin
  perform public._challenge_require_staff();
  select * into v_ev from public.events where id = p_event and type = 'challenge_day';
  if not found then raise exception 'This is not a Challenge Day event'; end if;
  select * into v_s from public.students where id = p_student;
  if not found then raise exception 'Student not found'; end if;
  if v_s.unit_id is null or not (v_s.unit_id = any(v_ev.unit_ids)) then
    raise exception 'This student is not at one of this Challenge Day''s gyms';
  end if;

  update public.students
     set weight_kg = coalesce(p_weight_kg, weight_kg),
         height_cm = coalesce(p_height_cm, height_cm),
         date_of_birth = coalesce(date_of_birth, p_dob)
   where id = p_student;

  insert into public.challenge_entries (event_id, student_id, weight_kg, height_cm, created_via, created_by)
  values (p_event, p_student, coalesce(p_weight_kg, v_s.weight_kg), coalesce(p_height_cm, v_s.height_cm), 'staff', auth.uid())
  on conflict (event_id, student_id) where student_id is not null
  do update set weight_kg = coalesce(excluded.weight_kg, public.challenge_entries.weight_kg),
                height_cm = coalesce(excluded.height_cm, public.challenge_entries.height_cm),
                withdrawn_at = null, withdrawn_by = null, withdraw_reason = null
  returning id into v_id;
  return v_id;
end $$;

-- RPC: add a guest fighter from another gym
create or replace function public.challenge_add_guest(
  p_event uuid, p_name text, p_gym text, p_belt text, p_prog text,
  p_degree integer default 0, p_age integer default null, p_weight_kg integer default null, p_height_cm integer default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform public._challenge_require_staff();
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_degree, guest_prog,
                                        guest_age, weight_kg, height_cm, created_via, created_by)
  values (p_event, btrim(p_name), btrim(p_gym), lower(btrim(p_belt)), coalesce(p_degree, 0), p_prog,
          p_age, p_weight_kg, p_height_cm, 'staff', auth.uid())
  returning id into v_id;
  return v_id;
end $$;

-- RPC: correct weight or height. For students it also goes to the profile.
create or replace function public.challenge_update_entry(p_entry uuid, p_weight_kg integer, p_height_cm integer default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_student uuid;
begin
  perform public._challenge_require_staff();
  update public.challenge_entries
     set weight_kg = p_weight_kg, height_cm = coalesce(p_height_cm, height_cm)
   where id = p_entry
  returning student_id into v_student;
  if not found then raise exception 'Entry not found'; end if;
  if v_student is not null then
    update public.students
       set weight_kg = p_weight_kg, height_cm = coalesce(p_height_cm, height_cm)
     where id = v_student;
  end if;
end $$;

-- RPC: create a fight as a Draft (only staff see it), at the end of the order
create or replace function public.challenge_create_fight(p_event uuid, p_entry_a uuid, p_entry_b uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform public._challenge_require_staff();
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, bout_order, created_by, updated_by)
  values (p_event, p_entry_a, p_entry_b, 'draft',
          coalesce((select max(bout_order) from public.challenge_fights where event_id = p_event and state <> 'cancelled'), 0) + 1,
          auth.uid(), auth.uid())
  returning id into v_id;
  return v_id;
end $$;

-- RPC: send Drafts to the fighters (all, or the given ones). Each side gets "you have an opponent".
create or replace function public.challenge_send_fights(p_event uuid, p_fights uuid[] default null)
returns integer language plpgsql security definer set search_path = public as $$
declare f public.challenge_fights%rowtype; n integer := 0; pa record; pb record;
begin
  perform public._challenge_require_staff();
  for f in
    select * from public.challenge_fights
     where event_id = p_event and state = 'draft' and (p_fights is null or id = any(p_fights))
     order by bout_order nulls last
     for update
  loop
    update public.challenge_fights
       set state = 'sent', sent_at = now(), sent_by = auth.uid(), updated_by = auth.uid()
     where id = f.id;
    select * into pa from public.challenge_entry_profile(f.entry_a);
    select * into pb from public.challenge_entry_profile(f.entry_b);
    perform public._challenge_notify_fighter(f.entry_a, 'challenge_opponent_found', f.id,
      'Challenge Day: you have an opponent', '{name} has a Challenge Day opponent',
      'vs ' || public._challenge_display_name(f.entry_b) || coalesce(' from ' || pb.gym, '') || '. Confirm in the app.');
    perform public._challenge_notify_fighter(f.entry_b, 'challenge_opponent_found', f.id,
      'Challenge Day: you have an opponent', '{name} has a Challenge Day opponent',
      'vs ' || public._challenge_display_name(f.entry_a) || coalesce(' from ' || pa.gym, '') || '. Confirm in the app.');
    n := n + 1;
  end loop;
  return n;
end $$;

-- RPC: confirm on behalf of someone without the app, or a guest
create or replace function public.challenge_confirm_for(p_fight uuid, p_entry uuid)
returns text language plpgsql security definer set search_path = public as $$
declare f public.challenge_fights%rowtype;
begin
  perform public._challenge_require_staff();
  select * into f from public.challenge_fights where id = p_fight for update;
  if not found or p_entry not in (f.entry_a, f.entry_b) then raise exception 'Fight not found'; end if;
  if f.state <> 'sent' or not public.challenge_fight_is_live(f) then raise exception 'This fight is not waiting for confirmation'; end if;
  if f.entry_a = p_entry then
    update public.challenge_fights set a_response = 'confirmed', a_responded_at = now(), a_responded_by = auth.uid(), updated_by = auth.uid() where id = p_fight;
  else
    update public.challenge_fights set b_response = 'confirmed', b_responded_at = now(), b_responded_by = auth.uid(), updated_by = auth.uid() where id = p_fight;
  end if;
  perform public._challenge_after_confirm(p_fight);
  select * into f from public.challenge_fights where id = p_fight;
  return public.challenge_fight_status(f);
end $$;

-- RPC: time and billing. One main and one co-main per event.
create or replace function public.challenge_update_fight(p_fight uuid, p_start_time time, p_billing text)
returns void language plpgsql security definer set search_path = public as $$
declare v_event uuid;
begin
  perform public._challenge_require_staff();
  select event_id into v_event from public.challenge_fights where id = p_fight;
  if v_event is null then raise exception 'Fight not found'; end if;
  if p_billing in ('main', 'co_main') then
    update public.challenge_fights set billing = 'regular', updated_by = auth.uid()
     where event_id = v_event and billing = p_billing and id <> p_fight;
  end if;
  update public.challenge_fights
     set start_time = p_start_time, billing = coalesce(p_billing, 'regular'), updated_by = auth.uid()
   where id = p_fight;
end $$;

-- RPC: save the order after a drag
create or replace function public.challenge_reorder(p_event uuid, p_fights uuid[])
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public._challenge_require_staff();
  update public.challenge_fights f
     set bout_order = u.ord, updated_by = auth.uid()
    from unnest(p_fights) with ordinality as u(id, ord)
   where f.id = u.id and f.event_id = p_event;
end $$;

-- RPC: remove a fight. If it was already sent, both fighters hear a coach is finding someone new.
create or replace function public.challenge_remove_fight(p_fight uuid)
returns void language plpgsql security definer set search_path = public as $$
declare f public.challenge_fights%rowtype;
begin
  perform public._challenge_require_staff();
  select * into f from public.challenge_fights where id = p_fight for update;
  if not found then raise exception 'Fight not found'; end if;
  if f.state = 'sent' and public.challenge_fight_is_live(f) then
    perform public._challenge_notify_fighter(f.entry_a, 'challenge_looking_again', f.id,
      'Your Challenge Day fight changed', '{name}''s Challenge Day fight changed', 'A coach is finding you someone new.');
    perform public._challenge_notify_fighter(f.entry_b, 'challenge_looking_again', f.id,
      'Your Challenge Day fight changed', '{name}''s Challenge Day fight changed', 'A coach is finding you someone new.');
  end if;
  update public.challenge_fights set state = 'cancelled', updated_by = auth.uid() where id = p_fight;
end $$;

-- RPC: record a pull out someone told a coach in person
create or replace function public.challenge_staff_pull_out(p_entry uuid, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public._challenge_require_staff();
  perform public._challenge_pull_out(p_entry, p_reason, auth.uid());
end $$;

revoke execute on function public._challenge_require_staff() from public, anon, authenticated;

revoke execute on function public.challenge_board(uuid)                                                    from public, anon;
revoke execute on function public.challenge_suggest(uuid)                                                  from public, anon;
revoke execute on function public.challenge_add_student(uuid, uuid, integer, integer, date)                from public, anon;
revoke execute on function public.challenge_add_guest(uuid, text, text, text, text, integer, integer, integer, integer) from public, anon;
revoke execute on function public.challenge_update_entry(uuid, integer, integer)                           from public, anon;
revoke execute on function public.challenge_create_fight(uuid, uuid, uuid)                                 from public, anon;
revoke execute on function public.challenge_send_fights(uuid, uuid[])                                      from public, anon;
revoke execute on function public.challenge_confirm_for(uuid, uuid)                                        from public, anon;
revoke execute on function public.challenge_update_fight(uuid, time, text)                                 from public, anon;
revoke execute on function public.challenge_reorder(uuid, uuid[])                                          from public, anon;
revoke execute on function public.challenge_remove_fight(uuid)                                             from public, anon;
revoke execute on function public.challenge_staff_pull_out(uuid, text)                                     from public, anon;

grant execute on function public.challenge_board(uuid)                                                     to authenticated;
grant execute on function public.challenge_suggest(uuid)                                                   to authenticated;
grant execute on function public.challenge_add_student(uuid, uuid, integer, integer, date)                 to authenticated;
grant execute on function public.challenge_add_guest(uuid, text, text, text, text, integer, integer, integer, integer) to authenticated;
grant execute on function public.challenge_update_entry(uuid, integer, integer)                            to authenticated;
grant execute on function public.challenge_create_fight(uuid, uuid, uuid)                                  to authenticated;
grant execute on function public.challenge_send_fights(uuid, uuid[])                                       to authenticated;
grant execute on function public.challenge_confirm_for(uuid, uuid)                                         to authenticated;
grant execute on function public.challenge_update_fight(uuid, time, text)                                  to authenticated;
grant execute on function public.challenge_reorder(uuid, uuid[])                                           to authenticated;
grant execute on function public.challenge_remove_fight(uuid)                                              to authenticated;
grant execute on function public.challenge_staff_pull_out(uuid, text)                                      to authenticated;

commit;
