-- 197_challenge_members_rollback.sql
-- Undo 197. ORDER: first redeploy the previous trial-emails (the 197 version calls
-- challenge_email_candidates; without it, it still sends trial emails and reports the
-- challenge read as failed), and ship an app build without "Tell members".
-- Removes every challenge_open notification (the CHECK cannot go back while they exist)
-- and the events.challenge_announced_at column. email_sends 'challenge' rows stay
-- (191's kind; they are history).

begin;

drop function if exists public.challenge_email_candidates(timestamptz);
drop function if exists public.challenge_announce(uuid);

delete from public.notifications where type = 'challenge_open' or related_entity_type = 'event';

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

alter table public.events drop column if exists challenge_announced_at;

commit;
