-- 204_challenge_same_sex
-- Challenge Day matching rule (head instructor): "Never adults or teens cross gender, but kids yes."
--
--   A. challenge_entries.guest_gender (text, null): a guest's sex. Written only by
--      challenge_add_guest / challenge_update_entry as 'Male' / 'Female' / null.
--   B. _challenge_gender_norm(text): trim + lower; 'male' / 'm' -> 'male', 'female' / 'f' -> 'female',
--      anything else ('Other', 'Prefer not to say', empty) -> null (not set).
--   C. _challenge_sex_ok(a_gender, a_age, a_prog, b_gender, b_age, b_prog): THE rule, one SQL source.
--      Twin of index.html _cdSexOk (keep both in step).
--        * either side not set -> true (the coach decides)
--        * same -> true
--        * different -> true only when BOTH are kids (prog 'kids') under 13; a kid with no
--          age counts as under 13. A teen is 13 or more in any programme.
--   D. challenge_entry_profile gains gender at the END (members: students.gender, guests:
--      guest_gender; raw text). Drop + create (return type), 191's grants (nobody but the owner).
--   E. challenge_suggest and challenge_member_suggest leave out candidates the rule refuses, and
--      gain gender at the END. Drop + create, 191/203's grants (authenticated, staff checked inside).
--   F. challenge_create_fight and challenge_invite_fight refuse a pair the rule refuses:
--      'Adults and teens are only matched with the same sex.' Fights that exist are not touched
--      (the fight guard is unchanged: sending, confirming, results all work as before).
--   G. challenge_add_guest gains p_gender (default null) at the END.
--   H. challenge_update_entry gains p_gender (default null = unchanged, '' = not set,
--      'Male' / 'Female'). A member's goes to students.gender, a guest's to guest_gender.
--   I. challenge_board entries gain 'gender' (at the end), for the Edit details select.
--
-- Backward compatible: the app before this build ignores the new fields; its calls of
-- challenge_add_guest / challenge_update_entry (named arguments, no p_gender) resolve to the
-- new signatures and leave gender alone. One transaction. Re-runnable (each replaced body:
-- 203's md5 or 204's). Verify: 204_challenge_same_sex_verify.sql. Undo: 204_challenge_same_sex_rollback.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight
-- ---------------------------------------------------------------------------
do $$
declare
  f record;
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public'
                  and table_name = 'challenge_entries' and column_name = 'invited_at') then
    raise exception '204 preflight: apply 203 first';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public'
                  and table_name = 'students' and column_name = 'gender') then
    raise exception '204 preflight: students.gender missing';
  end if;
  for f in
    select * from (values
      ('challenge_entry_profile(uuid)',                                                 'aaae83d1662dbc304994b0585c819aa9', 'cb67bbd09ee32957b2e0446dce210190'),
      ('challenge_suggest(uuid)',                                                       'a702eec2197ea3db61fc277381a2ee84', 'f0770af26ee5797dccd0ff14ed503abb'),
      ('challenge_member_suggest(uuid,integer)',                                        '35ad2010f0485f3378a1f8f57d9761ef', 'f729e53eb5696c8a8aafd8f0dd76d6bb'),
      ('challenge_create_fight(uuid,uuid,uuid)',                                        'b63ffc5fe94adb850702e8b054a9d6c5', 'b11448a3af7bbc5edb7804b5d8e3ca55'),
      ('challenge_invite_fight(uuid,uuid)',                                             '96135a473f51d12ad8a5ab38fd1feef6', '3ebb2f1a46b49d569321df1f252c4a37'),
      ('challenge_board(uuid)',                                                         'f8740426d451692d6ec40a1d2fcfbd66', '3701425e6d52dc7214659fd38acb7e7f')
    ) v(sig, old_md5, new_md5)
  loop
    if to_regprocedure('public.' || f.sig) is null
       or md5((select prosrc from pg_proc where oid = to_regprocedure('public.' || f.sig))) not in (f.old_md5, f.new_md5) then
      raise exception '204 preflight: % is not the expected body (203, or 204)', f.sig;
    end if;
  end loop;
  -- the two whose signature changes: 203's (old) or 204's (new) must be there
  if not (   (to_regprocedure('public.challenge_add_guest(uuid,text,text,text,text,integer,integer,integer,integer)') is not null
              and md5((select prosrc from pg_proc where oid = to_regprocedure('public.challenge_add_guest(uuid,text,text,text,text,integer,integer,integer,integer)'))) = '2a8b3e27dc72ebe25008acd0313da9cb')
          or (to_regprocedure('public.challenge_add_guest(uuid,text,text,text,text,integer,integer,integer,integer,text)') is not null
              and md5((select prosrc from pg_proc where oid = to_regprocedure('public.challenge_add_guest(uuid,text,text,text,text,integer,integer,integer,integer,text)'))) = '5b685dea2a2aa321bad20b38c57d9a3d')) then
    raise exception '204 preflight: challenge_add_guest is not the expected body (203, or 204)';
  end if;
  if not (   (to_regprocedure('public.challenge_update_entry(uuid,integer,integer)') is not null
              and md5((select prosrc from pg_proc where oid = to_regprocedure('public.challenge_update_entry(uuid,integer,integer)'))) = 'ce75403dbeb0ed0fe144871e30a48bd2')
          or (to_regprocedure('public.challenge_update_entry(uuid,integer,integer,text)') is not null
              and md5((select prosrc from pg_proc where oid = to_regprocedure('public.challenge_update_entry(uuid,integer,integer,text)'))) = '8f8d0679dc8fb4cdbbd7e950a73e1a0a')) then
    raise exception '204 preflight: challenge_update_entry is not the expected body (203, or 204)';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- A. A guest's sex
-- ---------------------------------------------------------------------------
alter table public.challenge_entries add column if not exists guest_gender text;

-- ---------------------------------------------------------------------------
-- B. / C. The rule (twin: index.html _cdSexNorm / _cdSexOk)
-- ---------------------------------------------------------------------------
create or replace function public._challenge_gender_norm(p text)
returns text language sql immutable set search_path = public as $$
  select case lower(btrim(coalesce(p, '')))
           when 'male' then 'male' when 'm' then 'male'
           when 'female' then 'female' when 'f' then 'female'
         end
$$;
revoke all on function public._challenge_gender_norm(text) from public, anon, authenticated;

create or replace function public._challenge_sex_ok(
  a_gender text, a_age integer, a_prog text, b_gender text, b_age integer, b_prog text)
returns boolean language sql immutable set search_path = public as $$
  select case
           when public._challenge_gender_norm(a_gender) is null
             or public._challenge_gender_norm(b_gender) is null then true          -- not set: the coach decides
           when public._challenge_gender_norm(a_gender) = public._challenge_gender_norm(b_gender) then true
           else coalesce(a_prog = 'kids' and b_prog = 'kids'                     -- kids under 13 (no age = under 13)
                         and coalesce(a_age, 0) < 13 and coalesce(b_age, 0) < 13, false)
         end
$$;
revoke all on function public._challenge_sex_ok(text, integer, text, text, integer, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- D. challenge_entry_profile + gender (at the end)
-- ---------------------------------------------------------------------------
drop function if exists public.challenge_entry_profile(uuid);
create function public.challenge_entry_profile(p_entry uuid)
returns table(entry_id uuid, event_id uuid, student_id uuid, is_guest boolean, prog text, belt text,
              degree integer, age integer, weight_kg integer, height_cm integer, gym text, unit_id uuid,
              withdrawn boolean, gender text)
language sql stable security definer set search_path = public as $$
  select e.id, e.event_id, e.student_id, (e.student_id is null),
         coalesce(s.prog, e.guest_prog),
         coalesce(s.belt, e.guest_belt),
         coalesce(s.degree, e.guest_degree, 0),
         case when s.id is not null then date_part('year', age(s.date_of_birth))::int else e.guest_age end,
         coalesce(e.weight_kg, s.weight_kg),
         coalesce(e.height_cm, s.height_cm),
         coalesce(u.name, e.guest_gym),
         s.unit_id,
         (e.withdrawn_at is not null),
         case when s.id is not null then s.gender else e.guest_gender end                    -- 204
    from public.challenge_entries e
    left join public.students s on s.id = e.student_id
    left join public.units u on u.id = s.unit_id
   where e.id = p_entry
$$;
revoke all on function public.challenge_entry_profile(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- E. Suggestions leave out what the rule refuses; + gender (at the end)
-- ---------------------------------------------------------------------------
drop function if exists public.challenge_suggest(uuid);
create function public.challenge_suggest(p_entry uuid)
returns table(entry_id uuid, name text, gym text, belt text, degree integer, prog text, age integer,
              weight_kg integer, height_cm integer, distance numeric, gender text)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare me record;
begin
  perform public._challenge_require_staff();
  select * into me from public.challenge_entry_profile(p_entry);
  if me.entry_id is null then return; end if;
  return query
    select e.id, coalesce(nullif(btrim(s.full_name),''), btrim(e.guest_name)),
           p.gym, p.belt, p.degree, p.prog, p.age, p.weight_kg, p.height_cm,
           public.challenge_distance(p_entry, e.id),
           p.gender
      from public.challenge_entries e
      left join public.students s on s.id = e.student_id
      cross join lateral public.challenge_entry_profile(e.id) p
     where e.event_id = me.event_id and e.id <> p_entry and e.withdrawn_at is null
       and p.prog = me.prog
       and public._challenge_sex_ok(me.gender, me.age, me.prog, p.gender, p.age, p.prog)       -- 204
       and not exists (select 1 from public.challenge_fights f
                        where (f.entry_a = e.id or f.entry_b = e.id) and public.challenge_fight_is_live(f))
     order by 10, 2;
end $$;
revoke all on function public.challenge_suggest(uuid) from public, anon;
grant execute on function public.challenge_suggest(uuid) to authenticated;

drop function if exists public.challenge_member_suggest(uuid, integer);
create function public.challenge_member_suggest(p_entry uuid, p_limit integer default 10)
returns table(student_id uuid, name text, gym text, belt text, degree integer, prog text,
              weight_kg numeric, height_cm numeric, age integer, distance numeric, gender text)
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
             date_part('year', age(s.date_of_birth))::int as yrs,
             s.gender as g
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
                                           c.prog, c.belt, c.deg, c.w, c.yrs, c.h),
           c.g
      from c
     where public._challenge_sex_ok(me.gender, me.age, me.prog, c.g, c.yrs, c.prog)             -- 204
     order by 10, 2
     limit least(greatest(coalesce(p_limit, 10), 0), 50);
end $$;
revoke all on function public.challenge_member_suggest(uuid, integer) from public, anon;
grant execute on function public.challenge_member_suggest(uuid, integer) to authenticated;

-- ---------------------------------------------------------------------------
-- F. Create and invite refuse what the rule refuses
-- ---------------------------------------------------------------------------
create or replace function public.challenge_create_fight(p_event uuid, p_entry_a uuid, p_entry_b uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; pa record; pb record;
begin
  perform public._challenge_require_staff();
  -- 204: the same-sex rule (a missing entry is left to the fight guard's message)
  select * into pa from public.challenge_entry_profile(p_entry_a);
  select * into pb from public.challenge_entry_profile(p_entry_b);
  if pa.entry_id is not null and pb.entry_id is not null
     and not public._challenge_sex_ok(pa.gender, pa.age, pa.prog, pb.gender, pb.age, pb.prog) then
    raise exception 'Adults and teens are only matched with the same sex.';
  end if;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, bout_order, created_by, updated_by)
  values (p_event, p_entry_a, p_entry_b, 'draft',
          coalesce((select max(bout_order) from public.challenge_fights where event_id = p_event and state <> 'cancelled'), 0) + 1,
          auth.uid(), auth.uid())
  returning id into v_id;
  return v_id;
end $$;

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
  -- 204: the same-sex rule, before anyone is added
  if not public._challenge_sex_ok(me.gender, me.age, me.prog,
                                  v_s.gender, date_part('year', age(v_s.date_of_birth))::int, v_s.prog) then
    raise exception 'Adults and teens are only matched with the same sex.';
  end if;
  if exists (select 1 from public.challenge_entries e where e.event_id = me.event_id and e.student_id = p_student) then
    raise exception 'They are already in this Challenge Day''s sign ups';
  end if;

  -- 191's staff add (gym check, profile snapshot), then marked as an invitation
  v_new := public.challenge_add_student(me.event_id, p_student);
  update public.challenge_entries set invited_by = auth.uid(), invited_at = now() where id = v_new;
  -- 191's draft fight (end of the order; the fight guard checks event, group, one live fight each)
  return public.challenge_create_fight(me.event_id, p_entry, v_new);
end $$;

-- ---------------------------------------------------------------------------
-- G. challenge_add_guest + p_gender (at the end)
-- ---------------------------------------------------------------------------
drop function if exists public.challenge_add_guest(uuid, text, text, text, text, integer, integer, integer, integer);
create or replace function public.challenge_add_guest(
  p_event uuid, p_name text, p_gym text, p_belt text, p_prog text, p_degree integer default 0,
  p_age integer default null, p_weight_kg integer default null, p_height_cm integer default null,
  p_gender text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform public._challenge_require_staff();
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_degree, guest_prog,
                                        guest_age, weight_kg, height_cm, created_via, created_by, guest_gender)
  values (p_event, btrim(p_name), btrim(p_gym), lower(btrim(p_belt)), coalesce(p_degree, 0), p_prog,
          p_age, p_weight_kg, p_height_cm, 'staff', auth.uid(),
          case public._challenge_gender_norm(p_gender) when 'male' then 'Male' when 'female' then 'Female' end)
  returning id into v_id;
  return v_id;
end $$;
revoke all on function public.challenge_add_guest(uuid, text, text, text, text, integer, integer, integer, integer, text) from public, anon;
grant execute on function public.challenge_add_guest(uuid, text, text, text, text, integer, integer, integer, integer, text) to authenticated;

-- ---------------------------------------------------------------------------
-- H. challenge_update_entry + p_gender (null = unchanged, '' = not set)
-- ---------------------------------------------------------------------------
drop function if exists public.challenge_update_entry(uuid, integer, integer);
create or replace function public.challenge_update_entry(
  p_entry uuid, p_weight_kg integer, p_height_cm integer default null, p_gender text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_student uuid; v_g text;
begin
  perform public._challenge_require_staff();
  if p_gender is not null then
    if btrim(p_gender) <> '' and public._challenge_gender_norm(p_gender) is null then
      raise exception 'Sex must be Male, Female or not set';
    end if;
    v_g := case public._challenge_gender_norm(p_gender) when 'male' then 'Male' when 'female' then 'Female' end;
  end if;
  update public.challenge_entries
     set weight_kg = p_weight_kg, height_cm = coalesce(p_height_cm, height_cm),
         guest_gender = case when p_gender is not null and student_id is null then v_g else guest_gender end
   where id = p_entry
  returning student_id into v_student;
  if not found then raise exception 'Entry not found'; end if;
  if v_student is not null then
    update public.students
       set weight_kg = p_weight_kg, height_cm = coalesce(p_height_cm, height_cm),
           gender = case when p_gender is not null then v_g else gender end
     where id = v_student;
  end if;
end $$;
revoke all on function public.challenge_update_entry(uuid, integer, integer, text) from public, anon;
grant execute on function public.challenge_update_entry(uuid, integer, integer, text) to authenticated;

-- ---------------------------------------------------------------------------
-- I. challenge_board entries + gender (at the end)
-- ---------------------------------------------------------------------------
create or replace function public.challenge_board(p_event uuid)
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
      'invited', public._challenge_invite_pending(e.id),                                  -- 203
      'gender', p.gender                                                                  -- 204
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
-- Postflight
-- ---------------------------------------------------------------------------
do $$
declare v text := ''; v_bad int;
begin
  if not has_function_privilege('authenticated', 'public.challenge_suggest(uuid)', 'execute')
     or has_function_privilege('anon', 'public.challenge_suggest(uuid)', 'execute')
     or not has_function_privilege('authenticated', 'public.challenge_member_suggest(uuid,integer)', 'execute')
     or has_function_privilege('anon', 'public.challenge_member_suggest(uuid,integer)', 'execute')
     or not has_function_privilege('authenticated', 'public.challenge_add_guest(uuid,text,text,text,text,integer,integer,integer,integer,text)', 'execute')
     or has_function_privilege('anon', 'public.challenge_add_guest(uuid,text,text,text,text,integer,integer,integer,integer,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.challenge_update_entry(uuid,integer,integer,text)', 'execute')
     or has_function_privilege('anon', 'public.challenge_update_entry(uuid,integer,integer,text)', 'execute')
     or has_function_privilege('authenticated', 'public.challenge_entry_profile(uuid)', 'execute')
     or has_function_privilege('authenticated', 'public._challenge_sex_ok(text,integer,text,text,integer,text)', 'execute')
     or has_function_privilege('authenticated', 'public._challenge_gender_norm(text)', 'execute') then
    raise exception '204 postflight: grants wrong';
  end if;
  if to_regprocedure('public.challenge_add_guest(uuid,text,text,text,text,integer,integer,integer,integer)') is not null
     or to_regprocedure('public.challenge_update_entry(uuid,integer,integer)') is not null then
    raise exception '204 postflight: an old signature is still there';
  end if;
  select count(*) into v_bad
    from public.challenge_fights f
    cross join lateral public.challenge_entry_profile(f.entry_a) pa
    cross join lateral public.challenge_entry_profile(f.entry_b) pb
   where f.state <> 'cancelled'
     and not public._challenge_sex_ok(pa.gender, pa.age, pa.prog, pb.gender, pb.age, pb.prog);
  select string_agg(p.proname || ' ' || md5(p.prosrc), ', ' order by p.proname) into v
    from pg_proc p where p.pronamespace = 'public'::regnamespace
     and p.proname in ('challenge_entry_profile','challenge_suggest','challenge_member_suggest','challenge_create_fight',
                       'challenge_invite_fight','challenge_add_guest','challenge_update_entry','challenge_board');
  raise notice '204 applied: existing non-cancelled fights the rule would refuse: % (left as they are). %', v_bad, v;
end $$;

notify pgrst, 'reload schema';

commit;
