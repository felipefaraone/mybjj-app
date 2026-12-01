-- 194_users_privileged_guard_rollback.sql
-- Removes the trigger and its function. Nothing else.
-- WARNING: this reopens the hole 194 closes (a member can set their own role).

begin;
drop trigger if exists trg_users_guard_privileged on public.users;
drop function if exists public._users_guard_privileged();
commit;
