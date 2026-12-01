-- function get_class_history(uuid) prosecdef=false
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
$function$


-- policy attendance.attendance_delete cmd=DELETE roles={authenticated}
-- using: (is_staff() OR is_admin())
-- check: (none)

-- policy attendance.attendance_insert cmd=INSERT roles={authenticated}
-- using: (none)
-- check: (is_staff() OR (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = attendance.student_id) AND ((s.user_id = auth.uid()) OR (s.parent_user_id = auth.uid()))))) OR is_guardian_of(student_id, 'manage'::text))

-- policy attendance.attendance_select cmd=SELECT roles={authenticated}
-- using: (is_admin() OR (is_staff() AND (unit_id = current_unit())) OR (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = attendance.student_id) AND ((s.user_id = auth.uid()) OR (s.parent_user_id = auth.uid()) OR ((s.unit_id = current_unit()) AND (s.prog = 'adult'::text) AND (attendance.status = ANY (ARRAY['going'::text, 'present'::text])) AND is_adult_peer_here()))))) OR (student_id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[])))
-- check: (none)

-- policy attendance.attendance_update cmd=UPDATE roles={public}
-- using: (is_admin() OR (is_staff() AND (unit_id = current_unit())))
-- check: (is_admin() OR is_staff())

-- policy promotions.promotions_delete_declared cmd=DELETE roles={public}
-- using: ((source = 'declared'::text) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = promotions.student_id) AND (s.user_id = auth.uid())))))
-- check: (none)

-- policy promotions.promotions_insert_declared cmd=INSERT roles={public}
-- using: (none)
-- check: ((source = 'declared'::text) AND (current_status() = 'approved'::text) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = promotions.student_id) AND (s.user_id = auth.uid()) AND (promotions.date < (s.created_at)::date)))))

-- policy promotions.promotions_select cmd=SELECT roles={authenticated}
-- using: (is_admin() OR (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = promotions.student_id) AND ((s.user_id = auth.uid()) OR (s.parent_user_id = auth.uid()) OR (is_staff() AND (s.unit_id = current_unit())))))) OR (student_id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[])))
-- check: (none)

-- policy promotions.promotions_select_adult_peer cmd=SELECT roles={authenticated}
-- using: ((current_status() = 'approved'::text) AND ("current_role"() = 'student'::text) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = promotions.student_id) AND (s.prog = 'adult'::text) AND (s.unit_id = current_unit())))))
-- check: (none)

-- policy promotions.promotions_select_staff cmd=SELECT roles={public}
-- using: ((staff_id IS NOT NULL) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()))
-- check: (none)

-- policy promotions.promotions_update_declared cmd=UPDATE roles={public}
-- using: ((source = 'declared'::text) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = promotions.student_id) AND (s.user_id = auth.uid())))))
-- check: ((source = 'declared'::text) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = promotions.student_id) AND (s.user_id = auth.uid()) AND (promotions.date < (s.created_at)::date)))))

-- policy promotions.promotions_update_staff_guard cmd=UPDATE roles={public}
-- using: ((staff_id IS NULL) OR is_unit_owner_any() OR (staff_id IS DISTINCT FROM ( SELECT st.id
   FROM staff st
  WHERE (st.user_id = auth.uid())
 LIMIT 1)))
-- check: ((staff_id IS NULL) OR is_unit_owner_any() OR (staff_id IS DISTINCT FROM ( SELECT st.id
   FROM staff st
  WHERE (st.user_id = auth.uid())
 LIMIT 1)))

-- policy promotions.promotions_write cmd=ALL roles={authenticated}
-- using: is_staff()
-- check: is_staff()

-- policy promotions.promotions_write_staff_guard cmd=INSERT roles={public}
-- using: (none)
-- check: ((staff_id IS NULL) OR is_unit_owner_any() OR (staff_id IS DISTINCT FROM ( SELECT st.id
   FROM staff st
  WHERE (st.user_id = auth.uid())
 LIMIT 1)))

-- policy students.students_select cmd=SELECT roles={public}
-- using: (is_admin() OR (is_staff() AND (unit_id = current_unit())) OR (user_id = auth.uid()) OR (parent_user_id = auth.uid()) OR ((unit_id = current_unit()) AND (prog = 'adult'::text) AND is_adult_peer_here()) OR (id = ANY (( SELECT guardian_student_ids() AS guardian_student_ids)::uuid[])))
-- check: (none)

-- policy students.students_write cmd=ALL roles={authenticated}
-- using: (is_admin() OR (is_staff() AND (unit_id = current_unit())))
-- check: (is_admin() OR (is_staff() AND (unit_id = current_unit())))

-- policy wall_reactions.wall_reactions_select cmd=SELECT roles={public}
-- using: ((target_type = 'promotion'::text) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()) AND (EXISTS ( SELECT 1
   FROM (promotions p
     JOIN students s ON ((s.id = p.student_id)))
  WHERE ((p.id = wall_reactions.target_id) AND (s.prog = 'adult'::text) AND (is_unit_owner_any() OR (s.unit_id = current_unit()))))))
-- check: (none)

-- policy wall_reactions.wall_reactions_select_champions cmd=SELECT roles={public}
-- using: ((target_type = 'champions'::text) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()) AND (EXISTS ( SELECT 1
   FROM (competition_divisions d
     JOIN competitions c ON ((c.id = d.competition_id)))
  WHERE ((d.id = wall_reactions.target_id) AND (d.audience = 'adult'::text) AND (c.kind = 'event'::text) AND (c.published_at IS NOT NULL) AND (is_unit_owner_any() OR (d.unit_id = current_unit()))))))
-- check: (none)

-- policy wall_reactions.wall_reactions_select_member cmd=SELECT roles={public}
-- using: ((target_type = 'member'::text) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = wall_reactions.target_id) AND (s.prog = 'adult'::text) AND (s.active IS TRUE) AND (is_unit_owner_any() OR (s.unit_id = current_unit()))))))
-- check: (none)

-- policy wall_reactions.wall_reactions_select_month_champions cmd=SELECT roles={public}
-- using: ((target_type = 'month_champions'::text) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()) AND _month_champions_visible(target_id))
-- check: (none)

-- policy wall_reactions.wall_reactions_select_post cmd=SELECT roles={public}
-- using: ((target_type = 'post'::text) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()) AND (EXISTS ( SELECT 1
   FROM posts po
  WHERE ((po.id = wall_reactions.target_id) AND (po.active IS TRUE) AND (is_unit_owner_any() OR (po.unit_id = current_unit()))))))
-- check: (none)

-- policy wall_reactions.wall_reactions_select_race_start cmd=SELECT roles={public}
-- using: ((target_type = 'race_start'::text) AND (current_status() = 'approved'::text) AND (("current_role"() = ANY (ARRAY['student'::text, 'instructor'::text])) OR is_admin()) AND _race_start_visible(target_id))
-- check: (none)
