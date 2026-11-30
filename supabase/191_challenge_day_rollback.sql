-- 191_challenge_day ROLLBACK. Undoes everything 191 created, in reverse order.
-- Preflight: refuses while Challenge Day data exists (events of type 'challenge_day',
-- challenge notifications or challenge emails), so nothing real is lost silently.
begin;

do $$
begin
  if exists (select 1 from public.events where type = 'challenge_day') then
    raise exception '191 rollback: Challenge Day events exist; remove them first';
  end if;
  if exists (select 1 from public.notifications
              where type like 'challenge\_%' or related_entity_type = 'challenge_fight') then
    raise exception '191 rollback: Challenge Day notifications exist; remove them first';
  end if;
  if exists (select 1 from public.email_sends where kind = 'challenge') then
    raise exception '191 rollback: Challenge Day email_sends rows exist; remove them first';
  end if;
end $$;

-- Block 5: staff RPCs
drop function if exists public.challenge_staff_pull_out(uuid, text);
drop function if exists public.challenge_remove_fight(uuid);
drop function if exists public.challenge_reorder(uuid, uuid[]);
drop function if exists public.challenge_update_fight(uuid, time, text);
drop function if exists public.challenge_confirm_for(uuid, uuid);
drop function if exists public.challenge_send_fights(uuid, uuid[]);
drop function if exists public.challenge_create_fight(uuid, uuid, uuid);
drop function if exists public.challenge_update_entry(uuid, integer, integer);
drop function if exists public.challenge_add_guest(uuid, text, text, text, text, integer, integer, integer, integer);
drop function if exists public.challenge_add_student(uuid, uuid, integer, integer, date);
drop function if exists public.challenge_suggest(uuid);
drop function if exists public.challenge_board(uuid);
drop function if exists public._challenge_require_staff();

-- Block 4: member RPCs + helpers
drop function if exists public.challenge_fight_card(uuid);
drop function if exists public.challenge_unmatched(uuid);
drop function if exists public.challenge_my_status(uuid);
drop function if exists public.challenge_respond(uuid, uuid, text, text);
drop function if exists public.challenge_withdraw(uuid, text);
drop function if exists public.challenge_sign_up(uuid, uuid, integer, integer, date);
drop function if exists public._challenge_pull_out(uuid, text, uuid);
drop function if exists public._challenge_after_confirm(uuid);
drop function if exists public._challenge_notify_staff(uuid, text, uuid, text, text);
drop function if exists public._challenge_notify_fighter(uuid, text, uuid, text, text, text);
drop function if exists public._challenge_display_name(uuid);
drop function if exists public._challenge_actable_students();

-- Block 3: kinds back to the pre-191 values, Competing lock off
drop trigger if exists trg_events_challenge_competing_lock on public.events;
drop function if exists public._events_challenge_competing_lock();

alter table public.email_sends drop constraint email_sends_kind_check;
alter table public.email_sends add constraint email_sends_kind_check
  check (kind = any (array['monthly_recap','mia','trial']::text[]));

alter table public.notifications drop constraint notifications_related_entity_type_check;
alter table public.notifications add constraint notifications_related_entity_type_check check (related_entity_type = any (array[
  'photo_approval','feedback','promotion','admin_message','guardianship',
  'competition_award','trial_referral','competition_result'
]::text[]));

alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type = any (array[
  'photo_approved','photo_rejected','feedback_received','promotion','admin_message',
  'guardian_request','competition_points','competition_result'
]::text[]));

-- Block 2: source functions + triggers (tables dropped below take their triggers)
drop trigger if exists trg_challenge_fight_guard on public.challenge_fights;
drop trigger if exists trg_challenge_entry_guard on public.challenge_entries;
drop function if exists public._challenge_fight_guard();
drop function if exists public._challenge_entry_guard();
drop function if exists public.challenge_distance(uuid, uuid);
drop function if exists public.challenge_entry_status(uuid);

-- Block 1: tables and event columns (the row-type functions go with the table)
drop function if exists public.challenge_fight_is_live(public.challenge_fights);
drop function if exists public.challenge_fight_status(public.challenge_fights);
drop table if exists public.challenge_fights;
drop function if exists public.challenge_entry_profile(uuid);
drop table if exists public.challenge_entries;
drop function if exists public.challenge_belt_rank(text, text);
alter table public.events drop constraint if exists events_challenge_deadlines_chk;
alter table public.events drop column if exists pullouts_close_on, drop column if exists signups_close_on;

commit;
