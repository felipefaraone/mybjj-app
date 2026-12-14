-- 208_attendance_report_rollback.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/208_attendance_report_rollback.sql
-- Drops what 208 created: the five functions and public.report_viewers (with its grants).
-- Nothing else: no existing object is touched. One transaction.

begin;

drop function if exists public.report_attendance(date, date);
drop function if exists public.report_access_set(uuid, boolean);
drop function if exists public.report_access_list();
drop function if exists public.report_can_view();
drop function if exists public._who_taught(uuid, date);
drop table if exists public.report_viewers;

do $$
begin
  if to_regprocedure('public.report_attendance(date, date)') is not null
     or to_regprocedure('public.report_access_set(uuid, boolean)') is not null
     or to_regprocedure('public.report_access_list()') is not null
     or to_regprocedure('public.report_can_view()') is not null
     or to_regprocedure('public._who_taught(uuid, date)') is not null
     or to_regclass('public.report_viewers') is not null then
    raise exception '208 rollback: an object is still there';
  end if;
  raise notice '208 rolled back';
end $$;

commit;
