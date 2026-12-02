-- 201_challenge_fight_week_verify.sql
--
-- Run AFTER 201 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/201_challenge_fight_week_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints "PASS ..."
-- (NOTICE, and the rows listed at the end); the first failure stops with "FAIL ...".
-- People are real and picked by SELECT (an approved adult member, a second active adult
-- student, a parent who guards kids only and their kid). The Challenge Days, entries and
-- fights are made here and rolled back. The hour is chosen by passing p_now (09:00 and
-- 08:00 Sydney today).

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v201 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v201 (line) values (p_line);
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

create function pg_temp.recips(p_student uuid) returns int language sql as $f$
  select count(*)::int from public._competition_notify_recipients(p_student)
$f$;
create function pg_temp.fw(p_user uuid, p_ev uuid) returns int language sql as $f$
  select count(*)::int from public.notifications
   where user_id = p_user and type = 'challenge_fight_week' and related_entity_type = 'event' and related_entity_id = p_ev
$f$;
create function pg_temp.fw_ev(p_ev uuid) returns int language sql as $f$
  select count(*)::int from public.notifications
   where type = 'challenge_fight_week' and related_entity_id = p_ev
$f$;
create function pg_temp.stamped(p_entry uuid) returns text language sql as $f$
  select (fight_week_notified_at is not null)::text from public.challenge_entries where id = p_entry
$f$;

do $$
declare
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  p9 timestamptz; p8 timestamptz;
  ad uuid; ad_email text; ad_sid uuid; ad2_sid uuid; v_ad2_name text;
  pa uuid; pa_email text; kid uuid; v_kid_first text;
  v_units uuid[];
  ev3 uuid; ev0 uuid; ev7 uuid; ev10 uuid; evu uuid; evc uuid;
  e3a uuid; e3b uuid; e3k uuid; e3g uuid;
  e0a uuid; e0b uuid; e7a uuid; e7b uuid; e10a uuid; e10b uuid; eua uuid; eub uuid; eca uuid; ecb uuid;
  v_expected int; v_got text; v_body text;
begin
  p9 := (v_today::timestamp + interval '9 hours') at time zone 'Australia/Sydney';
  p8 := (v_today::timestamp + interval '8 hours') at time zone 'Australia/Sydney';

  -- ---------------- people ----------------
  select u.id, u.email, s.id into ad, ad_email, ad_sid from public.users u
    join public.students s on s.user_id = u.id and s.active is not false and s.prog = 'adult' and s.unit_id is not null
   where u.status = 'approved' and u.role = 'student'
     and not exists (select 1 from public.guardianships g where g.guardian_user_id = u.id and g.status = 'active')
   order by u.created_at limit 1;
  select s.id into ad2_sid from public.students s
   where s.active is not false and s.prog = 'adult' and s.unit_id is not null and s.id <> ad_sid
     and (s.user_id is null or s.user_id <> ad)
   order by s.created_at limit 1;
  select u.id, u.email, g.student_id into pa, pa_email, kid from public.users u
    join public.guardianships g on g.guardian_user_id = u.id and g.status = 'active' and g.access = 'manage'
    join public.students s on s.id = g.student_id and s.prog = 'kids' and s.active is not false and s.unit_id is not null
   where u.status = 'approved'
     and not exists (select 1 from public.students me where me.user_id = u.id)
     and not exists (select 1 from public.guardianships g2 join public.students s2 on s2.id = g2.student_id
                      where g2.guardian_user_id = u.id and g2.status = 'active' and s2.prog is distinct from 'kids')
   order by u.created_at limit 1;
  if ad is null or ad2_sid is null or pa is null then
    raise exception 'FAIL setup: need an approved adult member who is nobody''s guardian (%), a second active adult student (%), a parent who guards active kids only (%)', ad, ad2_sid, pa;
  end if;
  v_ad2_name := (select coalesce(nullif(btrim(full_name),''), '') from public.students where id = ad2_sid);
  select coalesce(nullif(btrim(first_name),''), split_part(btrim(full_name),' ',1)) into v_kid_first from public.students where id = kid;
  select array_agg(distinct unit_id) into v_units from public.students where id in (ad_sid, ad2_sid, kid);
  perform pg_temp.ok('INFO adult ' || ad_email || ', parent ' || pa_email || ', kid ' || v_kid_first
                     || ', recipients adult/adult2/kid ' || pg_temp.recips(ad_sid) || '/' || pg_temp.recips(ad2_sid) || '/' || pg_temp.recips(kid));

  -- ---------------- Challenge Days ----------------
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on) values ('zz201 in 3 days', v_today + 3, 'challenge_day', v_units, v_today + 3, v_today + 3) returning id into ev3;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on) values ('zz201 today', v_today, 'challenge_day', v_units, v_today, v_today) returning id into ev0;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on) values ('zz201 in 7 days', v_today + 7, 'challenge_day', v_units, v_today + 7, v_today + 7) returning id into ev7;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on) values ('zz201 in 10 days', v_today + 10, 'challenge_day', v_units, v_today + 10, v_today + 10) returning id into ev10;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on) values ('zz201 unconfirmed', v_today + 2, 'challenge_day', v_units, v_today + 2, v_today + 2) returning id into evu;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on) values ('zz201 closed', v_today + 1, 'challenge_day', v_units, v_today + 1, v_today + 1) returning id into evc;
  update public.events set challenge_closed_at = now() where id = evc;

  insert into public.challenge_entries (event_id, student_id, weight_kg, created_via) values (ev3, ad_sid, 80, 'staff') returning id into e3a;
  insert into public.challenge_entries (event_id, student_id, weight_kg, created_via) values (ev3, ad2_sid, 81, 'staff') returning id into e3b;
  insert into public.challenge_entries (event_id, student_id, weight_kg, created_via) values (ev3, kid, 30, 'staff') returning id into e3k;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, weight_kg, created_via)
    values (ev3, 'Mia Tran', 'Other Gym', 'white', 'kids', 31, 'staff') returning id into e3g;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, bout_order, start_time)
    values (ev3, e3a, e3b, 'sent', now(), 'confirmed', 'confirmed', 4, '11:20');
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response, bout_order)
    values (ev3, e3k, e3g, 'sent', now(), 'confirmed', 'confirmed', 1);

  insert into public.challenge_entries (event_id, student_id, created_via) values (ev0, ad_sid, 'staff') returning id into e0a;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev0, ad2_sid, 'staff') returning id into e0b;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response)
    values (ev0, e0a, e0b, 'sent', now(), 'confirmed', 'confirmed');
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev7, ad_sid, 'staff') returning id into e7a;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev7, ad2_sid, 'staff') returning id into e7b;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response)
    values (ev7, e7a, e7b, 'sent', now(), 'confirmed', 'confirmed');
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev10, ad_sid, 'staff') returning id into e10a;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev10, ad2_sid, 'staff') returning id into e10b;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response)
    values (ev10, e10a, e10b, 'sent', now(), 'confirmed', 'confirmed');
  insert into public.challenge_entries (event_id, student_id, created_via) values (evu, ad_sid, 'staff') returning id into eua;
  insert into public.challenge_entries (event_id, student_id, created_via) values (evu, ad2_sid, 'staff') returning id into eub;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response)
    values (evu, eua, eub, 'sent', now(), 'confirmed', 'pending');
  insert into public.challenge_entries (event_id, student_id, created_via) values (evc, ad_sid, 'staff') returning id into eca;
  insert into public.challenge_entries (event_id, student_id, created_via) values (evc, ad2_sid, 'staff') returning id into ecb;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at, a_response, b_response)
    values (evc, eca, ecb, 'sent', now(), 'confirmed', 'confirmed');

  -- ---------------- A. shape ----------------
  perform pg_temp.expect('A1 anon cannot run it',
    left(pg_temp.as_role('anon', 'select public.challenge_fight_week_notify()::text'), 9), 'ERR 42501');
  perform pg_temp.expect('A2 a signed-in member cannot run it',
    left(pg_temp.as_val(ad, ad_email, 'select public.challenge_fight_week_notify()::text'), 9), 'ERR 42501');
  perform pg_temp.expect('A3 no execute grant for anon / authenticated',
    has_function_privilege('anon', 'public.challenge_fight_week_notify(timestamptz)', 'execute')::text || ','
    || has_function_privilege('authenticated', 'public.challenge_fight_week_notify(timestamptz)', 'execute')::text, 'false,false');
  perform pg_temp.expect('A4 cron job hourly at minute 5',
    (select string_agg(schedule || ' | ' || command, ';') from cron.job where jobname = 'challenge-fight-week'),
    '5 * * * * | select public.challenge_fight_week_notify()');
  perform pg_temp.expect('A5 the stamp column exists, null by default', pg_temp.stamped(e3a), 'false');

  -- ---------------- B. not 09:00 Sydney ----------------
  perform pg_temp.expect('B1 08:00 Sydney returns 0', public.challenge_fight_week_notify(p8)::text, '0');
  perform pg_temp.expect('B2 ... and stamps nothing', pg_temp.stamped(e3a) || ',' || pg_temp.stamped(e3k), 'false,false');
  perform pg_temp.expect('B3 ... and notifies nobody', (pg_temp.fw_ev(ev3) + pg_temp.fw_ev(ev0))::text, '0');

  -- ---------------- C. 09:00 Sydney ----------------
  v_expected := 2 * (pg_temp.recips(ad_sid) + pg_temp.recips(ad2_sid)) + pg_temp.recips(kid);   -- ev3 + ev0 adults, ev3 kid
  perform pg_temp.expect('C1 09:00 returns every recipient of the in-window confirmed fights',
    public.challenge_fight_week_notify(p9)::text, v_expected::text);
  perform pg_temp.expect('C2 in 3 days: both fighters and the kid stamped',
    pg_temp.stamped(e3a) || ',' || pg_temp.stamped(e3b) || ',' || pg_temp.stamped(e3k), 'true,true,true');
  perform pg_temp.expect('C3 the guest is skipped (not stamped)', pg_temp.stamped(e3g), 'false');
  perform pg_temp.expect('C4 today (day 0) counts', pg_temp.stamped(e0a) || ',' || pg_temp.stamped(e0b), 'true,true');
  perform pg_temp.expect('C5 the adult is told once for the fight in 3 days', pg_temp.fw(ad, ev3)::text, '1');
  select body into v_body from public.notifications where user_id = ad and type = 'challenge_fight_week' and related_entity_id = ev3;
  perform pg_temp.expect('C6 adult body: You vs <opponent> · <day> · <time>', v_body,
    'You vs ' || v_ad2_name || ' · ' || to_char(v_today + 3, 'Dy FMDD Mon') || ' · 11:20');
  perform pg_temp.expect('C7 title and payload',
    (select title || ' | ' || (metadata->>'event_id') from public.notifications where user_id = ad and type = 'challenge_fight_week' and related_entity_id = ev3),
    'Fight week | ' || ev3::text);
  perform pg_temp.expect('C8 the parent is told once for the kid', pg_temp.fw(pa, ev3)::text, '1');
  select body into v_body from public.notifications where user_id = pa and type = 'challenge_fight_week' and related_entity_id = ev3;
  perform pg_temp.expect('C9 parent body: <child first name> vs <kid opponent "First L."> · <day> (no time set)', v_body,
    v_kid_first || ' vs Mia T. · ' || to_char(v_today + 3, 'Dy FMDD Mon'));

  -- ---------------- D. nothing outside the rule ----------------
  perform pg_temp.expect('D1 in 7 days: nothing', pg_temp.stamped(e7a) || ',' || pg_temp.fw_ev(ev7), 'false,0');
  perform pg_temp.expect('D2 in 10 days: nothing', pg_temp.stamped(e10a) || ',' || pg_temp.fw_ev(ev10), 'false,0');
  perform pg_temp.expect('D3 unconfirmed fight: nothing', pg_temp.stamped(eua) || ',' || pg_temp.stamped(eub) || ',' || pg_temp.fw_ev(evu), 'false,false,0');
  perform pg_temp.expect('D4 closed Challenge Day: nothing', pg_temp.stamped(eca) || ',' || pg_temp.fw_ev(evc), 'false,0');

  -- ---------------- E. once only ----------------
  perform pg_temp.expect('E1 second 09:00 run returns 0', public.challenge_fight_week_notify(p9)::text, '0');
  perform pg_temp.expect('E2 still one notification each', pg_temp.fw(ad, ev3) || ',' || pg_temp.fw(pa, ev3), '1,1');
end $$;

select line from v201 order by n;

rollback;
