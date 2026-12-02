-- 203_challenge_invites
-- Challenge Day matchmaking with members who have not signed up (staff only; mock k0-k3).
--
--   A. challenge_entries gains invited_by (uuid, users, on delete set null), invited_at and
--      invite_declined_at (timestamptz). Set only by challenge_invite_fight / a declined
--      invitation. Entries added before, or through "Add someone", stay null (no invite).
--   B. _challenge_distance_core(...): 191's distance formula as ONE source. challenge_distance
--      (entries, same results) and challenge_member_suggest (profiles) both call it.
--   C. _challenge_invite_pending(entry): invited, not declined, not withdrawn, never answered a
--      fight. After a confirm the entry is ordinary for good.
--   D. challenge_member_suggest(p_entry, p_limit default 10), staff only: active members of the
--      event's gyms, same programme, a 'present' attendance in the last 56 days (Sydney), no
--      entry of any state on this event (a declined invitation included), not the entry's own
--      student. Kids as "First L.", no photo field at all. Ordered by distance, then name.
--   E. challenge_invite_fight(p_entry, p_student), staff only: 191's challenge_add_student, the
--      invite stamp, 191's challenge_create_fight. Returns the draft fight id.
--   F. _challenge_notify_invite: "Challenge Day invite" / "A coach thinks you'd be a good match
--      for <opponent>. Want to fight?" (a guardian reads the child's first name).
--   G. challenge_send_fights: an invited side gets F instead of "you have an opponent".
--   H. _challenge_pull_out (respond 'declined', withdraw, staff pull out): an open invitation
--      leaves the event: its fight is CANCELLED (no reason, no late mark, off the card), the
--      opponent is notified and looking again as after any pull out, the entry is withdrawn with
--      invite_declined_at. The entry is NOT deleted: the fight's entry_a / entry_b cascade, and
--      the opponent's looking_again (challenge_entry_status) is read from that fight.
--   I. challenge_board: entries gain 'invited' (at the end); declined invitations are left out.
--   J. challenge_my_status: people gain 'invited' (at the end); a declined invitation, or one
--      whose fight was not sent yet, reads as no entry.
--   K. challenge_email_candidates: rows gain is_invite boolean (at the END; drop + create,
--      197's grants: service_role only).
--
-- Additive, backward compatible: the app before this build ignores the new fields and never
-- calls D / E. One transaction. Re-runnable (each replaced body: 191/197's md5 or 203's).
-- Verify: 203_challenge_invites_verify.sql. Undo: 203_challenge_invites_rollback.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight
-- ---------------------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.challenge_add_student(uuid,uuid,integer,integer,date)') is null
     or to_regprocedure('public.challenge_create_fight(uuid,uuid,uuid)') is null
     or to_regprocedure('public.challenge_entry_profile(uuid)') is null
     or to_regprocedure('public._challenge_notify_fighter(uuid,text,uuid,text,text,text)') is null
     or to_regprocedure('public._challenge_notify_staff(uuid,text,uuid,text,text)') is null
     or to_regprocedure('public._competition_notify_recipients(uuid)') is null
     or to_regclass('public.attendance') is null then
    raise exception '203 preflight: 191 / 154 pieces missing';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public'
                  and table_name = 'events' and column_name = 'challenge_closed_at') then
    raise exception '203 preflight: events.challenge_closed_at missing (apply 199 first)';
  end if;
  if md5((select prosrc from pg_proc where oid = 'public.challenge_distance(uuid,uuid)'::regprocedure)) not in ('a7fea6a95d0b9c9fa0f5ff1cb0b1f42f', '558f3fb2dff92fbbb7c107079d6713ba') then
    raise exception '203 preflight: challenge_distance is not the expected body (191/197, or 203)';
  end if;
  if md5((select prosrc from pg_proc where oid = 'public.challenge_board(uuid)'::regprocedure)) not in ('689d753a8dcdcb8e9b41b03588da6197', 'f8740426d451692d6ec40a1d2fcfbd66') then
    raise exception '203 preflight: challenge_board is not the expected body (191/197, or 203)';
  end if;
  if md5((select prosrc from pg_proc where oid = 'public.challenge_my_status(uuid)'::regprocedure)) not in ('13c41fbf91d7be3037d60b0b39e9ded5', '130741a2ae555efae949418baec6b9b6') then
    raise exception '203 preflight: challenge_my_status is not the expected body (191/197, or 203)';
  end if;
  if md5((select prosrc from pg_proc where oid = 'public.challenge_send_fights(uuid,uuid[])'::regprocedure)) not in ('bd29b8c1a372415cebb9807c58994eb8', 'f7a92412f183eb964ef9eaa567816f12') then
    raise exception '203 preflight: challenge_send_fights is not the expected body (191/197, or 203)';
  end if;
  if md5((select prosrc from pg_proc where oid = 'public._challenge_pull_out(uuid,text,uuid)'::regprocedure)) not in ('ef0a67b55dbf1ce9b11cd9754a6df75c', 'b1d6b5cd21d1470f96157785e2854c6e') then
    raise exception '203 preflight: _challenge_pull_out is not the expected body (191/197, or 203)';
  end if;
  if md5((select prosrc from pg_proc where oid = 'public.challenge_email_candidates(timestamptz)'::regprocedure)) not in ('dcfbc8831bce2215930b2578b490ba7f', '1348920288fee408cdd0f473a8dffb8d') then
    raise exception '203 preflight: challenge_email_candidates is not the expected body (191/197, or 203)';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- A. Columns
-- ---------------------------------------------------------------------------
alter table public.challenge_entries
  add column if not exists invited_by uuid references public.users(id) on delete set null,
  add column if not exists invited_at timestamptz,
  add column if not exists invite_declined_at timestamptz;

-- ---------------------------------------------------------------------------
-- B. Distance, one source
-- ---------------------------------------------------------------------------
-- 191's formula, ONE source for entries (challenge_distance) and members not signed up
-- (challenge_member_suggest): belt rank x10 + stripes (max 4) x2, 1 per kg, 1 per year
-- (3 for kids, by the first side's programme), 1 per 4 cm; a missing value costs
-- 20 / 15 / 6 / 4.
create or replace function public._challenge_distance_core(
  a_prog text, a_belt text, a_degree integer, a_weight numeric, a_age integer, a_height numeric,
  b_prog text, b_belt text, b_degree integer, b_weight numeric, b_age integer, b_height numeric)
returns numeric language sql stable security definer set search_path = public as $$
  select
      coalesce(abs( (public.challenge_belt_rank(a_belt,a_prog)*10 + least(a_degree,4)*2)
                  - (public.challenge_belt_rank(b_belt,b_prog)*10 + least(b_degree,4)*2))::numeric, 20)
    + coalesce(abs(a_weight - b_weight)::numeric, 15)
    + coalesce(abs(a_age - b_age)::numeric * case when a_prog = 'kids' then 3 else 1 end, 6)
    + coalesce(abs(a_height - b_height)::numeric / 4, 4)
$$;
revoke all on function public._challenge_distance_core(text, text, integer, numeric, integer, numeric, text, text, integer, numeric, integer, numeric) from public, anon, authenticated;

create or replace function public.challenge_distance(p_a uuid, p_b uuid)
returns numeric language sql stable security definer set search_path = public as $$
  with a as (select * from public.challenge_entry_profile(p_a)),
       b as (select * from public.challenge_entry_profile(p_b))
  select public._challenge_distance_core(a.prog, a.belt, a.degree, a.weight_kg, a.age, a.height_cm,
                                         b.prog, b.belt, b.degree, b.weight_kg, b.age, b.height_cm)
  from a, b
$$;

-- ---------------------------------------------------------------------------
-- C. Open invitation
-- ---------------------------------------------------------------------------
-- An invitation still open: added through challenge_invite_fight, not declined, not
-- withdrawn, and the entry never answered a fight (a confirm, or a pull out after one).
-- Once it confirms it is an ordinary entry for good.
create or replace function public._challenge_invite_pending(p_entry uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select e.invited_at is not null and e.invite_declined_at is null and e.withdrawn_at is null
       and not exists (select 1 from public.challenge_fights f
                        where (f.entry_a = e.id and f.a_response in ('confirmed','declined'))
                           or (f.entry_b = e.id and f.b_response in ('confirmed','declined')))
      from public.challenge_entries e where e.id = p_entry), false)
$$;
revoke all on function public._challenge_invite_pending(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- D. Members not signed up
-- ---------------------------------------------------------------------------
create or replace function public.challenge_member_suggest(p_entry uuid, p_limit integer default 10)
returns table(student_id uuid, name text, gym text, belt text, degree integer, prog text,
              weight_kg numeric, height_cm numeric, age integer, distance numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare me record; v_units uuid[]; v_today date := (now() at time zone 'Australia/Sydney')::date;
begin
  perform public._challenge_require_staff();
  select * into me from public.challenge_entry_profile(p_entry);
  if me.entry_id is null or me.withdrawn then return; end if;
  select ev.unit_ids into v_units from public.events ev where ev.id = me.event_id and ev.type = 'challenge_day';
  return query
    with c as (
      select s.id as sid,
             case when s.prog = 'kids' then          -- 191's _challenge_display_name rule
               coalesce(nullif(btrim(s.first_name),''), split_part(btrim(s.full_name),' ',1))
               || case when position(' ' in btrim(s.full_name)) > 0
                       then ' ' || upper(left(regexp_replace(btrim(s.full_name), '^.*\s', ''), 1)) || '.'
                       else '' end
             else coalesce(nullif(btrim(s.full_name),''), btrim(s.first_name)) end as nm,
             u.name as gym, s.belt, coalesce(s.degree, 0) as deg, s.prog,
             s.weight_kg::numeric as w, s.height_cm::numeric as h,
             date_part('year', age(s.date_of_birth))::int as yrs
        from public.students s
        left join public.units u on u.id = s.unit_id
       where s.active is not false
         and s.unit_id = any(v_units)
         and s.prog = me.prog
         and s.id is distinct from me.student_id
         and not exists (select 1 from public.challenge_entries e2
                          where e2.event_id = me.event_id and e2.student_id = s.id)
         and exists (select 1 from public.attendance a
                      where a.student_id = s.id and a.status = 'present'
                        and a.class_date between v_today - 56 and v_today)
    )
    select c.sid, c.nm, c.gym, c.belt, c.deg, c.prog, c.w, c.h, c.yrs,
           public._challenge_distance_core(me.prog, me.belt, me.degree, me.weight_kg, me.age, me.height_cm,
                                           c.prog, c.belt, c.deg, c.w, c.yrs, c.h)
      from c
     order by 10, 2
     limit least(greatest(coalesce(p_limit, 10), 0), 50);
end $$;
revoke all on function public.challenge_member_suggest(uuid, integer) from public, anon;
grant execute on function public.challenge_member_suggest(uuid, integer) to authenticated;

-- ---------------------------------------------------------------------------
-- E. Invite = add + draft fight
-- ---------------------------------------------------------------------------
create or replace function public.challenge_invite_fight(p_entry uuid, p_student uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare me record; v_ev public.events%rowtype; v_s public.students%rowtype; v_new uuid;
begin
  perform public._challenge_require_staff();
  perform 1 from public.challenge_entries where id = p_entry for update;
  select * into me from public.challenge_entry_profile(p_entry);
  if me.entry_id is null then raise exception 'Sign up not found'; end if;
  if me.withdrawn then raise exception 'They pulled out of this Challenge Day'; end if;
  select * into v_ev from public.events where id = me.event_id and type = 'challenge_day';
  if not found then raise exception 'This is not a Challenge Day event'; end if;
  if v_ev.challenge_closed_at is not null then raise exception 'This Challenge Day is closed'; end if;
  if exists (select 1 from public.challenge_fights f
              where (f.entry_a = p_entry or f.entry_b = p_entry) and public.challenge_fight_is_live(f)) then
    raise exception '% already has a fight', public._challenge_display_name(p_entry);
  end if;
  select * into v_s from public.students where id = p_student;
  if not found or v_s.active is false then raise exception 'Member not found'; end if;
  if v_s.prog is distinct from me.prog then raise exception 'Adults fight adults and kids fight kids'; end if;
  if exists (select 1 from public.challenge_entries e where e.event_id = me.event_id and e.student_id = p_student) then
    raise exception 'They are already in this Challenge Day''s sign ups';
  end if;

  -- 191's staff add (gym check, profile snapshot), then marked as an invitation
  v_new := public.challenge_add_student(me.event_id, p_student);
  update public.challenge_entries set invited_by = auth.uid(), invited_at = now() where id = v_new;
  -- 191's draft fight (end of the order; the fight guard checks event, group, one live fight each)
  return public.challenge_create_fight(me.event_id, p_entry, v_new);
end $$;
revoke all on function public.challenge_invite_fight(uuid, uuid) from public, anon;
grant execute on function public.challenge_invite_fight(uuid, uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- F. Invite notification
-- ---------------------------------------------------------------------------
-- The invitation's notification: 191's _challenge_notify_fighter with the invite words,
-- whose body differs for a guardian (the child's first name).
create or replace function public._challenge_notify_invite(p_entry uuid, p_fight uuid, p_opponent text)
returns void language plpgsql security definer set search_path = public as $$
declare r record; v_student uuid; v_first text;
  -- a kid's display name ends in "L." already: no second full stop
  v_opp text := coalesce(nullif(btrim(p_opponent), ''), 'an opponent');
  v_opp_end text := v_opp || case when right(v_opp, 1) = '.' then '' else '.' end;
begin
  select e.student_id, coalesce(nullif(btrim(s.first_name),''), split_part(btrim(s.full_name),' ',1))
    into v_student, v_first
    from public.challenge_entries e left join public.students s on s.id = e.student_id
   where e.id = p_entry;
  if v_student is null then return; end if;
  for r in select * from public._competition_notify_recipients(v_student) loop
    begin
      perform public.create_notification(
        r.user_id, 'challenge_opponent_found', 'Challenge Day invite',
        case when r.is_guardian
          then 'A coach thinks ' || coalesce(v_first, 'your child') || ' would be a good match for '
               || v_opp_end || ' Want ' || coalesce(v_first, 'them') || ' to fight?'
          else 'A coach thinks you''d be a good match for ' || v_opp_end || ' Want to fight?' end,
        'challenge_fight', p_fight,
        jsonb_build_object('fight_id', p_fight, 'entry_id', p_entry, 'student_id', v_student), false);
    exception when others then
      raise warning 'challenge notify (invite) failed: %', sqlerrm;
    end;
  end loop;
end $$;
revoke all on function public._challenge_notify_invite(uuid, uuid, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- G. Send: invite words for an invited side (191's body + the branch)
-- ---------------------------------------------------------------------------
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
    if public._challenge_invite_pending(f.entry_a) then                   -- 203: invited side
      perform public._challenge_notify_invite(f.entry_a, f.id, public._challenge_display_name(f.entry_b));
    else
    perform public._challenge_notify_fighter(f.entry_a, 'challenge_opponent_found', f.id,
      'Challenge Day: you have an opponent', '{name} has a Challenge Day opponent',
      'vs ' || public._challenge_display_name(f.entry_b) || coalesce(' from ' || pb.gym, '') || '. Confirm in the app.');
    end if;
    if public._challenge_invite_pending(f.entry_b) then                   -- 203: invited side
      perform public._challenge_notify_invite(f.entry_b, f.id, public._challenge_display_name(f.entry_a));
    else
    perform public._challenge_notify_fighter(f.entry_b, 'challenge_opponent_found', f.id,
      'Challenge Day: you have an opponent', '{name} has a Challenge Day opponent',
      'vs ' || public._challenge_display_name(f.entry_a) || coalesce(' from ' || pa.gym, '') || '. Confirm in the app.');
    end if;
    n := n + 1;
  end loop;
  return n;
end $function$;

-- ---------------------------------------------------------------------------
-- H. Pull out: an open invitation leaves the event (191's body + the branch)
-- ---------------------------------------------------------------------------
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
  v_other_inv uuid;
begin
  select * into v_e from public.challenge_entries where id = p_entry for update;
  if not found or v_e.withdrawn_at is not null then return; end if;
  select * into v_ev from public.events where id = v_e.event_id;
  v_late := v_ev.pullouts_close_on is not null
            and (now() at time zone 'Australia/Sydney')::date > v_ev.pullouts_close_on;
  v_name := public._challenge_display_name(p_entry);

  -- 203: an invitation never accepted. Leaving removes the entry from the event (every
  -- reader skips a withdrawn entry with invite_declined_at): the fight is cancelled, not
  -- pulled out (no reason, no late mark, off the card); the opponent is looking again as
  -- after any pull out (challenge_entry_status reads a sent-then-cancelled fight so).
  if public._challenge_invite_pending(p_entry) then
    select * into f from public.challenge_fights x
     where (x.entry_a = p_entry or x.entry_b = p_entry) and public.challenge_fight_is_live(x)
     limit 1 for update;
    if found then
      v_fight := f.id;
      update public.challenge_fights set state = 'cancelled', updated_by = p_actor where id = f.id;
      if f.state <> 'draft' then
        v_other_inv := case when f.entry_a = p_entry then f.entry_b else f.entry_a end;
        perform public._challenge_notify_fighter(v_other_inv, 'challenge_looking_again', f.id,
          'Your Challenge Day opponent pulled out', '{name}''s Challenge Day opponent pulled out',
          'A coach is finding you someone new.');
      end if;
    end if;
    update public.challenge_entries
       set withdrawn_at = now(), withdrawn_by = p_actor, withdraw_reason = null, invite_declined_at = now()
     where id = p_entry;
    perform public._challenge_notify_staff(v_e.event_id, 'challenge_pull_out', v_fight,
      v_name || ' declined the Challenge Day invite', coalesce(v_reason, 'No reason given'));
    return;
  end if;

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

-- ---------------------------------------------------------------------------
-- I. Board (191's body + 'invited', declined invitations left out)
-- ---------------------------------------------------------------------------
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
                         where (f.entry_a = e.id or f.entry_b = e.id) and public.challenge_fight_is_live(f) limit 1),
      'invited', public._challenge_invite_pending(e.id)                                   -- 203
    ) as x
    from public.challenge_entries e
    left join public.students s on s.id = e.student_id
    cross join lateral public.challenge_entry_profile(e.id) p
    where e.event_id = p_event
      and not (e.invite_declined_at is not null and e.withdrawn_at is not null)          -- 203: declined invite = absent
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

-- ---------------------------------------------------------------------------
-- J. My status (191's body + 'invited', hidden invitations)
-- ---------------------------------------------------------------------------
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
  v_inv boolean;
begin
  select * into v_ev from public.events where id = p_event and type = 'challenge_day';
  if not found then return null; end if;

  for r in
    select a.student_id, a.via, s.full_name, s.first_name, s.prog, s.weight_kg, s.height_cm, s.date_of_birth
      from public._challenge_actable_students() a
      join public.students s on s.id = a.student_id
     where s.unit_id = any(v_ev.unit_ids)
  loop
    v_entry := null; v_status := null; v_fight := null; v_inv := false;
    select e.id into v_entry from public.challenge_entries e where e.event_id = p_event and e.student_id = r.student_id
       and not (e.invite_declined_at is not null and e.withdrawn_at is not null);          -- 203: declined invite = absent
    -- 203: an invitation nobody was told about yet (its fight still a draft) is not shown
    if v_entry is not null and public._challenge_invite_pending(v_entry) then
      v_inv := true;
      if not exists (select 1 from public.challenge_fights x
                      where (x.entry_a = v_entry or x.entry_b = v_entry) and x.state = 'sent') then
        v_entry := null; v_inv := false;
      end if;
    end if;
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
      'fight', v_fight,
      'invited', v_inv));                                                                  -- 203
  end loop;

  return jsonb_build_object(
    'event_id', p_event,
    'signups_close_on', v_ev.signups_close_on,
    'pullouts_close_on', v_ev.pullouts_close_on,
    'signups_open', v_today <= v_ev.signups_close_on,
    'people', v_people);
end $function$;

-- ---------------------------------------------------------------------------
-- K. Email candidates (197's body + is_invite at the end)
-- ---------------------------------------------------------------------------
drop function if exists public.challenge_email_candidates(timestamptz);
CREATE FUNCTION public.challenge_email_candidates(p_now timestamp with time zone)
 RETURNS TABLE(fight_id uuid, entry_id uuid, student_id uuid, event_id uuid, period_key text, recipient text, recipient_name text, is_guardian boolean, first_name text, opponent_name text, opponent_gym text, opponent_belt text, opponent_degree integer, opponent_prog text, event_date date, pullouts_close_on date, unit_name text, attempt_status text, is_invite boolean)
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
         es.status,
         public._challenge_invite_pending(e.id)                                           -- 203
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

-- ---------------------------------------------------------------------------
-- Postflight
-- ---------------------------------------------------------------------------
do $$
declare v text := '';
begin
  if not has_function_privilege('authenticated', 'public.challenge_member_suggest(uuid,integer)', 'execute')
     or has_function_privilege('anon', 'public.challenge_member_suggest(uuid,integer)', 'execute')
     or not has_function_privilege('authenticated', 'public.challenge_invite_fight(uuid,uuid)', 'execute')
     or has_function_privilege('anon', 'public.challenge_invite_fight(uuid,uuid)', 'execute')
     or has_function_privilege('authenticated', 'public._challenge_invite_pending(uuid)', 'execute')
     or has_function_privilege('authenticated', 'public._challenge_notify_invite(uuid,uuid,text)', 'execute')
     or not has_function_privilege('service_role', 'public.challenge_email_candidates(timestamptz)', 'execute')
     or has_function_privilege('authenticated', 'public.challenge_email_candidates(timestamptz)', 'execute')
     or has_function_privilege('anon', 'public.challenge_email_candidates(timestamptz)', 'execute') then
    raise exception '203 postflight: grants wrong';
  end if;
  select string_agg(p.proname || ' ' || md5(p.prosrc), ', ' order by p.proname) into v
    from pg_proc p where p.pronamespace = 'public'::regnamespace
     and p.proname in ('challenge_distance','challenge_board','challenge_my_status','challenge_send_fights',
                       '_challenge_pull_out','challenge_email_candidates');
  raise notice '203 applied: %', v;
end $$;

commit;
