-- 203_challenge_invites_rollback.sql
-- Undo 203: 191's challenge_distance / challenge_board / challenge_my_status /
-- challenge_send_fights / _challenge_pull_out and 197's challenge_email_candidates back
-- (exact bodies, md5 checked), the new functions and the three columns dropped.
-- Entries made by challenge_invite_fight stay as ordinary staff-added entries. A DECLINED
-- invitation stays as a withdrawn entry with no reason (191's board lists it under Pulled
-- out): deleting it would also delete its cancelled fight (cascade), which is what keeps
-- its opponent 'looking again'. The NOTICE counts both.

begin;

do $$
declare n_inv int; n_dec int;
begin
  if exists (select 1 from information_schema.columns where table_schema = 'public'
              and table_name = 'challenge_entries' and column_name = 'invited_at') then
    execute 'select count(*) filter (where invited_at is not null), count(*) filter (where invite_declined_at is not null) from public.challenge_entries'
      into n_inv, n_dec;
    raise notice '203 rollback: % invited entr(ies) become ordinary, % declined invitation(s) stay withdrawn', n_inv, n_dec;
  end if;
end $$;

-- the 191 / 197 bodies (from the database 203 was built on)
CREATE OR REPLACE FUNCTION public.challenge_distance(p_a uuid, p_b uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with a as (select * from public.challenge_entry_profile(p_a)),
       b as (select * from public.challenge_entry_profile(p_b))
  select
      coalesce(abs( (public.challenge_belt_rank(a.belt,a.prog)*10 + least(a.degree,4)*2)
                  - (public.challenge_belt_rank(b.belt,b.prog)*10 + least(b.degree,4)*2))::numeric, 20)
    + coalesce(abs(a.weight_kg - b.weight_kg)::numeric, 15)
    + coalesce(abs(a.age - b.age)::numeric * case when a.prog = 'kids' then 3 else 1 end, 6)
    + coalesce(abs(a.height_cm - b.height_cm)::numeric / 4, 4)
  from a, b
$function$;

CREATE OR REPLACE FUNCTION public.challenge_send_fights(p_event uuid, p_fights uuid[] DEFAULT NULL::uuid[])
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare f public.challenge_fights%rowtype; n integer := 0; pa record; pb record;
begin
  perform public._challenge_require_staff();
  for f in
    select * from public.challenge_fights
     where event_id = p_event and state = 'draft' and (p_fights is null or id = any(p_fights))
     order by bout_order nulls last
     for update
  loop
    update public.challenge_fights
       set state = 'sent', sent_at = now(), sent_by = auth.uid(), updated_by = auth.uid()
     where id = f.id;
    select * into pa from public.challenge_entry_profile(f.entry_a);
    select * into pb from public.challenge_entry_profile(f.entry_b);
    perform public._challenge_notify_fighter(f.entry_a, 'challenge_opponent_found', f.id,
      'Challenge Day: you have an opponent', '{name} has a Challenge Day opponent',
      'vs ' || public._challenge_display_name(f.entry_b) || coalesce(' from ' || pb.gym, '') || '. Confirm in the app.');
    perform public._challenge_notify_fighter(f.entry_b, 'challenge_opponent_found', f.id,
      'Challenge Day: you have an opponent', '{name} has a Challenge Day opponent',
      'vs ' || public._challenge_display_name(f.entry_a) || coalesce(' from ' || pa.gym, '') || '. Confirm in the app.');
    n := n + 1;
  end loop;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION public._challenge_pull_out(p_entry uuid, p_reason text, p_actor uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_e public.challenge_entries%rowtype;
  v_ev public.events%rowtype;
  f public.challenge_fights%rowtype;
  v_fight uuid;
  v_other uuid;
  v_late boolean;
  v_reason text := nullif(btrim(p_reason), '');
  v_name text;
begin
  select * into v_e from public.challenge_entries where id = p_entry for update;
  if not found or v_e.withdrawn_at is not null then return; end if;
  select * into v_ev from public.events where id = v_e.event_id;
  v_late := v_ev.pullouts_close_on is not null
            and (now() at time zone 'Australia/Sydney')::date > v_ev.pullouts_close_on;
  v_name := public._challenge_display_name(p_entry);

  select * into f from public.challenge_fights x
   where (x.entry_a = p_entry or x.entry_b = p_entry) and public.challenge_fight_is_live(x)
   limit 1 for update;
  if found then
    v_fight := f.id;
    if f.state = 'draft' then
      update public.challenge_fights set state = 'cancelled', updated_by = p_actor where id = f.id;
    else
      if f.entry_a = p_entry then
        update public.challenge_fights
           set a_response = 'declined', a_responded_at = now(), a_responded_by = p_actor,
               pullout_reason = v_reason, pullout_late = v_late, updated_by = p_actor
         where id = f.id;
        v_other := f.entry_b;
      else
        update public.challenge_fights
           set b_response = 'declined', b_responded_at = now(), b_responded_by = p_actor,
               pullout_reason = v_reason, pullout_late = v_late, updated_by = p_actor
         where id = f.id;
        v_other := f.entry_a;
      end if;
      perform public._challenge_notify_fighter(v_other, 'challenge_looking_again', f.id,
        'Your Challenge Day opponent pulled out', '{name}''s Challenge Day opponent pulled out',
        'A coach is finding you someone new.');
    end if;
  end if;

  update public.challenge_entries
     set withdrawn_at = now(), withdrawn_by = p_actor, withdraw_reason = v_reason
   where id = p_entry;

  perform public._challenge_notify_staff(v_e.event_id, 'challenge_pull_out', v_fight,
    v_name || ' pulled out of Challenge Day' || case when v_late then ' (late)' else '' end,
    coalesce(v_reason, 'No reason given'));
end $function$;

CREATE OR REPLACE FUNCTION public.challenge_board(p_event uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_ev public.events%rowtype; v_entries jsonb; v_fights jsonb;
begin
  perform public._challenge_require_staff();
  select * into v_ev from public.events where id = p_event and type = 'challenge_day';
  if not found then return null; end if;

  select coalesce(jsonb_agg(q.x order by q.x->>'prog', q.x->>'name'), '[]'::jsonb) into v_entries
  from (
    select jsonb_build_object(
      'entry_id', e.id, 'student_id', e.student_id, 'is_guest', p.is_guest,
      'name', coalesce(nullif(btrim(s.full_name),''), btrim(e.guest_name)),
      'prog', p.prog, 'belt', p.belt, 'degree', p.degree, 'age', p.age,
      'weight_kg', p.weight_kg, 'height_cm', p.height_cm, 'gym', p.gym, 'unit_id', p.unit_id,
      'photo_url', case when p.prog = 'adult' then s.photo_url end,
      'has_app', (s.user_id is not null or exists (
                    select 1 from public.guardianships g
                     where g.student_id = s.id and g.status = 'active' and g.guardian_user_id is not null)),
      'created_via', e.created_via,
      'withdrawn', p.withdrawn, 'withdraw_reason', e.withdraw_reason, 'withdrawn_at', e.withdrawn_at,
      'member_status', public.challenge_entry_status(e.id),
      'live_fight_id', (select f.id from public.challenge_fights f
                         where (f.entry_a = e.id or f.entry_b = e.id) and public.challenge_fight_is_live(f) limit 1)
    ) as x
    from public.challenge_entries e
    left join public.students s on s.id = e.student_id
    cross join lateral public.challenge_entry_profile(e.id) p
    where e.event_id = p_event
  ) q;

  select coalesce(jsonb_agg(jsonb_build_object(
      'fight_id', f.id, 'entry_a', f.entry_a, 'entry_b', f.entry_b,
      'status', public.challenge_fight_status(f),
      'a_response', f.a_response, 'b_response', f.b_response,
      'bout_order', f.bout_order, 'start_time', f.start_time, 'billing', f.billing,
      'pullout_reason', f.pullout_reason, 'pullout_late', f.pullout_late,
      'created_by', uc.full_name, 'sent_by', us.full_name, 'updated_by', uu.full_name,
      'sent_at', f.sent_at, 'updated_at', f.updated_at)
    order by f.bout_order nulls last, f.created_at), '[]'::jsonb)
    into v_fights
    from public.challenge_fights f
    left join public.users uc on uc.id = f.created_by
    left join public.users us on us.id = f.sent_by
    left join public.users uu on uu.id = f.updated_by
   where f.event_id = p_event and f.state <> 'cancelled';

  return jsonb_build_object(
    'event', jsonb_build_object('id', v_ev.id, 'title', v_ev.title, 'date', v_ev."date",
                                'signups_close_on', v_ev.signups_close_on, 'pullouts_close_on', v_ev.pullouts_close_on,
                                'unit_ids', v_ev.unit_ids),
    'entries', v_entries,
    'fights', v_fights);
end $function$;

CREATE OR REPLACE FUNCTION public.challenge_my_status(p_event uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_ev public.events%rowtype;
  v_people jsonb := '[]'::jsonb;
  r record;
  v_entry uuid;
  v_status text;
  f public.challenge_fights%rowtype;
  v_opp uuid;
  v_side text;
  p record;
  v_fight jsonb;
  v_today date := (now() at time zone 'Australia/Sydney')::date;
begin
  select * into v_ev from public.events where id = p_event and type = 'challenge_day';
  if not found then return null; end if;

  for r in
    select a.student_id, a.via, s.full_name, s.first_name, s.prog, s.weight_kg, s.height_cm, s.date_of_birth
      from public._challenge_actable_students() a
      join public.students s on s.id = a.student_id
     where s.unit_id = any(v_ev.unit_ids)
  loop
    v_entry := null; v_status := null; v_fight := null;
    select e.id into v_entry from public.challenge_entries e where e.event_id = p_event and e.student_id = r.student_id;
    if v_entry is not null then v_status := public.challenge_entry_status(v_entry); end if;

    if v_status in ('opponent_found', 'confirmed') then
      select * into f from public.challenge_fights x
       where (x.entry_a = v_entry or x.entry_b = v_entry) and x.state = 'sent' and public.challenge_fight_is_live(x)
       order by x.sent_at desc nulls last limit 1;
      v_side := case when f.entry_a = v_entry then 'a' else 'b' end;
      v_opp  := case when v_side = 'a' then f.entry_b else f.entry_a end;
      select * into p from public.challenge_entry_profile(v_opp);
      v_fight := jsonb_build_object(
        'fight_id', f.id,
        'my_response', case when v_side = 'a' then f.a_response else f.b_response end,
        'bout_order', f.bout_order, 'start_time', f.start_time, 'billing', f.billing,
        'opponent', jsonb_build_object(
          'name', public._challenge_display_name(v_opp),
          'student_id', case when p.prog = 'adult' then p.student_id end,
          'photo_url', case when p.prog = 'adult' and p.student_id is not null
                            then (select s2.photo_url from public.students s2 where s2.id = p.student_id) end,
          'gym', p.gym, 'belt', p.belt, 'degree', p.degree, 'prog', p.prog,
          'age', p.age, 'height_cm', p.height_cm, 'weight_kg', p.weight_kg, 'is_guest', p.is_guest));
    end if;

    v_people := v_people || jsonb_build_array(jsonb_build_object(
      'student_id', r.student_id, 'via', r.via,
      'first_name', coalesce(nullif(btrim(r.first_name),''), split_part(btrim(r.full_name),' ',1)),
      'prog', r.prog, 'entry_id', v_entry, 'status', v_status,
      'profile', jsonb_build_object('weight_kg', r.weight_kg, 'height_cm', r.height_cm, 'has_dob', r.date_of_birth is not null),
      'fight', v_fight));
  end loop;

  return jsonb_build_object(
    'event_id', p_event,
    'signups_close_on', v_ev.signups_close_on,
    'pullouts_close_on', v_ev.pullouts_close_on,
    'signups_open', v_today <= v_ev.signups_close_on,
    'people', v_people);
end $function$;

drop function if exists public.challenge_email_candidates(timestamptz);
CREATE FUNCTION public.challenge_email_candidates(p_now timestamp with time zone)
 RETURNS TABLE(fight_id uuid, entry_id uuid, student_id uuid, event_id uuid, period_key text, recipient text, recipient_name text, is_guardian boolean, first_name text, opponent_name text, opponent_gym text, opponent_belt text, opponent_degree integer, opponent_prog text, event_date date, pullouts_close_on date, unit_name text, attempt_status text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with sides as (
    select f.id as fight_id, f.event_id, f.entry_a as mine, f.entry_b as opp
      from public.challenge_fights f
     where f.state = 'sent' and public.challenge_fight_is_live(f) and f.a_response = 'pending'
    union all
    select f.id, f.event_id, f.entry_b, f.entry_a
      from public.challenge_fights f
     where f.state = 'sent' and public.challenge_fight_is_live(f) and f.b_response = 'pending'
  )
  select x.fight_id, e.id, s.id, ev.id, x.fight_id::text,
         rc.email, rc.display_name, rc.is_guardian,
         coalesce(nullif(btrim(s.first_name::text), ''), split_part(btrim(coalesce(s.full_name::text, '')), ' ', 1)),
         public._challenge_display_name(x.opp), op.gym, op.belt, op.degree, op.prog,
         ev."date", ev.pullouts_close_on, btrim(un.name),
         es.status
    from sides x
    join public.challenge_entries e on e.id = x.mine and e.student_id is not null and e.withdrawn_at is null
    join public.students s          on s.id = e.student_id and s.active is not false
    join public.events ev           on ev.id = x.event_id and ev.type = 'challenge_day'
    left join public.units un       on un.id = s.unit_id
    cross join lateral public.challenge_entry_profile(x.opp) op
    cross join lateral public.email_recipients_for_student(s.id, 'challenge') rc
    left join public.email_sends es
           on es.kind = 'challenge' and es.period_key = x.fight_id::text
          and es.student_id = s.id and lower(es.recipient_email::text) = rc.email
   where ev."date" >= (p_now at time zone 'Australia/Sydney')::date
     and (es.id is null or (es.status = 'failed' and es.error is distinct from 'sending'))
   order by ev."date", x.fight_id, rc.email
$function$;
revoke all on function public.challenge_email_candidates(timestamptz) from public, anon, authenticated;
grant execute on function public.challenge_email_candidates(timestamptz) to service_role;

drop function if exists public.challenge_invite_fight(uuid, uuid);
drop function if exists public.challenge_member_suggest(uuid, integer);
drop function if exists public._challenge_notify_invite(uuid, uuid, text);
drop function if exists public._challenge_invite_pending(uuid);
drop function if exists public._challenge_distance_core(text, text, integer, numeric, integer, numeric, text, text, integer, numeric, integer, numeric);

alter table public.challenge_entries
  drop column if exists invited_by,
  drop column if exists invited_at,
  drop column if exists invite_declined_at;

do $$
declare v_bad text;
begin
  select string_agg(p.proname, ', ') into v_bad from pg_proc p
   where p.pronamespace = 'public'::regnamespace and (p.proname, md5(p.prosrc)) not in (
     ('challenge_distance','a7fea6a95d0b9c9fa0f5ff1cb0b1f42f'), ('challenge_board','689d753a8dcdcb8e9b41b03588da6197'),
     ('challenge_my_status','13c41fbf91d7be3037d60b0b39e9ded5'), ('challenge_send_fights','bd29b8c1a372415cebb9807c58994eb8'),
     ('_challenge_pull_out','ef0a67b55dbf1ce9b11cd9754a6df75c'), ('challenge_email_candidates','dcfbc8831bce2215930b2578b490ba7f'))
     and p.proname in ('challenge_distance','challenge_board','challenge_my_status','challenge_send_fights',
                       '_challenge_pull_out','challenge_email_candidates');
  if v_bad is not null then raise exception '203 rollback: bodies differ: %', v_bad; end if;
  if to_regprocedure('public.challenge_member_suggest(uuid,integer)') is not null
     or to_regprocedure('public.challenge_invite_fight(uuid,uuid)') is not null
     or exists (select 1 from information_schema.columns where table_schema = 'public'
                  and table_name = 'challenge_entries' and column_name in ('invited_by','invited_at','invite_declined_at'))
     or not has_function_privilege('service_role', 'public.challenge_email_candidates(timestamptz)', 'execute')
     or has_function_privilege('authenticated', 'public.challenge_email_candidates(timestamptz)', 'execute') then
    raise exception '203 rollback: something is left';
  end if;
  raise notice '203 rolled back: 191 / 197 bodies (md5 checked), columns and new functions gone';
end $$;

commit;
