-- 202_challenge_ids_and_optout_rollback.sql
-- Undo 202: the exact 191 / 199 bodies and grants, and 139's opt-out kinds.
-- ORDER: first deploy email-unsubscribe and trial-emails WITHOUT the 'challenge' kind
-- (they would write / sign a kind this constraint refuses), then run this.
-- Opt-outs of kind 'challenge' cannot stay under 139's constraint: they are DELETED
-- (a NOTICE says how many). Those people get Challenge Day emails again unless they
-- also opted out of 'all'.

begin;

do $$
declare n int;
begin
  select count(*) into n from public.email_optouts where kind = 'challenge';
  delete from public.email_optouts where kind = 'challenge';
  raise notice '202 rollback: % opt-out(s) of kind challenge deleted', n;
end $$;
alter table public.email_optouts drop constraint email_optouts_kind_check;
alter table public.email_optouts add constraint email_optouts_kind_check
  check (kind in ('all','monthly_recap','mia','trial'));

drop function public.challenge_fight_card(uuid);
create or replace function public.challenge_fight_card(p_event uuid)
returns table(fight_id uuid, bout_order integer, start_time time, billing text, prog text,
              a_name text, a_gym text, a_belt text, a_degree integer,
              b_name text, b_gym text, b_belt text, b_degree integer, is_mine boolean)
language sql stable security definer set search_path = public as $$
  select f.id, f.bout_order, f.start_time, f.billing, pa.prog,
         public._challenge_display_name(f.entry_a), pa.gym, pa.belt, pa.degree,
         public._challenge_display_name(f.entry_b), pb.gym, pb.belt, pb.degree,
         exists (select 1 from public._challenge_actable_students() m
                  where m.student_id = pa.student_id or m.student_id = pb.student_id)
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
returns table(entry_id uuid, name text, gym text, belt text, degree integer, prog text)
language sql stable security definer set search_path = public as $$
  with ev as (select * from public.events where id = p_event and type = 'challenge_day'),
  me as (
    select a.student_id, s.prog
      from public._challenge_actable_students() a
      join public.students s on s.id = a.student_id, ev
     where s.unit_id = any(ev.unit_ids))
  select e.id, public._challenge_display_name(e.id), p.gym, p.belt, p.degree, p.prog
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
           'result', q.res, 'method', q.method, 'detail', q.detail, 'opponent', q.opp)
           order by q.d desc, q.fid), '[]'::jsonb)
    into v_ch
    from (
      select f.id as fid, ev.id as eid, ev."date" as d, ev.title as title,
             public.challenge_fight_outcome(f, me.id) as res, f.result_method as method, f.result_detail as detail,
             public._challenge_display_name(case when f.entry_a = me.id then f.entry_b else f.entry_a end) as opp
        from public.challenge_entries me
        join public.challenge_fights f on f.entry_a = me.id or f.entry_b = me.id
        join public.events ev on ev.id = f.event_id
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

do $$
begin
  if (select md5(prosrc) from pg_proc where oid = 'public.challenge_fight_card(uuid)'::regprocedure) <> '2ecd7f8e7f363a0f90a534665b100ec7'
     or (select md5(prosrc) from pg_proc where oid = 'public.challenge_unmatched(uuid)'::regprocedure) <> '09ed361b7a4783aaa45259a9d44bfc22'
     or (select md5(prosrc) from pg_proc where oid = 'public.fight_record(uuid)'::regprocedure) <> 'd17e81ef8f5e623ba58dfb010260275a' then
    raise exception '202 rollback: a restored body does not match its md5';
  end if;
  if not has_function_privilege('authenticated', 'public.challenge_fight_card(uuid)', 'execute')
     or has_function_privilege('anon', 'public.challenge_fight_card(uuid)', 'execute')
     or not has_function_privilege('authenticated', 'public.challenge_unmatched(uuid)', 'execute')
     or has_function_privilege('anon', 'public.challenge_unmatched(uuid)', 'execute') then
    raise exception '202 rollback: grants';
  end if;
  raise notice '202 rolled back: 191 / 199 bodies (md5 checked), 139 opt-out kinds';
end $$;

commit;
