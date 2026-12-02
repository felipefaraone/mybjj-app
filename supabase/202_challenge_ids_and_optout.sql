-- 202_challenge_ids_and_optout
-- Challenge Day leftovers (database part).
--   A. Student ids for name links, ADULT MEMBERS ONLY (prog 'adult' and a student row;
--      a kid or a guest always gets null). Added at the END so existing readers work:
--        * challenge_fight_card(event): + a_student_id, b_student_id   (191's columns first)
--        * challenge_unmatched(event):  + student_id                    (191's columns first)
--        * fight_record(student):       each 'challenge' row + 'opponent_student_id'
--      Nothing else in the bodies changes: same gates, visibility, kid rules, order.
--      The two table functions change their return type, so they are dropped and made
--      again with the same grants (revoke public, anon; grant authenticated).
--   B. email_optouts.kind accepts 'challenge' (137 / 139's list + 'challenge').
--      challenge_email_candidates is NOT changed: it already reads its recipients from
--      email_recipients_for_student(s.id, 'challenge'), which drops an address with an
--      opt-out of kind in ('all', p_kind) (138). So 'challenge' and 'all' both remove a
--      recipient, and a 'challenge' opt-out touches no other kind. The preflight pins
--      both bodies by md5, so that stays true.
--
-- Backward compatible (Phase A): an app before this build ignores the new fields; the
-- email Edge Functions start signing 'challenge' only after this is applied.
-- One transaction. Re-runnable (the preflight accepts the old or the 202 bodies).
-- Verify: 202_challenge_ids_and_optout_verify.sql. Undo: 202_challenge_ids_and_optout_rollback.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight
-- ---------------------------------------------------------------------------
do $$
declare v text; v_vals text[];
begin
  select md5(prosrc) into v from pg_proc where oid = to_regprocedure('public.challenge_fight_card(uuid)');
  if v is distinct from '2ecd7f8e7f363a0f90a534665b100ec7' and v is distinct from '48b76b84c85a178c66a0226b2bcc26a3' then
    raise exception '202 preflight: challenge_fight_card is not 191''s body (md5 %)', v;
  end if;
  select md5(prosrc) into v from pg_proc where oid = to_regprocedure('public.challenge_unmatched(uuid)');
  if v is distinct from '09ed361b7a4783aaa45259a9d44bfc22' and v is distinct from 'd370064e0509f1be1f0ff770d38a0c8e' then
    raise exception '202 preflight: challenge_unmatched is not 191''s body (md5 %)', v;
  end if;
  select md5(prosrc) into v from pg_proc where oid = to_regprocedure('public.fight_record(uuid)');
  if v is distinct from 'd17e81ef8f5e623ba58dfb010260275a' and v is distinct from 'da40672b42ffe525431d140a3c23c4ee' then
    raise exception '202 preflight: fight_record is not 199''s body (md5 %)', v;
  end if;
  -- relied on, not changed
  select md5(prosrc) into v from pg_proc where oid = to_regprocedure('public.challenge_email_candidates(timestamptz)');
  if v is distinct from 'dcfbc8831bce2215930b2578b490ba7f' then
    raise exception '202 preflight: challenge_email_candidates is not 197''s body (md5 %)', v;
  end if;
  select md5(prosrc) into v from pg_proc where oid = to_regprocedure('public.email_recipients_for_student(uuid,text)');
  if v is distinct from '281643b742862f2c24777c2a7e9ebd8e' then
    raise exception '202 preflight: email_recipients_for_student is not the body this relies on (md5 %)', v;
  end if;
  select array_agg(m[1] order by m[1]) into v_vals
    from regexp_matches((select pg_get_constraintdef(oid) from pg_constraint
                          where conname = 'email_optouts_kind_check' and conrelid = 'public.email_optouts'::regclass),
                        '''([a-z_]+)''', 'g') m;
  if not (v_vals = array['all','mia','monthly_recap','trial'] or v_vals = array['all','challenge','mia','monthly_recap','trial']) then
    raise exception '202 preflight: email_optouts_kind_check is not 139''s list: %', v_vals;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- A. Student ids (adult members only)
-- ---------------------------------------------------------------------------
drop function public.challenge_fight_card(uuid);
create or replace function public.challenge_fight_card(p_event uuid)
returns table(fight_id uuid, bout_order integer, start_time time, billing text, prog text,
              a_name text, a_gym text, a_belt text, a_degree integer,
              b_name text, b_gym text, b_belt text, b_degree integer, is_mine boolean,
              a_student_id uuid, b_student_id uuid)                             -- 202
language sql stable security definer set search_path = public as $$
  select f.id, f.bout_order, f.start_time, f.billing, pa.prog,
         public._challenge_display_name(f.entry_a), pa.gym, pa.belt, pa.degree,
         public._challenge_display_name(f.entry_b), pb.gym, pb.belt, pb.degree,
         exists (select 1 from public._challenge_actable_students() m
                  where m.student_id = pa.student_id or m.student_id = pb.student_id),
         case when pa.prog = 'adult' and not pa.is_guest then pa.student_id end,   -- 202: adult members only
         case when pb.prog = 'adult' and not pb.is_guest then pb.student_id end
    from public.challenge_fights f
    join public.events ev on ev.id = f.event_id
    cross join lateral public.challenge_entry_profile(f.entry_a) pa
    cross join lateral public.challenge_entry_profile(f.entry_b) pb
   where f.event_id = p_event and ev.type = 'challenge_day'
     and (public.is_admin() or public.is_staff() or public.current_unit() = any(ev.unit_ids))
     and public.challenge_fight_status(f) = 'confirmed'
   order by f.bout_order nulls last, f.start_time nulls last
$$;

drop function public.challenge_unmatched(uuid);
create or replace function public.challenge_unmatched(p_event uuid)
returns table(entry_id uuid, name text, gym text, belt text, degree integer, prog text,
              student_id uuid)                                                   -- 202
language sql stable security definer set search_path = public as $$
  with ev as (select * from public.events where id = p_event and type = 'challenge_day'),
  me as (
    select a.student_id, s.prog
      from public._challenge_actable_students() a
      join public.students s on s.id = a.student_id, ev
     where s.unit_id = any(ev.unit_ids))
  select e.id, public._challenge_display_name(e.id), p.gym, p.belt, p.degree, p.prog,
         case when p.prog = 'adult' and not p.is_guest then p.student_id end   -- 202: adult members only
    from public.challenge_entries e
    join ev on ev.id = e.event_id
    cross join lateral public.challenge_entry_profile(e.id) p
   where e.withdrawn_at is null
     and p.prog in (select prog from me)
     and not exists (select 1 from me where me.student_id = e.student_id)
     and public.challenge_entry_status(e.id) in ('signed_up', 'looking_again')
   order by p.prog, 2
$$;

revoke all on function public.challenge_fight_card(uuid) from public, anon;
grant execute on function public.challenge_fight_card(uuid) to authenticated;
revoke all on function public.challenge_unmatched(uuid) from public, anon;
grant execute on function public.challenge_unmatched(uuid) to authenticated;

create or replace function public.fight_record(p_student uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid  uuid := auth.uid();
  v_prog text;
  v_ok   boolean := false;
  v_edit boolean := false;
  v_ch   jsonb;
  v_ot   jsonb;
  v_w    integer;
  v_l    integer;
  v_d    integer;
begin
  select s.prog into v_prog from public.students s where s.id = p_student;
  if not found then return null; end if;

  if v_uid is null then
    -- no caller: only from inside SECURITY DEFINER code (the TV). anon cannot EXECUTE.
    v_ok := v_prog = 'adult';
  elsif coalesce(public.current_status(), '') <> 'approved' then
    v_ok := false;
  else
    v_edit := exists (select 1 from public._challenge_actable_students() a where a.student_id = p_student);
    v_ok := v_edit
         or public.is_staff() or public.is_admin()
         or exists (select 1 from public.students s where s.id = p_student and s.user_id = v_uid)
         or exists (select 1 from public.guardianships g
                     where g.student_id = p_student and g.guardian_user_id = v_uid and g.status = 'active')
         or v_prog = 'adult';
  end if;
  if not v_ok then return null; end if;

  -- Challenge Day: confirmed fights with a result, on a closed day
  select coalesce(jsonb_agg(jsonb_build_object(
           'fight_id', q.fid, 'event_id', q.eid, 'date', q.d, 'event_title', q.title,
           'result', q.res, 'method', q.method, 'detail', q.detail, 'opponent', q.opp,
           'opponent_student_id', q.opp_sid)                                   -- 202
           order by q.d desc, q.fid), '[]'::jsonb)
    into v_ch
    from (
      select f.id as fid, ev.id as eid, ev."date" as d, ev.title as title,
             public.challenge_fight_outcome(f, me.id) as res, f.result_method as method, f.result_detail as detail,
             public._challenge_display_name(case when f.entry_a = me.id then f.entry_b else f.entry_a end) as opp,
             case when os.prog = 'adult' then os.id end as opp_sid               -- 202: adult members only
        from public.challenge_entries me
        join public.challenge_fights f on f.entry_a = me.id or f.entry_b = me.id
        join public.events ev on ev.id = f.event_id
        join public.challenge_entries oe on oe.id = case when f.entry_a = me.id then f.entry_b else f.entry_a end
        left join public.students os on os.id = oe.student_id                -- null for a guest
       where me.student_id = p_student
         and ev.type = 'challenge_day' and ev.challenge_closed_at is not null
         and public.challenge_fight_status(f) = 'confirmed'
         and f.result_method is not null
    ) q;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', m.id, 'date', m.fight_date, 'competition', m.competition,
           'opponent', m.opponent_name, 'result', m.result, 'method', m.method)
           order by m.fight_date desc, m.created_at desc, m.id), '[]'::jsonb)
    into v_ot
    from public.member_fights m
   where m.student_id = p_student;

  select count(*) filter (where x ->> 'result' = 'win'),
         count(*) filter (where x ->> 'result' = 'loss'),
         count(*) filter (where x ->> 'result' = 'draw')
    into v_w, v_l, v_d
    from jsonb_array_elements(v_ch || v_ot) x;

  return jsonb_build_object(
    'student_id', p_student, 'prog', v_prog, 'can_edit', v_edit,
    'wins', v_w, 'losses', v_l, 'draws', v_d, 'total', v_w + v_l + v_d,
    'challenge', v_ch, 'other', v_ot);
end $$;

-- ---------------------------------------------------------------------------
-- B. email_optouts.kind + 'challenge'
-- ---------------------------------------------------------------------------
alter table public.email_optouts drop constraint email_optouts_kind_check;
alter table public.email_optouts add constraint email_optouts_kind_check
  check (kind in ('all','monthly_recap','mia','trial','challenge'));          -- 202: + challenge

-- ---------------------------------------------------------------------------
-- Postflight
-- ---------------------------------------------------------------------------
do $$
begin
  if not has_function_privilege('authenticated', 'public.challenge_fight_card(uuid)', 'execute')
     or has_function_privilege('anon', 'public.challenge_fight_card(uuid)', 'execute')
     or not has_function_privilege('authenticated', 'public.challenge_unmatched(uuid)', 'execute')
     or has_function_privilege('anon', 'public.challenge_unmatched(uuid)', 'execute')
     or not has_function_privilege('authenticated', 'public.fight_record(uuid)', 'execute')
     or has_function_privilege('anon', 'public.fight_record(uuid)', 'execute') then
    raise exception '202 postflight: grants';
  end if;
  raise notice '202 applied: md5 fight_card %, unmatched %, fight_record %',
    (select md5(prosrc) from pg_proc where oid = 'public.challenge_fight_card(uuid)'::regprocedure),
    (select md5(prosrc) from pg_proc where oid = 'public.challenge_unmatched(uuid)'::regprocedure),
    (select md5(prosrc) from pg_proc where oid = 'public.fight_record(uuid)'::regprocedure);
end $$;

commit;
