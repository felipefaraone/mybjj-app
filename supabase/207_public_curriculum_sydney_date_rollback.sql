-- 207_public_curriculum_sydney_date_rollback.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/207_public_curriculum_sydney_date_rollback.sql
-- Puts public_curriculum back to 78's definition (CURRENT_DATE, the UTC date: the old bug comes
-- back) and drops public._cycle_week_for_date. Grants on the view are kept (CREATE OR REPLACE
-- keeps them; checked). One transaction.

begin;
set local search_path = public, pg_catalog;

create temp table pre207r on commit drop as
  select c.relacl::text as acl from pg_class c where c.oid = 'public.public_curriculum'::regclass;

create or replace view public.public_curriculum as
 SELECT pw.unit_id,
    u.name AS unit_name,
    pw.week_index,
    pw.week_start,
    pw.theme,
    pw.programs,
    pw.fundamentals,
    pw.mixed,
    pw.advanced,
    pw.kids,
    pw.stand_up,
    pw.ground,
        CASE
            WHEN u.cycle_anchor_date IS NULL THEN NULL::integer
            ELSE (floor((CURRENT_DATE - u.cycle_anchor_date)::numeric / 7.0)::integer % GREATEST(COALESCE(u.cycle_length_weeks, 18), 1) + GREATEST(COALESCE(u.cycle_length_weeks, 18), 1)) % GREATEST(COALESCE(u.cycle_length_weeks, 18), 1) + 1
        END AS cycle_week,
        CASE
            WHEN u.cycle_anchor_date IS NULL THEN false
            ELSE pw.week_index = ((floor((CURRENT_DATE - u.cycle_anchor_date)::numeric / 7.0)::integer % GREATEST(COALESCE(u.cycle_length_weeks, 18), 1) + GREATEST(COALESCE(u.cycle_length_weeks, 18), 1)) % GREATEST(COALESCE(u.cycle_length_weeks, 18), 1) + 1)
        END AS is_current_week
   FROM programme_weeks pw
     JOIN units u ON u.id = pw.unit_id
  ORDER BY pw.week_index;

drop function if exists public._cycle_week_for_date(date, integer, date);

do $$
begin
  if (select c.relacl::text from pg_class c where c.oid = 'public.public_curriculum'::regclass)
     is distinct from (select acl from pre207r) then
    raise exception '207 rollback: public_curriculum grants changed';
  end if;
  if to_regprocedure('public._cycle_week_for_date(date, integer, date)') is not null
     or pg_get_viewdef('public.public_curriculum'::regclass) !~* 'current_date' then
    raise exception '207 rollback: not back to 78';
  end if;
  raise notice '207 rolled back';
end $$;

commit;
