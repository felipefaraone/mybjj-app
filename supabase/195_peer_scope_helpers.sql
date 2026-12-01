-- 195_peer_scope_helpers.sql
--
-- Privacy, option (b), PHASE A: schema only, backward compatible. No frontend
-- change, no SW bump. Phase B (non-staff hydrate reads member_peers) and Phase C
-- (drop the adult-peer branch of students_select) come later.
--
-- Source of truth for the current production bodies:
--   supabase/snapshots/2026-12-02_fase0_prod.sql
--
-- What this does
--   A. public._student_scope(uuid): SECURITY DEFINER. One row (unit_id, prog,
--      active, is_mine) when the caller can see that students row under the
--      students_select predicate AS IT IS TODAY (adult-peer branch included,
--      written out here so Phase C can drop it from the policy without changing
--      this helper); no row otherwise.
--   A2. Two once-per-query id sets (SECURITY DEFINER, same visibility as A):
--      public._my_student_ids(): the caller's own and parent-linked students.
--      public._visible_adults(p_all_units): adults the caller can see under the
--        2026-12-02 students_select predicate, with active; false = current
--        unit only, true = every unit (owner branch of the wall policies).
--      Policies use them as uncorrelated IN (select ...): evaluated once per
--      query and probed as a hash, instead of one definer call per row.
--   B. The four policies that read public.students inside an EXISTS (and so
--      depended on students RLS, peer branch included) now read the helpers
--      instead, and every caller-constant function is an initplan (select f()).
--      Each predicate is logically identical to the snapshot (proof above each
--      policy); same name, cmd and roles.
--        attendance.attendance_select
--        promotions.promotions_select_adult_peer   (roles {authenticated}, per the snapshot)
--        wall_reactions.wall_reactions_select       (promotions still read under the caller's RLS)
--        wall_reactions.wall_reactions_select_member
--      No policy calls a helper per row; _student_scope is used only by
--      get_class_history's gate (once per call).
--   C. public.member_peers(): the read path Phase B will use for other adult
--      members. Gate: caller approved AND is_adult_peer_here(). Rows: adult
--      students of current_unit() (the peer branch's row set; no active filter,
--      the UI filters where it needs to). Columns: only what member-facing
--      screens use about OTHER adults; birth date as month and day only; start
--      dates truncated to the month (the UI shows "Mon YYYY").
--   D. public.get_class_history(uuid): a member's profile view of another adult
--      calls it (index.html :7053), so it becomes SECURITY DEFINER with a gate
--      (_student_scope) at the top. Body otherwise byte-for-byte the snapshot.
--
-- NO top-level BEGIN/COMMIT: it is \ir-included by the equivalence script
-- inside its own transaction. The SQL Editor runs it as one batch.
--
-- Rollback: 195_peer_scope_helpers_rollback.sql
-- Proof:    195_peer_scope_helpers_equivalence.sql (before), 195_peer_scope_helpers_verify.sql (after)

-- preflight -------------------------------------------------------------------
do $$
declare
  f text; r record; v_norm text;
  -- snapshot texts (whitespace-normalised before comparing)
  snap jsonb := jsonb_build_object(
    'attendance.attendance_select',
      '(is_admin() OR (is_staff() AND (unit_id = current_unit())) OR (EXISTS ( SELECT 1 FROM students s WHERE ((s.id = attendance.student_id) AND ((s.user_id = auth.uid()) OR (s.parent_user_id = auth.uid()) OR ((s.unit_id = current_unit()) AND (s.prog = ''adult''::text) AND (attendance.status = ANY (ARRAY[''going''::text, ''present''::text])) AND is_adult_peer_here()))))) OR (student_id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[])))',
    'promotions.promotions_select_adult_peer',
      '((current_status() = ''approved''::text) AND ("current_role"() = ''student''::text) AND (EXISTS ( SELECT 1 FROM students s WHERE ((s.id = promotions.student_id) AND (s.prog = ''adult''::text) AND (s.unit_id = current_unit())))))',
    'wall_reactions.wall_reactions_select',
      '((target_type = ''promotion''::text) AND (current_status() = ''approved''::text) AND (("current_role"() = ANY (ARRAY[''student''::text, ''instructor''::text])) OR is_admin()) AND (EXISTS ( SELECT 1 FROM (promotions p JOIN students s ON ((s.id = p.student_id))) WHERE ((p.id = wall_reactions.target_id) AND (s.prog = ''adult''::text) AND (is_unit_owner_any() OR (s.unit_id = current_unit()))))))',
    'wall_reactions.wall_reactions_select_member',
      '((target_type = ''member''::text) AND (current_status() = ''approved''::text) AND (("current_role"() = ANY (ARRAY[''student''::text, ''instructor''::text])) OR is_admin()) AND (EXISTS ( SELECT 1 FROM students s WHERE ((s.id = wall_reactions.target_id) AND (s.prog = ''adult''::text) AND (s.active IS TRUE) AND (is_unit_owner_any() OR (s.unit_id = current_unit()))))))',
    'students.students_select',
      '(is_admin() OR (is_staff() AND (unit_id = current_unit())) OR (user_id = auth.uid()) OR (parent_user_id = auth.uid()) OR ((unit_id = current_unit()) AND (prog = ''adult''::text) AND is_adult_peer_here()) OR (id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[])))');
begin
  foreach f in array array['public.is_admin()', 'public.is_staff()', 'public.current_unit()',
                           'public.is_adult_peer_here()', 'public.guardian_student_ids()',
                           'public.current_status()', 'public."current_role"()',
                           'public.is_unit_owner_any()', 'auth.uid()', 'public.get_class_history(uuid)'] loop
    if to_regprocedure(f) is null then
      raise exception '195 preflight: % is missing', f;
    end if;
  end loop;

  for r in select key, value #>> '{}' as txt from jsonb_each(snap) loop
    select regexp_replace(p.qual, '\s+', ' ', 'g') into v_norm
      from pg_policies p
     where p.schemaname = 'public'
       and p.tablename = split_part(r.key, '.', 1)
       and p.policyname = split_part(r.key, '.', 2)
       and p.cmd = 'SELECT' and p.permissive = 'PERMISSIVE';
    if v_norm is null then
      raise exception '195 preflight: policy % (SELECT, PERMISSIVE) is missing', r.key;
    end if;
    if v_norm like '%_student_scope%' or v_norm like '%_visible_adults%' then
      raise notice '195 preflight: % already reads _student_scope (re-run)', r.key;
    elsif v_norm <> regexp_replace(r.txt, '\s+', ' ', 'g') then
      raise exception '195 preflight: policy % differs from the 2026-12-02 snapshot: %', r.key, v_norm;
    end if;
  end loop;

  -- students_write is FOR ALL, so it also grants SELECT. Its USING must stay a
  -- subset of students_select's first two branches for _student_scope to equal
  -- the effective students visibility.
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'students'
                   and policyname = 'students_write' and cmd = 'ALL'
                   and regexp_replace(qual, '\s+', ' ', 'g') = '(is_admin() OR (is_staff() AND (unit_id = current_unit())))') then
    raise exception '195 preflight: students_write USING differs from the snapshot';
  end if;
  if (select count(*) from pg_policies where schemaname = 'public' and tablename = 'students'
        and cmd in ('SELECT', 'ALL')) <> 2 then
    raise exception '195 preflight: students has SELECT policies other than students_select / students_write';
  end if;
  -- every column 195 reads must exist (welcome_hidden and training_started_at
  -- have no ADD COLUMN in the repo migrations; production has them, the app's
  -- hydrate selects both at index.html:22327)
  foreach f in array array['id', 'legacy_id', 'user_id', 'parent_user_id', 'full_name', 'first_name',
                           'initials', 'belt', 'degree', 'prog', 'unit_id', 'photo_url', 'social_handles',
                           'active', 'created_at', 'welcome_hidden', 'bjj_start_date', 'training_started_at',
                           'date_of_birth', 'email', 'baseline_grade'] loop
    if not exists (select 1 from information_schema.columns
                    where table_schema = 'public' and table_name = 'students' and column_name = f) then
      raise exception '195 preflight: public.students.% is missing', f;
    end if;
  end loop;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'staff' and column_name in ('id', 'email')) <> 2 then
    raise exception '195 preflight: public.staff.id / email missing';
  end if;
  if exists (select 1 from pg_class where oid = 'public.students'::regclass and relforcerowsecurity) then
    raise exception '195 preflight: students has FORCE ROW LEVEL SECURITY; a definer helper would not bypass it';
  end if;
end $$;

-- A. _student_scope -----------------------------------------------------------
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

-- A2. once-per-query id sets ----------------------------------------------------
-- _my_student_ids: students where user_id = auth.uid() OR parent_user_id = auth.uid().
-- Every such row is visible under students_select (its 3rd and 4th branches).
create or replace function public._my_student_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select s.id
    from public.students s
   where s.user_id = auth.uid() or s.parent_user_id = auth.uid()
$$;

comment on function public._my_student_ids() is
  '195: ids of the caller''s own and parent-linked students (user_id / parent_user_id = auth.uid()). Policies use it as IN (select ...).';

revoke all on function public._my_student_ids() from public, anon;
grant execute on function public._my_student_ids() to authenticated;

-- _visible_adults(p_all_units): { s : s.prog = 'adult' AND s is visible under
-- students_select (2026-12-02, peer branch included) AND (p_all_units OR
-- s.unit_id = current_unit()) }, with active. The visibility WHERE is the one in
-- _student_scope; caller-constant calls are initplans.
--   false: adults of the caller's current unit. When is_adult_peer_here() is
--          true this is every adult of the unit (the peer branch alone makes
--          them visible).
--   true:  visible adults in every unit (the owner branch of the wall policies).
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

-- C. member_peers -------------------------------------------------------------
create or replace function public.member_peers()
returns table (
  id                  uuid,
  legacy_id           text,
  user_id             uuid,
  full_name           text,
  first_name          text,
  initials            text,
  belt                text,
  degree              integer,
  prog                text,
  unit_id             uuid,
  photo_url           text,
  social_handles      jsonb,
  active              boolean,
  created_at          timestamptz,
  welcome_hidden      boolean,
  bjj_start_date      date,      -- first of the month
  training_started_at date,      -- first of the month
  birth_month         integer,   -- from date_of_birth; the year is never returned
  birth_day           integer,
  staff_ids           uuid[]     -- staff rows with the same email (the email itself is never returned)
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select s.id, s.legacy_id, s.user_id, s.full_name, s.first_name, s.initials,
         s.belt, s.degree, s.prog, s.unit_id, s.photo_url, s.social_handles,
         s.active, s.created_at, s.welcome_hidden,
         date_trunc('month', s.bjj_start_date)::date,
         date_trunc('month', s.training_started_at)::date,
         extract(month from s.date_of_birth)::integer,
         extract(day   from s.date_of_birth)::integer,
         coalesce((select array_agg(st.id order by st.id)
                     from public.staff st
                    where nullif(btrim(s.email), '') is not null
                      and lower(btrim(st.email)) = lower(btrim(s.email))), '{}'::uuid[])
    from public.students s
   where public.current_status() = 'approved'
     and public.is_adult_peer_here()
     and s.unit_id = public.current_unit()
     and s.prog = 'adult'::text
   order by s.id
$$;

comment on function public.member_peers() is
  '195: other adult members of the caller''s current unit, public columns only, for approved adult members (is_adult_peer_here). Phase B replaces the non-staff students select with this.';

revoke all on function public.member_peers() from public, anon;
grant execute on function public.member_peers() to authenticated;

-- B. the four policies --------------------------------------------------------
-- Notation: cu = current_unit(), uid = auth.uid(), visible(s) = students_select
-- (2026-12-02) applied to s, mine = _my_student_ids(), V = _visible_adults(false),
-- Vall = _visible_adults(true).
-- In the snapshot each EXISTS read public.students under the caller's RLS, so
-- it meant "visible(s) AND <its own condition>".

-- attendance_select
-- snapshot: is_admin() OR (is_staff() AND unit_id = cu)
--   OR EXISTS (students s: s.id = student_id AND visible(s) AND
--        (s.user_id = uid OR s.parent_user_id = uid
--         OR (s.unit_id = cu AND s.prog = 'adult' AND status IN (going, present) AND is_adult_peer_here())))
--   OR student_id = ANY (guardian_student_ids())
-- new: the same first two and last branches (initplans); the EXISTS becomes
--   student_id IN mine
--   OR (status IN (going, present) AND is_adult_peer_here() AND student_id IN V)
-- why equal: s.user_id = uid OR s.parent_user_id = uid implies visible(s)
-- (branches 3 and 4 of students_select), so that part is exactly "IN mine".
-- s.unit_id = cu AND adult AND is_adult_peer_here() implies visible(s) (branch 5),
-- so that part is {unit cu, adult} under is_adult_peer_here(); and when
-- is_adult_peer_here() is true, V = {unit cu, adult} (V's visible() is implied
-- by the same branch 5). So "is_adult_peer_here() AND student_id IN V" equals it.
drop policy if exists attendance_select on public.attendance;
create policy attendance_select on public.attendance
  as permissive for select to authenticated
  using (
    (select public.is_admin())
    or ((select public.is_staff()) and (unit_id = (select public.current_unit())))
    or (student_id in (select m.id from public._my_student_ids() m(id)))
    or ((status = any (array['going'::text, 'present'::text]))
        and (select public.is_adult_peer_here())
        and (student_id in (select v.id from public._visible_adults(false) v)))
    or (student_id = any ((select public.guardian_student_ids())::uuid[]))
  );

-- promotions_select_adult_peer
-- snapshot: current_status() = 'approved' AND current_role() = 'student'
--   AND EXISTS (students s: s.id = student_id AND visible(s) AND s.prog = 'adult' AND s.unit_id = cu)
-- new: the same two gates (initplans) AND student_id IN V
-- why equal: V is by definition {s : unit cu, adult, visible(s)}.
drop policy if exists promotions_select_adult_peer on public.promotions;
create policy promotions_select_adult_peer on public.promotions
  as permissive for select to authenticated
  using (
    ((select public.current_status()) = 'approved'::text)
    and ((select public."current_role"()) = 'student'::text)
    and (student_id in (select v.id from public._visible_adults(false) v))
  );

-- wall_reactions_select (target_type = 'promotion')
-- snapshot: <type, status, role gates> AND EXISTS (promotions p JOIN students s ON s.id = p.student_id:
--   p.id = target_id AND visible(s) AND s.prog = 'adult' AND (is_unit_owner_any() OR s.unit_id = cu))
-- new: the same gates (initplans) AND target_id IN
--   (select p.id from promotions p where p.student_id IN V
--      OR (is_unit_owner_any() AND p.student_id IN Vall))
-- why equal: EXISTS (p: p.id = target_id AND c(p)) = target_id IN {p.id : c(p)}
-- (promotions is still read under the caller's RLS, as in the snapshot).
-- visible AND adult AND (owner OR unit cu) = (visible AND adult AND unit cu) OR
-- (owner AND visible AND adult) = (p.student_id IN V) OR (owner AND
-- p.student_id IN Vall), Vall = _visible_adults(true) = {s : adult, visible(s)}.
drop policy if exists wall_reactions_select on public.wall_reactions;
create policy wall_reactions_select on public.wall_reactions
  as permissive for select to public
  using (
    (target_type = 'promotion'::text)
    and ((select public.current_status()) = 'approved'::text)
    and (((select public."current_role"()) = any (array['student'::text, 'instructor'::text])) or (select public.is_admin()))
    and (target_id in (select p.id
                         from public.promotions p
                        where (p.student_id in (select v.id from public._visible_adults(false) v))
                           or ((select public.is_unit_owner_any())
                               and (p.student_id in (select w.id from public._visible_adults(true) w)))))
  );

-- wall_reactions_select_member (target_type = 'member')
-- snapshot: <type, status, role gates> AND EXISTS (students s: s.id = target_id AND visible(s)
--   AND s.prog = 'adult' AND s.active IS TRUE AND (is_unit_owner_any() OR s.unit_id = cu))
-- new: the same gates (initplans) AND
--   (target_id IN (V where active IS TRUE)
--    OR (is_unit_owner_any() AND target_id IN (Vall where active IS TRUE)))
-- why equal: the same split as wall_reactions_select, with active IS TRUE on both sides.
drop policy if exists wall_reactions_select_member on public.wall_reactions;
create policy wall_reactions_select_member on public.wall_reactions
  as permissive for select to public
  using (
    (target_type = 'member'::text)
    and ((select public.current_status()) = 'approved'::text)
    and (((select public."current_role"()) = any (array['student'::text, 'instructor'::text])) or (select public.is_admin()))
    and ((target_id in (select v.id from public._visible_adults(false) v where v.active is true))
         or ((select public.is_unit_owner_any())
             and (target_id in (select w.id from public._visible_adults(true) w where w.active is true))))
  );

-- D. get_class_history: definer + gate; body below the gate = snapshot -------
CREATE OR REPLACE FUNCTION public.get_class_history(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path = public, pg_temp
AS $function$
declare
  v_baseline_grade numeric;
  v_result jsonb := '[]'::jsonb;
  v_m record;
  v_classes numeric;
  v_gi numeric;
  v_nogi numeric;
  v_is_current boolean;
  v_has_split boolean;
  v_marker_count int;
begin
  -- 195: only for a student the caller can see (students_select, snapshot 2026-12-02).
  if not exists (select 1 from public._student_scope(p_student_id)) then
    raise exception 'get_class_history: not allowed' using errcode = '42501';
  end if;

  select coalesce(baseline_grade,0) into v_baseline_grade
  from public.students where id = p_student_id;

  select count(*) into v_marker_count
  from public.promotions
  where student_id = p_student_id
    and coalesce(source,'academy') = 'academy';

  if v_marker_count = 0 then
    -- No marker: the whole life so far. DAYS for the headline, classes for split.
    select coalesce(sum(day_max),0) into v_classes
    from (
      select class_date, max(class_value) as day_max
      from public.attendance
      where student_id = p_student_id and status='present'
      group by class_date
    ) daily;

    select
      coalesce(sum(class_value) filter (where modality='gi'),0),
      coalesce(sum(class_value) filter (where modality in ('nogi','mma')),0)
    into v_gi, v_nogi
    from public.attendance
    where student_id = p_student_id and status='present';

    return jsonb_build_array(jsonb_build_object(
      'belt', (select belt from public.students where id=p_student_id),
      'deg',  (select degree from public.students where id=p_student_id),
      'from_date', null, 'to_date', null, 'is_current', true,
      'classes', v_classes + v_baseline_grade,
      'gi', v_gi, 'nogi', v_nogi,
      'has_full_split', false
    ));
  end if;

  for v_m in
    select p.date as marker_date, p.to_belt, p.to_deg, p.type,
           lead(p.date)    over (order by p.date) as next_date,
           lead(p.classes) over (order by p.date) as next_classes,
           lead(p.gi)      over (order by p.date) as next_gi,
           lead(p.nogi)    over (order by p.date) as next_nogi
    from public.promotions p
    where p.student_id = p_student_id
      and coalesce(p.source,'academy') = 'academy'
    order by p.date
  loop
    v_is_current := (v_m.next_date is null);

    if v_is_current then
      select coalesce(sum(day_max),0) into v_classes
      from (
        select class_date, max(class_value) as day_max
        from public.attendance
        where student_id = p_student_id and status='present'
          and class_date > v_m.marker_date
        group by class_date
      ) daily;

      select
        coalesce(sum(class_value) filter (where modality='gi'),0),
        coalesce(sum(class_value) filter (where modality in ('nogi','mma')),0)
      into v_gi, v_nogi
      from public.attendance
      where student_id = p_student_id and status='present'
        and class_date > v_m.marker_date;

      v_classes := v_classes + v_baseline_grade;
      -- Headline is days, split is classes: they cannot be expected to sum.
      v_has_split := false;

    elsif v_m.next_classes is not null then
      -- Closed period with the count stored on the promotion that closed it.
      -- Historical value, left exactly as recorded.
      v_classes := v_m.next_classes;
      v_gi   := coalesce(v_m.next_gi,0);
      v_nogi := coalesce(v_m.next_nogi,0);
      v_has_split := (v_m.next_gi is not null and v_m.next_nogi is not null);

    else
      select coalesce(sum(day_max),0) into v_classes
      from (
        select class_date, max(class_value) as day_max
        from public.attendance
        where student_id = p_student_id and status='present'
          and class_date > v_m.marker_date
          and class_date <= v_m.next_date
        group by class_date
      ) daily;

      select
        coalesce(sum(class_value) filter (where modality='gi'),0),
        coalesce(sum(class_value) filter (where modality in ('nogi','mma')),0)
      into v_gi, v_nogi
      from public.attendance
      where student_id = p_student_id and status='present'
        and class_date > v_m.marker_date
        and class_date <= v_m.next_date;

      v_has_split := false;
    end if;

    v_result := v_result || jsonb_build_object(
      'belt', v_m.to_belt,
      'deg',  v_m.to_deg,
      'type', v_m.type,
      'from_date', v_m.marker_date,
      'to_date',   v_m.next_date,
      'is_current', v_is_current,
      'classes', v_classes,
      'gi', v_gi, 'nogi', v_nogi,
      'has_full_split', v_has_split
    );
  end loop;

  return v_result;
end;
$function$;

-- postflight ------------------------------------------------------------------
do $$
declare r record;
begin
  -- definer, search_path pinned
  for r in select p.oid::regprocedure::text as f, p.prosecdef, p.proconfig
             from pg_proc p
            where p.oid in ('public._student_scope(uuid)'::regprocedure,
                            'public._my_student_ids()'::regprocedure,
                            'public._visible_adults(boolean)'::regprocedure,
                            'public.member_peers()'::regprocedure,
                            'public.get_class_history(uuid)'::regprocedure) loop
    if not r.prosecdef then raise exception '195 postflight: % is not SECURITY DEFINER', r.f; end if;
    if not coalesce('search_path=public, pg_temp' = any (r.proconfig), false) then
      raise exception '195 postflight: % search_path not pinned (%)', r.f, r.proconfig;
    end if;
  end loop;
  if position('_student_scope' in (select prosrc from pg_proc where oid = 'public.get_class_history(uuid)'::regprocedure)) = 0 then
    raise exception '195 postflight: get_class_history has no gate';
  end if;

  -- grants: authenticated only, on every 195 helper
  for r in select x.f from unnest(array['public._student_scope(uuid)', 'public._my_student_ids()',
                                        'public._visible_adults(boolean)', 'public.member_peers()']) x(f) loop
    if has_function_privilege('anon', r.f, 'execute') then
      raise exception '195 postflight: anon can execute %', r.f;
    end if;
    if not has_function_privilege('authenticated', r.f, 'execute') then
      raise exception '195 postflight: authenticated cannot execute %', r.f;
    end if;
    if exists (select 1 from pg_proc p, aclexplode(p.proacl) a
                where p.oid = r.f::regprocedure and a.grantee = 0) then
      raise exception '195 postflight: PUBLIC still holds EXECUTE on %', r.f;
    end if;
  end loop;

  -- policies: name, cmd, roles as the snapshot; students no longer read directly
  for r in select * from (values
             ('attendance',     'attendance_select',            '{authenticated}'),
             ('promotions',     'promotions_select_adult_peer', '{authenticated}'),
             ('wall_reactions', 'wall_reactions_select',        '{public}'),
             ('wall_reactions', 'wall_reactions_select_member', '{public}')) v(t, n, roles) loop
    if not exists (select 1 from pg_policies p
                    where p.schemaname = 'public' and p.tablename = r.t and p.policyname = r.n
                      and p.cmd = 'SELECT' and p.permissive = 'PERMISSIVE' and p.roles::text = r.roles
                      and p.qual like '%_visible_adults%'
                      and p.qual !~ 'FROM\s+students\M' and p.qual !~ 'JOIN\s+students\M') then
      raise exception '195 postflight: policy %.% not as intended', r.t, r.n;
    end if;
  end loop;
  raise notice '195 applied: _student_scope, _my_student_ids, _visible_adults, member_peers, 4 policies, get_class_history (definer + gate)';
end $$;
