-- 196_students_select_drop_peer_rollback.sql
--
-- Restores the state between 195 and 196:
--   students.students_select with the 2026-12-02 snapshot text (adult-peer
--     branch included), same name, cmd (SELECT), roles ({public}), PERMISSIVE;
--   _student_scope and _visible_adults with their 195 bodies, copied verbatim
--     from supabase/195_peer_scope_helpers.sql (:127-155 and :186-209): the
--     peer branch without the approval requirement.
-- Nothing else (member_peers, _my_student_ids, get_class_history and the four
-- 195 policies are untouched by 196 and stay as they are).
-- Frontend: Phase B (v663) works with either students_select, so no app change
-- is needed to roll back.
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/196_students_select_drop_peer_rollback.sql

begin;

drop policy if exists students_select on public.students;
create policy students_select on public.students
  as permissive for select to public
  using ((is_admin() OR (is_staff() AND (unit_id = current_unit())) OR (user_id = auth.uid()) OR (parent_user_id = auth.uid()) OR ((unit_id = current_unit()) AND (prog = 'adult'::text) AND is_adult_peer_here()) OR (id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[]))));

-- 195 bodies, verbatim ------------------------------------------------------------
create or replace function public._student_scope(p_student_id uuid)
returns table (unit_id uuid, prog text, active boolean, is_mine boolean)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  -- The WHERE below is students_select (snapshot 2026-12-02) applied to s,
  -- branch for branch. Keep it as is in Phase C: dropping the peer branch from
  -- the policy must not change what the four policies built on this see.
  select s.unit_id,
         s.prog,
         s.active,
         coalesce(s.user_id = auth.uid() or s.parent_user_id = auth.uid(), false) as is_mine
    from public.students s
   where s.id = p_student_id
     and (    public.is_admin()
           or (public.is_staff() and (s.unit_id = public.current_unit()))
           or (s.user_id = auth.uid())
           or (s.parent_user_id = auth.uid())
           or ((s.unit_id = public.current_unit()) and (s.prog = 'adult'::text) and public.is_adult_peer_here())
           or (s.id = any ((select public.guardian_student_ids())::uuid[])) )
$$;

comment on function public._student_scope(uuid) is
  '195: one row (unit_id, prog, active, is_mine) when the caller can see this student under the 2026-12-02 students_select predicate (peer branch included); none otherwise. Used by attendance_select, promotions_select_adult_peer, wall_reactions_select, wall_reactions_select_member and get_class_history.';

revoke all on function public._student_scope(uuid) from public, anon;
grant execute on function public._student_scope(uuid) to authenticated;

create or replace function public._visible_adults(p_all_units boolean)
returns table (id uuid, active boolean)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select s.id, s.active
    from public.students s
   where s.prog = 'adult'::text
     and (p_all_units or s.unit_id = (select public.current_unit()))
     and (    (select public.is_admin())
           or ((select public.is_staff()) and (s.unit_id = (select public.current_unit())))
           or (s.user_id = auth.uid())
           or (s.parent_user_id = auth.uid())
           or ((s.unit_id = (select public.current_unit())) and (s.prog = 'adult'::text) and (select public.is_adult_peer_here()))
           or (s.id = any ((select public.guardian_student_ids())::uuid[])) )
$$;

comment on function public._visible_adults(boolean) is
  '195: adults the caller can see under the 2026-12-02 students_select predicate (peer branch included), with active; false = current unit only, true = every unit. Policies use it as IN (select ...).';

revoke all on function public._visible_adults(boolean) from public, anon;
grant execute on function public._visible_adults(boolean) to authenticated;

do $$
declare
  v_norm text;
  v_snap constant text :=
    '(is_admin() OR (is_staff() AND (unit_id = current_unit())) OR (user_id = auth.uid()) OR (parent_user_id = auth.uid()) OR ((unit_id = current_unit()) AND (prog = ''adult''::text) AND is_adult_peer_here()) OR (id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[])))';
begin
  select regexp_replace(qual, '\s+', ' ', 'g') into v_norm from pg_policies
   where schemaname = 'public' and tablename = 'students' and policyname = 'students_select'
     and cmd = 'SELECT' and permissive = 'PERMISSIVE' and roles::text = '{public}';
  if v_norm is distinct from regexp_replace(v_snap, '\s+', ' ', 'g') then
    raise exception '196 rollback: students_select is not the snapshot text: %', v_norm;
  end if;
  if pg_get_functiondef('public._student_scope(uuid)'::regprocedure) like '%current_status()%'
     or pg_get_functiondef('public._visible_adults(boolean)'::regprocedure) like '%current_status()%' then
    raise exception '196 rollback: a helper still carries the 196 approval gate';
  end if;
  if not (select bool_and(prosecdef and 'search_path=public, pg_temp' = any (proconfig)) from pg_proc
           where oid in ('public._student_scope(uuid)'::regprocedure, 'public._visible_adults(boolean)'::regprocedure))
     or has_function_privilege('anon', 'public._student_scope(uuid)', 'execute')
     or has_function_privilege('anon', 'public._visible_adults(boolean)', 'execute')
     or not has_function_privilege('authenticated', 'public._student_scope(uuid)', 'execute')
     or not has_function_privilege('authenticated', 'public._visible_adults(boolean)', 'execute') then
    raise exception '196 rollback: helper definer / search_path / grants not as in 195';
  end if;
  raise notice '196 rolled back: students_select = snapshot, helpers = 195 bodies';
end $$;

commit;
