-- 191_challenge_day VERIFY. Runs everything inside one transaction and rolls back: nothing is kept.
-- Ran on 30 Nov 2026: PASS 1 to 15, ALL PASS.
-- Uses real accounts only inside the rolled back transaction: John (staff), felipefaraone@gmail.com
-- (adult student), one more adult, and the first active 'manage' guardian of a kid.
-- Run: psql ... -v ON_ERROR_STOP=1 -f supabase/191_challenge_day_verify.sql
\set ON_ERROR_STOP on
begin;

create or replace function pg_temp.v_as(p_uid uuid) returns void language plpgsql as $f$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  execute 'set local role authenticated';
end $f$;

do $$
declare
  u_staff uuid; u_fel uuid; s_fel uuid; s_a2 uuid; u_par uuid; s_kid uuid;
  ev uuid; e_fel uuid; e_a2 uuid; e_g1 uuid; e_k1 uuid; e_kid uuid;
  f1 uuid; f2 uuid; n int; v text; j jsonb; w_before int;
begin
  select id into u_staff from public.users where lower(email) = 'me@johnluhr.com.au';
  select id into u_fel   from public.users where lower(email) = 'felipefaraone@gmail.com';
  select s.id into s_fel from public.students s where s.user_id = u_fel and s.prog = 'adult' and s.active is not false limit 1;
  if u_staff is null or s_fel is null then raise exception 'SETUP: John or Felipe student not found'; end if;
  select s.id into s_a2 from public.students s
   where s.prog = 'adult' and s.active is not false and s.id <> s_fel and s.unit_id is not null order by s.full_name limit 1;
  select g.guardian_user_id, g.student_id into u_par, s_kid
    from public.guardianships g join public.students s on s.id = g.student_id
   where g.status = 'active' and g.access = 'manage' and g.guardian_user_id is not null
     and s.prog = 'kids' and s.active is not false and s.unit_id is not null
   limit 1;
  select weight_kg into w_before from public.students where id = s_fel;

  insert into public.events (unit_ids, unit_legacy_ids, title, "date", date_text, type, signups_close_on, pullouts_close_on, legacy_id)
  values ((select array_agg(id) from public.units), (select array_agg(legacy_id) from public.units),
          'ZZ191 Challenge Day', current_date + 30, 'ZZ191', 'challenge_day', current_date + 20, current_date + 27, 'zz191')
  returning id into ev;

  -- 1. a Challenge Day needs both deadlines
  begin
    insert into public.events (unit_ids, title, "date", date_text, type, legacy_id)
    values ((select array_agg(id) from public.units), 'ZZ191 bad', current_date + 30, 'ZZ191', 'challenge_day', 'zz191b');
    raise exception 'FAIL 1: Challenge Day without deadlines accepted';
  exception when check_violation then raise notice 'PASS 1: Challenge Day needs both deadlines';
  end;

  -- 2. self sign up; weight goes to the profile
  perform pg_temp.v_as(u_fel);
  e_fel := public.challenge_sign_up(ev, s_fel, 77, 180, null);
  execute 'reset role';
  if (select weight_kg from public.students where id = s_fel) <> 77 then raise exception 'FAIL 2: profile weight not saved'; end if;
  if (select created_via from public.challenge_entries where id = e_fel) <> 'self' then raise exception 'FAIL 2: created_via'; end if;
  raise notice 'PASS 2: self sign up, weight 77 saved to profile';

  -- 3. a member cannot sign up someone else
  perform pg_temp.v_as(u_fel);
  begin
    perform public.challenge_sign_up(ev, s_a2, 80, null, null);
    raise exception 'FAIL 3: signed up someone else';
  exception when insufficient_privilege then raise notice 'PASS 3: cannot sign up someone else';
  end;

  -- 4. members cannot read the tables or open the board
  select count(*) into n from public.challenge_entries;
  if n <> 0 then raise exception 'FAIL 4: member reads % entries', n; end if;
  begin
    perform public.challenge_board(ev);
    raise exception 'FAIL 4: member opened the board';
  exception when insufficient_privilege then null;
  end;
  execute 'reset role';
  raise notice 'PASS 4: member sees no rows and cannot open the board';

  -- 5. staff adds a student and two guests; a parent signs up their kid
  perform pg_temp.v_as(u_staff);
  e_a2 := public.challenge_add_student(ev, s_a2, 79, null, null);
  e_g1 := public.challenge_add_guest(ev, 'Zz Guest Adult', 'Mudgee BJJ', 'blue', 'adult', 1, 30, 90, 182);
  e_k1 := public.challenge_add_guest(ev, 'Zz Kid Guest', 'Seven Hills BJJ', 'grey', 'kids', 0, 9, 28, 130);
  execute 'reset role';
  raise notice 'PASS 5a: staff added a student and two guests';
  if u_par is not null then
    perform pg_temp.v_as(u_par);
    e_kid := public.challenge_sign_up(ev, s_kid, 30, null, null);
    j := public.challenge_my_status(ev);
    execute 'reset role';
    if (select created_via from public.challenge_entries where id = e_kid) <> 'guardian' then raise exception 'FAIL 5b: not signed up as guardian'; end if;
    if not exists (select 1 from jsonb_array_elements(j->'people') x
                    where (x->>'student_id')::uuid = s_kid and x->>'status' = 'signed_up') then
      raise exception 'FAIL 5b: parent status %', j;
    end if;
    raise notice 'PASS 5b: parent signed up their kid, status signed_up';
  else
    select s.id into s_kid from public.students s where s.prog = 'kids' and s.active is not false and s.unit_id is not null limit 1;
    perform pg_temp.v_as(u_staff);
    e_kid := public.challenge_add_student(ev, s_kid, 30, null, null);
    execute 'reset role';
    raise notice 'SKIP 5b: no manage guardian found, kid added by staff';
  end if;

  -- 6. kids only with kids
  perform pg_temp.v_as(u_staff);
  begin
    perform public.challenge_create_fight(ev, e_fel, e_k1);
    raise exception 'FAIL 6: adult matched with a kid';
  exception when check_violation then raise notice 'PASS 6: adult vs kid refused';
  end;

  -- 7. a Draft is invisible to the member
  f1 := public.challenge_create_fight(ev, e_fel, e_a2);
  execute 'reset role';
  if public.challenge_entry_status(e_fel) <> 'signed_up' then
    raise exception 'FAIL 7: draft visible to member: %', public.challenge_entry_status(e_fel);
  end if;
  raise notice 'PASS 7: draft fight, member still sees signed_up';

  -- 8. one live fight per fighter
  perform pg_temp.v_as(u_staff);
  begin
    perform public.challenge_create_fight(ev, e_fel, e_g1);
    raise exception 'FAIL 8: fighter in two fights';
  exception when check_violation then raise notice 'PASS 8: a fighter cannot be in two fights';
  end;

  -- 9. suggestions skip busy fighters and keep kids with kids
  select count(*) into n from public.challenge_suggest(e_g1);
  if n <> 0 then raise exception 'FAIL 9: adult guest got % suggestions, expected 0', n; end if;
  select count(*) into n from public.challenge_suggest(e_k1) s where s.entry_id = e_kid;
  if n <> 1 then raise exception 'FAIL 9: kid guest was not suggested the kid'; end if;
  raise notice 'PASS 9: suggestions skip busy fighters, kids only see kids';

  -- 10. send: opponent found, notification, exact opponent weight
  n := public.challenge_send_fights(ev, array[f1]);
  execute 'reset role';
  if n <> 1 then raise exception 'FAIL 10: sent %', n; end if;
  if public.challenge_entry_status(e_fel) <> 'opponent_found' then raise exception 'FAIL 10: status %', public.challenge_entry_status(e_fel); end if;
  if not exists (select 1 from public.notifications
                  where user_id = u_fel and type = 'challenge_opponent_found' and related_entity_id = f1) then
    raise exception 'FAIL 10: no opponent_found notification';
  end if;
  perform pg_temp.v_as(u_fel);
  j := public.challenge_my_status(ev);
  execute 'reset role';
  if (select (x->'fight'->'opponent'->>'weight_kg')::int from jsonb_array_elements(j->'people') x
       where (x->>'student_id')::uuid = s_fel) is distinct from 79 then
    raise exception 'FAIL 10: opponent card %', j;
  end if;
  raise notice 'PASS 10: sent, opponent_found, notified, opponent weight 79';

  -- 11. member confirms, staff confirms for the other side
  perform pg_temp.v_as(u_fel);
  v := public.challenge_respond(f1, e_fel, 'confirmed', null);
  execute 'reset role';
  if v <> 'proposed' then raise exception 'FAIL 11: after one confirm %', v; end if;
  perform pg_temp.v_as(u_staff);
  v := public.challenge_confirm_for(f1, e_a2);
  execute 'reset role';
  if v <> 'confirmed' then raise exception 'FAIL 11: after both %', v; end if;
  if not exists (select 1 from public.notifications
                  where user_id = u_fel and type = 'challenge_fight_confirmed' and related_entity_id = f1) then
    raise exception 'FAIL 11: no confirmed notification';
  end if;
  perform pg_temp.v_as(u_fel);
  select count(*) into n from public.challenge_fight_card(ev) c where c.is_mine;
  execute 'reset role';
  if n <> 1 then raise exception 'FAIL 11: live card shows % of my fights', n; end if;
  raise notice 'PASS 11: confirmed, notified, on the live card as mine';

  -- 12. unmatched names: adult sees the free adult guest, not himself, no kids
  perform pg_temp.v_as(u_fel);
  select string_agg(u.name, ', ') into v from public.challenge_unmatched(ev) u;
  execute 'reset role';
  if v is distinct from 'Zz Guest Adult' then raise exception 'FAIL 12: unmatched shows %', v; end if;
  raise notice 'PASS 12: unmatched shows only %', v;

  -- 13. one main event per Challenge Day
  perform pg_temp.v_as(u_staff);
  f2 := public.challenge_create_fight(ev, e_k1, e_kid);
  perform public.challenge_update_fight(f1, '11:00', 'main');
  perform public.challenge_update_fight(f2, '10:00', 'main');
  execute 'reset role';
  if (select billing from public.challenge_fights where id = f1) <> 'regular'
     or (select billing from public.challenge_fights where id = f2) <> 'main' then
    raise exception 'FAIL 13: more than one main event';
  end if;
  raise notice 'PASS 13: only one main event';

  -- 14. pull out: fight pulled_out, other side looking_again, staff notified, reason kept
  perform pg_temp.v_as(u_fel);
  perform public.challenge_withdraw(e_fel, 'Rolled my ankle');
  execute 'reset role';
  select public.challenge_fight_status(f) into v from public.challenge_fights f where f.id = f1;
  if v <> 'pulled_out' then raise exception 'FAIL 14: fight is %', v; end if;
  if public.challenge_entry_status(e_a2)  <> 'looking_again' then raise exception 'FAIL 14: opponent is %', public.challenge_entry_status(e_a2); end if;
  if public.challenge_entry_status(e_fel) <> 'withdrawn'     then raise exception 'FAIL 14: me is %', public.challenge_entry_status(e_fel); end if;
  if not exists (select 1 from public.notifications
                  where user_id = u_staff and type = 'challenge_pull_out' and related_entity_id = f1) then
    raise exception 'FAIL 14: staff not notified';
  end if;
  if (select pullout_reason from public.challenge_fights where id = f1) is distinct from 'Rolled my ankle' then
    raise exception 'FAIL 14: reason not kept';
  end if;
  raise notice 'PASS 14: pull out reaches the opponent and staff, reason kept';

  -- 15. the old Competing list is locked on Challenge Day
  begin
    update public.events set competing_legacy_ids = array['zz'] where id = ev;
    raise exception 'FAIL 15: old Competing list changed';
  exception when check_violation then raise notice 'PASS 15: old Competing list locked on Challenge Day';
  end;

  raise notice 'ALL PASS (Felipe weight before the test: %, restored by rollback)', w_before;
end $$;

rollback;
