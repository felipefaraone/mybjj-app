-- 206_staff_belt_sync_rollback.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/206_staff_belt_sync_rollback.sql
-- Removes the six 206 triggers and four 206 functions. Nothing else existed before 206, so
-- nothing is restored. Data is NOT reverted: staff belts set by the backfill or by the sync
-- stay as they are (each change is in audit_log, table_name 'staff', old_data / new_data),
-- and the staff audit rows already written stay. One transaction, checked at the end.

begin;

drop trigger if exists trg_staff_belt_from_student   on public.staff;
drop trigger if exists trg_audit_staff               on public.staff;
drop trigger if exists trg_students_own_belt_guard   on public.students;
drop trigger if exists trg_student_belt_to_staff     on public.students;
drop trigger if exists trg_student_belt_to_staff_ins on public.students;
drop trigger if exists trg_student_belt_to_staff_del on public.students;

drop function if exists public.trg_staff_belt_from_student_fn();
drop function if exists public.trg_student_belt_to_staff_fn();
drop function if exists public.trg_students_own_belt_guard_fn();
drop function if exists public._staff_belt_source(uuid);

do $$
begin
  if exists (select 1 from pg_trigger
              where tgrelid in ('public.students'::regclass, 'public.staff'::regclass)
                and tgname in ('trg_staff_belt_from_student', 'trg_audit_staff', 'trg_students_own_belt_guard',
                               'trg_student_belt_to_staff', 'trg_student_belt_to_staff_ins',
                               'trg_student_belt_to_staff_del')) then
    raise exception '206 rollback: a 206 trigger is still there';
  end if;
  if exists (select 1 from pg_proc
              where pronamespace = 'public'::regnamespace
                and proname in ('_staff_belt_source', 'trg_staff_belt_from_student_fn',
                                'trg_student_belt_to_staff_fn', 'trg_students_own_belt_guard_fn')) then
    raise exception '206 rollback: a 206 function is still there';
  end if;
  raise notice '206 rolled back';
end $$;

commit;
