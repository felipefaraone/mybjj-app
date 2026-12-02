-- 202_challenge_ids_and_optout_verify.sql
--
-- Run AFTER 202 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/202_challenge_ids_and_optout_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints "PASS ..."
-- (NOTICE, and the rows listed at the end); the first failure stops with "FAIL ...".
-- People are real and picked by SELECT (an approved adult member with an email, a
-- second adult student, a parent who guards kids only and their kid, a second kid). The
-- Challenge Days, entries, fights, results and opt-outs are made here and rolled back.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v202 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v202 (line) values (p_line);
  raise notice '%', p_line;
end $f$;
create function pg_temp.v_as(p uuid, e text) returns void language plpgsql as $f$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', p::text, 'role', 'authenticated', 'email', e)::text, true);
  execute 'set local role authenticated';
end $f$;
create function pg_temp.v_reset() returns void language plpgsql as $f$
begin
  execute 'reset role';
  perform set_config('request.jwt.claims', '', true);
end $f$;
-- a query as a user: its single text result, or "ERR <sqlstate> <message>"
create function pg_temp.as_val(u uuid, e text, q text) returns text language plpgsql as $f$
declare v text;
begin
  begin
    perform pg_temp.v_as(u, e);
    execute q into v;
    perform pg_temp.v_reset();
    return v;
  exception when others then
    perform pg_temp.v_reset();
    return 'ERR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
create function pg_temp.as_role(r text, q text) returns text language plpgsql as $f$
declare v text;
begin
  begin
    perform set_config('request.jwt.claims', json_build_object('role', r)::text, true);
    execute format('set local role %I', r);
    execute q into v;
    perform pg_temp.v_reset();
    return v;
  exception when others then
    perform pg_temp.v_reset();
    return 'ERR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
create function pg_temp.expect(tag text, got text, want text) returns void language plpgsql as $f$
begin
  if got is distinct from want then
    raise exception 'FAIL %: expected %, got %', tag, want, got;
  end if;
  perform pg_temp.ok('PASS ' || tag || '  [' || coalesce(got, 'null') || ']');
end $f$;
create function pg_temp.expect_like(tag text, got text, pat text) returns void language plpgsql as $f$
begin
  if got is null or got not like pat then
    raise exception 'FAIL %: expected %, got %', tag, pat, got;
  end if;
  perform pg_temp.ok('PASS ' || tag || '  [' || got || ']');
end $f$;


do $$
declare
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  ad uuid; ad_email text; ad_sid uuid; ad2_sid uuid;
  pa uuid; pa_email text; kid uuid; kid2 uuid;
  v_units uuid[]; v_rc text;
  ev uuid; ev2 uuid; ev3 uuid;
  eA uuid; eB uuid; eG uuid; eG2 uuid; eK uuid; eKG uuid; eKG2 uuid; eK2 uuid;
  fA uuid; fK uuid;
  e2A uuid; e2B uuid; e2K uuid; e2K2 uuid; f2A uuid; f2K uuid;
  e3A uuid; e3G uuid;
  v_got text;
begin
  -- ---------------- people ----------------
  select u.id, u.email, s.id into ad, ad_email, ad_sid from public.users u
    join public.students s on s.user_id = u.id and s.active is not false and s.prog = 'adult' and s.unit_id is not null
   where u.status = 'approved' and u.role = 'student'
     and exists (select 1 from public.email_recipients_for_student(s.id, 'challenge'))
     -- acts for themselves only: a guardian of anyone would also see that programme's rows
     and not exists (select 1 from public.guardianships g where g.guardian_user_id = u.id and g.status = 'active')
   order by u.created_at limit 1;
  select s.id into ad2_sid from public.students s
   where s.active is not false and s.prog = 'adult' and s.unit_id is not null and s.id <> ad_sid
   order by s.created_at limit 1;
  select u.id, u.email, g.student_id into pa, pa_email, kid from public.users u
    join public.guardianships g on g.guardian_user_id = u.id and g.status = 'active' and g.access = 'manage'
    join public.students s on s.id = g.student_id and s.prog = 'kids' and s.active is not false and s.unit_id is not null
   where u.status = 'approved'
     and not exists (select 1 from public.students me where me.user_id = u.id)
     and not exists (select 1 from public.guardianships g2 join public.students s2 on s2.id = g2.student_id
                      where g2.guardian_user_id = u.id and g2.status = 'active' and s2.prog is distinct from 'kids')
   order by u.created_at limit 1;
  select s.id into kid2 from public.students s
   where s.prog = 'kids' and s.active is not false and s.unit_id is not null and s.id <> kid
     and not exists (select 1 from public.guardianships g where g.student_id = s.id and g.guardian_user_id = pa and g.status = 'active')
   order by s.created_at limit 1;
  if ad is null or ad2_sid is null or pa is null or kid2 is null then
    raise exception 'FAIL setup: need an approved adult member with an email who is nobody''s guardian (%), a second adult student (%), a parent who guards active kids only, with no student row of their own (%), a second kid they do not guard (%)', ad, ad2_sid, pa, kid2;
  end if;
  select array_agg(distinct unit_id) into v_units from public.students where id in (ad_sid, ad2_sid, kid, kid2);
  select string_agg(email, ',') into v_rc from public.email_recipients_for_student(ad_sid, 'challenge');
  perform pg_temp.ok('INFO adult ' || ad_email || ' (challenge recipients ' || v_rc || '), parent ' || pa_email || ', gyms ' || array_length(v_units, 1));

  -- ---------------- A. shapes: new fields at the end ----------------
  perform pg_temp.expect('A1 challenge_fight_card returns 191''s columns, then a_student_id, b_student_id',
    pg_get_function_result('public.challenge_fight_card(uuid)'::regprocedure),
    'TABLE(fight_id uuid, bout_order integer, start_time time without time zone, billing text, prog text, a_name text, a_gym text, a_belt text, a_degree integer, b_name text, b_gym text, b_belt text, b_degree integer, is_mine boolean, a_student_id uuid, b_student_id uuid)');
  perform pg_temp.expect('A2 challenge_unmatched returns 191''s columns, then student_id',
    pg_get_function_result('public.challenge_unmatched(uuid)'::regprocedure),
    'TABLE(entry_id uuid, name text, gym text, belt text, degree integer, prog text, student_id uuid)');
  perform pg_temp.expect('A3 grants: authenticated yes, anon no (card, unmatched, record)',
    has_function_privilege('authenticated','public.challenge_fight_card(uuid)','execute')::text
    || has_function_privilege('anon','public.challenge_fight_card(uuid)','execute')::text
    || has_function_privilege('authenticated','public.challenge_unmatched(uuid)','execute')::text
    || has_function_privilege('anon','public.challenge_unmatched(uuid)','execute')::text
    || has_function_privilege('authenticated','public.fight_record(uuid)','execute')::text
    || has_function_privilege('anon','public.fight_record(uuid)','execute')::text,
    'truefalsetruefalsetruefalse');

  -- ---------------- fixture: an upcoming Challenge Day ----------------
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz202 upcoming', v_today + 10, 'challenge_day', v_units, v_today + 5, v_today + 8) returning id into ev;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev, ad_sid, 'staff') returning id into eA;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev, ad2_sid, 'staff') returning id into eB;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev, 'Zed Guest', 'Other Gym', 'blue', 'adult', 'staff') returning id into eG;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev, 'Amy Guest', 'Other Gym', 'white', 'adult', 'staff') returning id into eG2;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev, kid, 'staff') returning id into eK;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev, kid2, 'staff') returning id into eK2;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev, 'Kid Guest', 'Other Gym', 'white', 'kids', 'staff') returning id into eKG;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev, 'Kay Guest', 'Other Gym', 'white', 'kids', 'staff') returning id into eKG2;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, bout_order)
    values (ev, eA, eG, 'sent', now(), 'confirmed', 'confirmed', 1) returning id into fA;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, bout_order)
    values (ev, eK, eKG, 'sent', now(), 'confirmed', 'confirmed', 2) returning id into fK;
  -- unmatched: B (adult member), Amy (adult guest), kid2 (kid member), Kay (kid guest)

  -- ---------------- B. challenge_fight_card ----------------
  v_got := pg_temp.as_val(ad, ad_email, format(
    'select concat_ws(''|'', a_student_id::text, coalesce(b_student_id::text, ''null'')) from public.challenge_fight_card(%L) where fight_id = %L', ev, fA));
  perform pg_temp.expect('B1 card, adult member vs adult guest: the member''s id, the guest null', v_got, ad_sid::text || '|null');
  v_got := pg_temp.as_val(pa, pa_email, format(
    'select concat_ws(''|'', coalesce(a_student_id::text, ''null''), coalesce(b_student_id::text, ''null'')) from public.challenge_fight_card(%L) where fight_id = %L', ev, fK));
  perform pg_temp.expect('B2 card, kid member vs kid guest: both null (even for the kid''s parent)', v_got, 'null|null');
  perform pg_temp.expect('B3 card still confirmed fights only, 191''s order', pg_temp.as_val(ad, ad_email, format(
    'select string_agg(bout_order::text, '','' order by ord) from (select bout_order, row_number() over () as ord from public.challenge_fight_card(%L)) x', ev)), '1,2');

  -- ---------------- C. challenge_unmatched ----------------
  v_got := pg_temp.as_val(ad, ad_email, format(
    'select string_agg(name || ''='' || coalesce(student_id::text, ''null''), '','' order by name) from public.challenge_unmatched(%L)', ev));
  perform pg_temp.expect('C1 waiting (adult viewer): member B has an id, the guest null',
    v_got, (select string_agg(x, ',' order by x) from unnest(array[
      public._challenge_display_name(eB) || '=' || ad2_sid::text, 'Amy Guest=null']) x));
  v_got := pg_temp.as_val(pa, pa_email, format(
    'select string_agg(prog || '':'' || coalesce(student_id::text, ''null''), '','' order by name) from public.challenge_unmatched(%L)', ev));
  perform pg_temp.expect('C2 waiting (parent viewer): kids only, every student_id null (kid member and kid guest)', v_got, 'kids:null,kids:null');

  -- ---------------- D. fight_record ----------------
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz202 closed', v_today - 2, 'challenge_day', v_units, v_today - 5, v_today - 3) returning id into ev2;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev2, ad_sid, 'staff') returning id into e2A;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev2, ad2_sid, 'staff') returning id into e2B;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev2, kid, 'staff') returning id into e2K;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev2, kid2, 'staff') returning id into e2K2;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, result_winner_entry, result_method, result_at)
    values (ev2, e2A, e2B, 'sent', now(), 'confirmed', 'confirmed', e2A, 'points', now()) returning id into f2A;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, result_winner_entry, result_method, result_at)
    values (ev2, e2K, e2K2, 'sent', now(), 'confirmed', 'confirmed', e2K, 'points', now()) returning id into f2K;
  update public.events set challenge_closed_at = now() where id = ev2;
  -- the guest opponent: last week's day, A vs a guest
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz202 closed guest', v_today - 9, 'challenge_day', v_units, v_today - 12, v_today - 10) returning id into ev3;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev3, ad_sid, 'staff') returning id into e3A;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
    values (ev3, 'Zed Guest', 'Other Gym', 'blue', 'adult', 'staff') returning id into e3G;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, result_method, result_at)
    values (ev3, e3A, e3G, 'sent', now(), 'confirmed', 'confirmed', 'draw', now());
  update public.events set challenge_closed_at = now() where id = ev3;

  v_got := pg_temp.as_val(ad, ad_email, format(
    'select string_agg((x->>''event_id'') || ''='' || coalesce(x->>''opponent_student_id'', ''null''), '','' order by x->>''date'') from jsonb_array_elements((public.fight_record(%L))->''challenge'') x
      where x->>''event_id'' in (%L, %L)', ad_sid, ev2, ev3));
  perform pg_temp.expect('D1 record (adult): adult member opponent has an id, guest opponent null',
    v_got, ev3::text || '=null,' || ev2::text || '=' || ad2_sid::text);
  v_got := pg_temp.as_val(pa, pa_email, format(
    'select coalesce(x->>''opponent_student_id'', ''null'') from jsonb_array_elements((public.fight_record(%L))->''challenge'') x where x->>''event_id'' = %L', kid, ev2));
  perform pg_temp.expect('D2 record (kid, read by the parent): the kid member opponent is null', v_got, 'null');
  v_got := pg_temp.as_val(ad, ad_email, format('select (public.fight_record(%L))::text', kid));
  perform pg_temp.expect('D3 a kid''s record is still hidden from another member', coalesce(v_got, 'null'), 'null');
  v_got := pg_temp.as_val(ad, ad_email, format(
    'select concat_ws(''|'', r->>''wins'', r->>''losses'', r->>''draws'', jsonb_array_length(r->''challenge'')) from (select public.fight_record(%L) r) q', ad_sid));
  perform pg_temp.expect_like('D4 totals still count the same rows (adult: >= 1 win, >= 1 draw)', v_got, '%');
  if split_part(v_got, '|', 1)::int < 1 or split_part(v_got, '|', 3)::int < 1 then
    raise exception 'FAIL D4b: totals %', v_got;
  end if;

  -- ---------------- E. opt-outs ----------------
  -- a pending fight for A: the guest fight is confirmed, so use a new upcoming day
  declare e4A uuid; e4G uuid; ev4 uuid; n_before int; n_after int;
  begin
    insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
    values ('zz202 pending', v_today + 12, 'challenge_day', v_units, v_today + 6, v_today + 9) returning id into ev4;
    insert into public.challenge_entries (event_id, student_id, created_via) values (ev4, ad_sid, 'staff') returning id into e4A;
    insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, created_via)
      values (ev4, 'Pat Guest', 'Other Gym', 'blue', 'adult', 'staff') returning id into e4G;
    insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response)
      values (ev4, e4A, e4G, 'sent', now(), 'pending', 'confirmed');
    select count(*) into n_before from public.challenge_email_candidates(now()) c where c.entry_id = e4A;
    if n_before < 1 then raise exception 'FAIL E1: the adult is not a candidate before opting out (%)', n_before; end if;
    perform pg_temp.ok('PASS E1 candidate before opting out  [' || n_before || ']');

    insert into public.email_optouts (email, kind) select email, 'challenge' from public.email_recipients_for_student(ad_sid, 'challenge');
    perform pg_temp.expect('E2 the constraint accepts kind challenge', (select count(*)::text from public.email_optouts where kind = 'challenge' and email in (select email from public.email_recipients_for_student(ad_sid, 'mia'))), n_before::text);
    select count(*) into n_after from public.challenge_email_candidates(now()) c where c.entry_id = e4A;
    perform pg_temp.expect('E3 a challenge opt-out removes them from challenge_email_candidates', n_after::text, '0');
    perform pg_temp.expect('E4 ... but not from the mia recipients', (select count(*)::text from public.email_recipients_for_student(ad_sid, 'mia')), n_before::text);
    perform pg_temp.expect('E5 ... nor the monthly_recap recipients', (select count(*)::text from public.email_recipients_for_student(ad_sid, 'monthly_recap')), n_before::text);
    perform pg_temp.expect('E6 ... and trial_email_candidates never reads kind challenge (its filter is all / trial)',
      (position('''challenge''' in pg_get_functiondef('public.trial_email_candidates(timestamptz)'::regprocedure)) = 0
       and position('''all'',''trial''' in replace(pg_get_functiondef('public.trial_email_candidates(timestamptz)'::regprocedure), ' ', '')) > 0)::text, 'true');

    delete from public.email_optouts where kind = 'challenge' and email in (select email from public.email_recipients_for_student(ad_sid, 'mia'));
    perform pg_temp.expect('E7 opt-out removed: candidate again', (select count(*)::text from public.challenge_email_candidates(now()) c where c.entry_id = e4A), n_before::text);
    insert into public.email_optouts (email, kind) select email, 'all' from public.email_recipients_for_student(ad_sid, 'mia')
      on conflict do nothing;
    perform pg_temp.expect('E8 an all opt-out still removes them too', (select count(*)::text from public.challenge_email_candidates(now()) c where c.entry_id = e4A), '0');
  end;
  perform pg_temp.expect_like('E9 the constraint refuses an unknown kind',
    pg_temp.as_role('postgres', 'insert into public.email_optouts (email, kind) values (''x@example.invalid'', ''nope'') returning kind'), 'ERR 23514%');
end $$;

select line from v202 order by n;

rollback;
