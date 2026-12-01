-- 196_students_select_drop_peer.sql
--
-- Privacy, option (b), PHASE C. Prerequisites in production:
--   195 applied (a7883a6): _student_scope, _my_student_ids, _visible_adults,
--       member_peers, the four policies rewritten onto them, get_class_history
--       definer with a _student_scope gate.
--   Phase B live (v663, a0d7c65): non-staff sessions keep only their own rows
--       from the students select and take other adults from member_peers().
--
-- What this does
--   1. students.students_select: dropped and recreated with the same name, cmd
--      (SELECT), roles ({public}) and PERMISSIVE, every branch of the
--      2026-12-02 snapshot except the adult-peer branch
--        ((unit_id = current_unit()) AND (prog = 'adult'::text) AND is_adult_peer_here())
--      Caller-constant calls are initplans: (select public.is_admin()),
--      (select public.is_staff()), (select public.current_unit()),
--      (select auth.uid()). The guardian branch keeps its form.
--      After this a non-staff caller selecting students gets only: their own
--      row(s), the students they are parent_user_id of, and their guardianship
--      kids. Other adults come only from member_peers() (public columns).
--   2. Product decision: the adult-peer branch that 195 wrote into
--      _student_scope and _visible_adults now also requires
--      (select public.current_status()) = 'approved'.
--      Every 195 consumer of the peer branch goes through one of these two:
--        attendance_select ("going/present" of peers)  -> _visible_adults(false)
--        promotions_select_adult_peer                   -> _visible_adults(false) (already approval-gated)
--        wall_reactions_select / _select_member         -> _visible_adults(false|true) (already approval-gated)
--        get_class_history gate                         -> _student_scope
--      member_peers() already requires approval and is left as it is. No policy
--      is edited for (2): attendance_select's peer clause is
--      "is_adult_peer_here() AND student_id IN _visible_adults(false)", and the
--      peer rows of that set now require approval inside the helper.
--      Effect: a NON-approved (pending) user who has an active adult students
--      row loses peers' going/present attendance and peers' class history.
--      Approved users: unchanged.
--   3. Nothing else. Signatures, return types, definer flags, search_path and
--      grants of the helpers are unchanged (CREATE OR REPLACE keeps grants; they
--      are re-asserted anyway).
--
-- Source of truth for the current production text:
--   supabase/snapshots/2026-12-02_fase0_prod.sql (students.students_select)
--
-- NO top-level BEGIN/COMMIT: apply with  psql -1 -v ON_ERROR_STOP=1 -f ...
-- (the equivalence script \ir-includes it inside its own transaction).
--
-- Rollback: 196_students_select_drop_peer_rollback.sql
-- Proof:    196_students_select_drop_peer_equivalence.sql (before),
--           196_students_select_drop_peer_verify.sql (after)

-- preflight -------------------------------------------------------------------
do $$
declare
  f text; r record; v_norm text;
  v_snap constant text :=
    '(is_admin() OR (is_staff() AND (unit_id = current_unit())) OR (user_id = auth.uid()) OR (parent_user_id = auth.uid()) OR ((unit_id = current_unit()) AND (prog = ''adult''::text) AND is_adult_peer_here()) OR (id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[])))';
begin
  foreach f in array array['public.is_admin()', 'public.is_staff()', 'public.current_unit()',
                           'public.is_adult_peer_here()', 'public.guardian_student_ids()',
                           'public.current_status()', 'auth.uid()'] loop
    if to_regprocedure(f) is null then
      raise exception '196 preflight: % is missing', f;
    end if;
  end loop;

  -- the 195 helpers exist and are SECURITY DEFINER
  for r in select x.f, to_regprocedure(x.f) as oid
             from unnest(array['public._student_scope(uuid)', 'public._my_student_ids()',
                               'public._visible_adults(boolean)', 'public.member_peers()',
                               'public.get_class_history(uuid)']) x(f) loop
    if r.oid is null then
      raise exception '196 preflight: 195 helper % is missing (apply 195 first)', r.f;
    end if;
    if not (select prosecdef from pg_proc where oid = r.oid) then
      raise exception '196 preflight: % is not SECURITY DEFINER', r.f;
    end if;
  end loop;
  -- both helpers still carry the peer branch (195 body, or the 196 body on a re-run)
  foreach f in array array['public._student_scope(uuid)', 'public._visible_adults(boolean)'] loop
    if pg_get_functiondef(to_regprocedure(f)) not like '%is_adult_peer_here()%' then
      raise exception '196 preflight: % has no adult-peer branch; not the 195 body', f;
    end if;
  end loop;

  -- students has exactly two SELECT/ALL policies: students_select and students_write
  if (select array_agg(policyname::text order by policyname) from pg_policies
       where schemaname = 'public' and tablename = 'students' and cmd in ('SELECT', 'ALL'))
     is distinct from array['students_select', 'students_write'] then
    raise exception '196 preflight: students SELECT/ALL policies are not exactly students_select + students_write: %',
      (select array_agg(policyname::text || ':' || cmd order by policyname) from pg_policies
        where schemaname = 'public' and tablename = 'students');
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'students'
                   and policyname = 'students_write' and cmd = 'ALL'
                   and regexp_replace(qual, '\s+', ' ', 'g') = '(is_admin() OR (is_staff() AND (unit_id = current_unit())))') then
    raise exception '196 preflight: students_write USING differs from the snapshot';
  end if;
  if exists (select 1 from pg_class where oid = 'public.students'::regclass and relforcerowsecurity) then
    raise exception '196 preflight: students has FORCE ROW LEVEL SECURITY; the definer helpers would not bypass it';
  end if;

  -- students_select matches the snapshot (whitespace normalised), or is already 196
  select regexp_replace(p.qual, '\s+', ' ', 'g') into v_norm
    from pg_policies p
   where p.schemaname = 'public' and p.tablename = 'students' and p.policyname = 'students_select'
     and p.cmd = 'SELECT' and p.permissive = 'PERMISSIVE' and p.roles::text = '{public}';
  if v_norm is null then
    raise exception '196 preflight: students_select (SELECT, PERMISSIVE, {public}) is missing';
  end if;
  if v_norm not like '%is_adult_peer_here%' then
    raise notice '196 preflight: students_select has no peer branch already (re-run)';
  elsif v_norm <> regexp_replace(v_snap, '\s+', ' ', 'g') then
    raise exception '196 preflight: students_select differs from the 2026-12-02 snapshot: %', v_norm;
  end if;
end $$;

-- 1. students_select without the adult-peer branch ------------------------------
-- snapshot: is_admin() OR (is_staff() AND unit_id = current_unit())
--           OR user_id = auth.uid() OR parent_user_id = auth.uid()
--           OR (unit_id = current_unit() AND prog = 'adult' AND is_adult_peer_here())   <- removed
--           OR id = ANY ((SELECT guardian_student_ids())::uuid[])
drop policy if exists students_select on public.students;
create policy students_select on public.students
  as permissive for select to public
  using (
         (select public.is_admin())
      or ((select public.is_staff()) and (unit_id = (select public.current_unit())))
      or (user_id = (select auth.uid()))
      or (parent_user_id = (select auth.uid()))
      or (id = any ((select public.guardian_student_ids())::uuid[]))
  );

-- 2. the peer branch inside the 195 helpers now requires approval ---------------
-- Only change vs 195 in each body: "and (select public.current_status()) = 'approved'"
-- on the peer branch, plus the comment lines.
create or replace function public._student_scope(p_student_id uuid)
returns table (unit_id uuid, prog text, active boolean, is_mine boolean)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  -- The WHERE below is students_select as of the 2026-12-02 snapshot applied to
  -- s, branch for branch, INCLUDING the adult-peer branch that 196 removed from
  -- the policy; since 196 that branch also requires the caller to be approved.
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
           or ((s.unit_id = public.current_unit()) and (s.prog = 'adult'::text) and public.is_adult_peer_here()
               and (select public.current_status()) = 'approved')
           or (s.id = any ((select public.guardian_student_ids())::uuid[])) )
$$;

comment on function public._student_scope(uuid) is
  '195/196: one row (unit_id, prog, active, is_mine) when the caller can see this student under the 2026-12-02 students_select predicate, peer branch included (196: peer branch only for approved callers); none otherwise. Used by get_class_history''s gate.';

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
           or ((s.unit_id = (select public.current_unit())) and (s.prog = 'adult'::text) and (select public.is_adult_peer_here())
               and (select public.current_status()) = 'approved')
           or (s.id = any ((select public.guardian_student_ids())::uuid[])) )
$$;

comment on function public._visible_adults(boolean) is
  '195/196: adults the caller can see under the 2026-12-02 students_select predicate, peer branch included (196: peer branch only for approved callers), with active; false = current unit only, true = every unit. Policies use it as IN (select ...).';

revoke all on function public._visible_adults(boolean) from public, anon;
grant execute on function public._visible_adults(boolean) to authenticated;

-- postflight ------------------------------------------------------------------
do $$
declare r record; v_qual text;
begin
  select qual into v_qual from pg_policies
   where schemaname = 'public' and tablename = 'students' and policyname = 'students_select'
     and cmd = 'SELECT' and permissive = 'PERMISSIVE' and roles::text = '{public}';
  if v_qual is null then
    raise exception '196 postflight: students_select (SELECT, PERMISSIVE, {public}) is missing';
  end if;
  if v_qual like '%is_adult_peer_here%' then
    raise exception '196 postflight: students_select still contains is_adult_peer_here: %', v_qual;
  end if;
  if v_qual not like '%guardian_student_ids%' or v_qual not like '%parent_user_id%' or v_qual not like '%is_staff%' then
    raise exception '196 postflight: students_select lost a branch: %', v_qual;
  end if;
  if (select array_agg(policyname::text order by policyname) from pg_policies
       where schemaname = 'public' and tablename = 'students' and cmd in ('SELECT', 'ALL'))
     is distinct from array['students_select', 'students_write'] then
    raise exception '196 postflight: students SELECT/ALL policies changed';
  end if;

  for r in select p.oid::regprocedure::text as f, p.prosecdef, p.proconfig, pg_get_functiondef(p.oid) as def
             from pg_proc p
            where p.oid in ('public._student_scope(uuid)'::regprocedure, 'public._visible_adults(boolean)'::regprocedure) loop
    if r.def not like '%current_status()%' or r.def not like '%is_adult_peer_here()%' then
      raise exception '196 postflight: % peer branch is not approval-gated', r.f;
    end if;
  end loop;
  for r in select p.oid::regprocedure::text as f, p.prosecdef, p.proconfig
             from pg_proc p
            where p.oid in ('public._student_scope(uuid)'::regprocedure, 'public._my_student_ids()'::regprocedure,
                            'public._visible_adults(boolean)'::regprocedure, 'public.member_peers()'::regprocedure,
                            'public.get_class_history(uuid)'::regprocedure) loop
    if not r.prosecdef then
      raise exception '196 postflight: % must be SECURITY DEFINER', r.f;
    end if;
    if not coalesce('search_path=public, pg_temp' = any (r.proconfig), false) then
      raise exception '196 postflight: % search_path not pinned to public, pg_temp: %', r.f, r.proconfig;
    end if;
  end loop;
  for r in select x.f from unnest(array['public._student_scope(uuid)', 'public._my_student_ids()',
                                        'public._visible_adults(boolean)', 'public.member_peers()']) x(f) loop
    if has_function_privilege('anon', r.f, 'execute') then
      raise exception '196 postflight: anon can execute %', r.f;
    end if;
    if not has_function_privilege('authenticated', r.f, 'execute') then
      raise exception '196 postflight: authenticated cannot execute %', r.f;
    end if;
    if exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                where p.oid = to_regprocedure(r.f) and a.grantee = 0 and a.privilege_type = 'EXECUTE') then
      raise exception '196 postflight: PUBLIC can execute %', r.f;
    end if;
  end loop;
  raise notice '196 applied: students_select without the adult-peer branch; _student_scope and _visible_adults peer branch approval-gated';
end $$;
