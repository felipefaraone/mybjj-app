-- 195_peer_scope_helpers_rollback.sql
--
-- Restores the 2026-12-02 production state (supabase/snapshots/2026-12-02_fase0_prod.sql):
-- the four policies with their snapshot text, name, cmd and roles, and
-- get_class_history as SECURITY INVOKER with the snapshot body (no search_path).
-- Then drops _student_scope, _my_student_ids, _visible_adults and
-- member_peers. Nothing else.
-- Order matters: the policies and get_class_history stop referencing
-- _student_scope before it is dropped.

begin;

drop policy if exists attendance_select on public.attendance;
create policy attendance_select on public.attendance
  as permissive for select to authenticated
  using ((is_admin() OR (is_staff() AND (unit_id = current_unit())) OR (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = attendance.student_id) AND ((s.user_id = auth.uid()) OR (s.parent_user_id = auth.uid()) OR ((s.unit_id = current_unit()) AND (s.prog = 'adult'::text) AND (attendance.status = ANY (ARRAY['going'::text, 'present'::text])) AND is_adult_peer_here()))))) OR (student_id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[]))));

drop policy if exists promotions_select_adult_peer on public.promotions;
create policy promotions_select_adult_peer on public.promotions
  as permissive for select to authenticated
  using (((current_status() = 'approved'::text) AND ("current_role"() = 'student'::text) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = promotions.student_id) AND (s.prog = 'adult'::text) AND (s.unit_id = current_unit()))))));

drop policy if exists wall_reactions_select on public.wall_reactions;
create policy wall_reactions_select on public.wall_reactions
  as permissive for select to public
  using (((target_type = 'promotion'::text) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()) AND (EXISTS ( SELECT 1
   FROM (promotions p
     JOIN students s ON ((s.id = p.student_id)))
  WHERE ((p.id = wall_reactions.target_id) AND (s.prog = 'adult'::text) AND (is_unit_owner_any() OR (s.unit_id = current_unit())))))));

drop policy if exists wall_reactions_select_member on public.wall_reactions;
create policy wall_reactions_select_member on public.wall_reactions
  as permissive for select to public
  using (((target_type = 'member'::text) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = wall_reactions.target_id) AND (s.prog = 'adult'::text) AND (s.active IS TRUE) AND (is_unit_owner_any() OR (s.unit_id = current_unit())))))));

-- get_class_history: snapshot text verbatim (SECURITY INVOKER, no search_path).
CREATE OR REPLACE FUNCTION public.get_class_history(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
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

drop function if exists public.member_peers();
drop function if exists public._visible_adults(boolean);
drop function if exists public._my_student_ids();
drop function if exists public._student_scope(uuid);

do $$
begin
  if (select prosecdef from pg_proc where oid = 'public.get_class_history(uuid)'::regprocedure)
     or (select proconfig from pg_proc where oid = 'public.get_class_history(uuid)'::regprocedure) is not null then
    raise exception '195 rollback: get_class_history is not back to invoker / no search_path';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'public'
              and (qual like '%_student_scope%' or qual like '%_visible_adults%' or qual like '%_my_student_ids%')) then
    raise exception '195 rollback: a policy still references a 195 helper';
  end if;
  raise notice '195 rolled back to the 2026-12-02 snapshot';
end $$;

commit;
