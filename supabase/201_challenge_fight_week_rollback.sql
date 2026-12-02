-- 201_challenge_fight_week_rollback.sql
-- Undo 201. The app build that shows Fight week notifications keeps working without it
-- (no new ones arrive; old ones are deleted here because 199's type list refuses them).
--   * the cron job, the function, the column
--   * notifications of type challenge_fight_week, then 199's type list back

begin;

do $$
begin
  if to_regnamespace('cron') is not null
     and exists (select 1 from cron.job where jobname = 'challenge-fight-week') then
    perform cron.unschedule('challenge-fight-week');
  end if;
end $$;

drop function if exists public.challenge_fight_week_notify(timestamptz);
alter table public.challenge_entries drop column if exists fight_week_notified_at;

delete from public.notifications where type = 'challenge_fight_week';
alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type = any (array[
  'photo_approved','photo_rejected','feedback_received','promotion','admin_message',
  'guardian_request','competition_points','competition_result',
  'challenge_opponent_found','challenge_looking_again','challenge_fight_confirmed','challenge_pull_out',
  'challenge_open',
  'challenge_result'                                                      -- 199
]::text[]));

do $$
begin
  if to_regprocedure('public.challenge_fight_week_notify(timestamptz)') is not null
     or exists (select 1 from information_schema.columns where table_schema = 'public'
                  and table_name = 'challenge_entries' and column_name = 'fight_week_notified_at')
     or (to_regnamespace('cron') is not null and exists (select 1 from cron.job where jobname = 'challenge-fight-week'))
     or pg_get_constraintdef((select oid from pg_constraint where conname = 'notifications_type_check'
                                and conrelid = 'public.notifications'::regclass)) like '%challenge_fight_week%' then
    raise exception '201 rollback: something is left';
  end if;
  raise notice '201 rolled back';
end $$;

commit;
