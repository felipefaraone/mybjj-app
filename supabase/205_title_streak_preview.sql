-- 205_title_streak_preview.sql: READ ONLY. Run after 205:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/205_title_streak_preview.sql
-- Every 1st place of every closed month of a Monthly race (drafts excluded, as
-- competition_month_titles), per gym and audience, with the run 205 computes
-- (_month_title_streak via _month_title_rows) and whether it is the race's latest close.
-- Places 2-3 are left out (their streak is always null). Hidden members are listed
-- (this is the raw source; the app and the TV hide them).

begin read only;

select x.name                           as competition,
       x.status                         as competition_status,
       coalesce(u.name, t.unit_id::text) as gym,
       t.audience,
       to_char(t.period_from, 'YYYY-MM') as month,
       t.display_name,
       t.points,
       t.streak,
       t.is_latest,
       t.leaderboard_hidden             as hidden
  from public.competition_month_closes m
  join public.competitions x on x.id = m.competition_id and x.kind = 'monthly' and x.status <> 'draft'
 cross join lateral public._month_title_rows(m.competition_id, m.period_from) t
  left join public.units u on u.id = t.unit_id
 where t.place = 1
 order by x.name, gym, t.audience, t.period_from, t.display_name;

rollback;
