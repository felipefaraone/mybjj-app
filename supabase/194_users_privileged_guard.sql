-- 194_users_privileged_guard.sql
--
-- SECURITY FIX. users_update_self (02_rls.sql:95) lets a signed-in user update
-- their own public.users row with no column limit, and `authenticated` holds
-- UPDATE on role, status, unit_id and active_unit_id. is_staff() is
-- current_role() = 'instructor' (32), so any member could PATCH their own row to
-- role = 'instructor' and read every student, or write active_unit_id directly
-- and skip set_active_unit's checks. users_insert_self has the same shape for
-- INSERT.
--
-- Fix: a BEFORE INSERT OR UPDATE trigger on public.users. Nothing else changes:
-- no policy, grant or other function is touched.
--
--   UPDATE  a direct caller (current_user = authenticated / anon) who is not an
--           owner (is_admin()) may not change id, email, role, status, unit_id
--           or active_unit_id. Everything else (first_name, last_name,
--           full_name, phone, photo_url, notification_preferences,
--           welcome_dismissed, has_password) is unchanged. Setting a guarded
--           column to its current value is allowed (IS DISTINCT FROM).
--   INSERT  a direct caller who is not an owner may not insert at all. Every
--           row in public.users is created by claim_profile() (SECURITY
--           DEFINER). No auth.users trigger, Edge Function or app path inserts
--           into public.users as `authenticated`.
--
-- The function is SECURITY INVOKER on purpose: current_user is then the caller's
-- role. Inside a SECURITY DEFINER function (claim_profile, set_active_unit,
-- admin_change_user_email, edit_staff_admin, _publish_person_photo, the
-- full_name sync triggers) current_user is the function owner, and Edge
-- Functions run as service_role, so all of those pass untouched. Owners keep
-- full rights.
--
-- Rollback: 194_users_privileged_guard_rollback.sql
-- Verify:   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/194_users_privileged_guard_verify.sql

begin;

-- preflight -------------------------------------------------------------------
do $$
declare c text;
begin
  foreach c in array array['id', 'email', 'role', 'status', 'unit_id', 'active_unit_id'] loop
    if not exists (select 1 from information_schema.columns
                    where table_schema = 'public' and table_name = 'users' and column_name = c) then
      raise exception '194 preflight: public.users.% is missing', c;
    end if;
  end loop;
  if to_regprocedure('public.is_admin()') is null then
    raise exception '194 preflight: public.is_admin() is missing';
  end if;
end $$;

-- the guard -------------------------------------------------------------------
create or replace function public._users_guard_privileged()
returns trigger
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_changed text[] := '{}';
begin
  -- Definer functions (current_user = their owner), service_role, postgres: pass.
  if current_user not in ('authenticated', 'anon') then
    return new;
  end if;
  -- Owners keep full rights.
  if public.is_admin() then
    return new;
  end if;

  if tg_op = 'INSERT' then
    raise exception 'public.users: direct insert is not allowed; the profile is created by claim_profile()'
      using errcode = '42501';
  end if;

  if new.id             is distinct from old.id             then v_changed := array_append(v_changed, 'id'); end if;
  if new.email          is distinct from old.email          then v_changed := array_append(v_changed, 'email'); end if;
  if new.role           is distinct from old.role           then v_changed := array_append(v_changed, 'role'); end if;
  if new.status         is distinct from old.status         then v_changed := array_append(v_changed, 'status'); end if;
  if new.unit_id        is distinct from old.unit_id        then v_changed := array_append(v_changed, 'unit_id'); end if;
  if new.active_unit_id is distinct from old.active_unit_id then v_changed := array_append(v_changed, 'active_unit_id'); end if;

  if cardinality(v_changed) > 0 then
    raise exception 'public.users: % can only be changed by an owner (use set_active_unit to switch gym)',
                    array_to_string(v_changed, ', ')
      using errcode = '42501';
  end if;
  return new;
end
$$;

comment on function public._users_guard_privileged() is
  '194: blocks non-owner direct changes to users.id/email/role/status/unit_id/active_unit_id and direct inserts. Invoker on purpose; definer RPCs and service_role pass.';

-- A trigger function cannot be called as an RPC; revoke anyway so it never shows
-- up as callable. Firing a trigger does not check EXECUTE.
revoke execute on function public._users_guard_privileged() from public, anon, authenticated;

drop trigger if exists trg_users_guard_privileged on public.users;
create trigger trg_users_guard_privileged
  before insert or update on public.users
  for each row execute function public._users_guard_privileged();

-- postflight ------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_trigger
                  where tgrelid = 'public.users'::regclass
                    and tgname = 'trg_users_guard_privileged'
                    and tgenabled = 'O') then
    raise exception '194 postflight: trg_users_guard_privileged is missing or disabled';
  end if;
  if (select prosecdef from pg_proc where oid = 'public._users_guard_privileged()'::regprocedure) then
    raise exception '194 postflight: _users_guard_privileged must be SECURITY INVOKER';
  end if;
  raise notice '194 applied: trg_users_guard_privileged on public.users';
end $$;

commit;
