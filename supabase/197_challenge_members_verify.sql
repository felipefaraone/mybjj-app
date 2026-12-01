-- 197_challenge_members_verify.sql
--
-- Run AFTER 197 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/197_challenge_members_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints "PASS ..."
-- (NOTICE, and the rows listed at the end); the first failure stops with "FAIL ...".
-- People are real and picked by SELECT (a staff user, an approved adult member with an
-- account, a parent with an active guardianship). The Challenge Day events, entries and
-- fights are made here and rolled back.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v197 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v197 (line) values (p_line);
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
  stf uuid; stf_email text;                       -- staff
  ad uuid; ad_email text; ad_sid uuid;            -- approved adult member with an account
  pa uuid; pa_email text; kid uuid;               -- parent + their kid (active guardianship)
  v_units uuid[];
  ev uuid; ev_past uuid; ev_other uuid;
  v_expected int; v_got text; v_n int;
  e_ad uuid; e_kid uuid; e_g1 uuid; e_g2 uuid;
  f_ad uuid; f_kid uuid;
  v_now timestamptz := now();
  v_kid_first text;
begin
  -- ---------------- people ----------------
  select u.id, u.email into stf, stf_email from public.users u
   where u.status = 'approved' and u.role in ('instructor','admin')
     and exists (select 1 from public.staff s where s.user_id = u.id and s.active is not false)
   order by u.created_at limit 1;
  select u.id, u.email, s.id into ad, ad_email, ad_sid from public.users u
    join public.students s on s.user_id = u.id and s.active is not false and s.prog = 'adult' and s.unit_id is not null
   where u.status = 'approved' and u.role = 'student'
   order by u.created_at limit 1;
  select u.id, u.email, g.student_id into pa, pa_email, kid from public.users u
    join public.guardianships g on g.guardian_user_id = u.id and g.status = 'active' and g.access = 'manage'
    join public.students s on s.id = g.student_id and s.prog = 'kids' and s.active is not false and s.unit_id is not null
   where u.status = 'approved'
     and not exists (select 1 from public.students me where me.user_id = u.id)
   order by u.created_at limit 1;
  if stf is null or ad is null or pa is null then
    raise exception 'FAIL setup: need a staff user (%), an approved adult member (%), a parent with a kid (%)', stf, ad, pa;
  end if;
  select coalesce(nullif(btrim(first_name),''), split_part(btrim(full_name),' ',1)) into v_kid_first
    from public.students where id = kid;
  select array_agg(distinct unit_id) into v_units from public.students where id in (ad_sid, kid);
  perform pg_temp.ok('INFO staff ' || stf_email || ', adult ' || ad_email || ', parent ' || pa_email
                     || ', kid ' || v_kid_first || ', gyms ' || array_length(v_units, 1));

  -- ---------------- events ----------------
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('Challenge Day', v_today + 11, 'challenge_day', v_units, v_today + 5, v_today + 8) returning id into ev;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('Old Challenge Day', v_today - 1, 'challenge_day', v_units, v_today - 3, v_today - 2) returning id into ev_past;
  insert into public.events (title, "date", type, unit_ids)
  values ('Not a challenge', v_today + 3, 'competition', v_units) returning id into ev_other;

  -- ---------------- A. challenge_announce ----------------
  v_got := pg_temp.as_val(ad, ad_email, format('select public.challenge_announce(%L)::text', ev));
  perform pg_temp.expect_like('A1 a member cannot announce', v_got, 'ERR 42501%Staff only%');
  v_got := pg_temp.as_role('anon', format('select public.challenge_announce(%L)::text', ev));
  perform pg_temp.expect_like('A2 anon cannot announce', v_got, 'ERR 42501%permission denied%');
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L)::text', ev_past));
  perform pg_temp.expect_like('A3 a past event is refused', v_got, 'ERR %already happened%');
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L)::text', ev_other));
  perform pg_temp.expect_like('A4 a non Challenge Day event is refused', v_got, 'ERR %not a Challenge Day%');
  perform pg_temp.expect('A5 refusals sent nothing',
    (select count(*)::text from public.notifications where type = 'challenge_open'), '0');

  -- the expected audience, computed independently of the function
  select count(distinct x.uid) into v_expected from (
    select s.user_id as uid from public.students s
     where s.unit_id = any(v_units) and s.active is not false and s.user_id is not null
    union
    select g.guardian_user_id from public.guardianships g join public.students s on s.id = g.student_id
     where s.unit_id = any(v_units) and s.active is not false and g.status = 'active'
  ) x join public.users u on u.id = x.uid and u.status = 'approved';

  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L)::text', ev));
  perform pg_temp.expect('A6 staff announce returns the audience size', v_got, v_expected::text);
  if v_expected < 2 then raise exception 'FAIL A6: audience too small to prove anything (%)', v_expected; end if;
  perform pg_temp.expect('A7 one notification per user, all distinct',
    (select count(*) || '/' || count(distinct user_id) from public.notifications
      where type = 'challenge_open' and related_entity_id = ev), v_expected || '/' || v_expected);
  perform pg_temp.expect('A8 the parent got the kid''s notification (once)',
    (select count(*)::text from public.notifications where type = 'challenge_open' and user_id = pa), '1');
  perform pg_temp.expect('A9 the adult member got one',
    (select count(*)::text from public.notifications where type = 'challenge_open' and user_id = ad), '1');
  perform pg_temp.expect('A10 nobody unapproved got one',
    (select count(*)::text from public.notifications n join public.users u on u.id = n.user_id
      where n.type = 'challenge_open' and u.status is distinct from 'approved'), '0');
  perform pg_temp.expect_like('A11 title and body',
    (select title || ' | ' || body from public.notifications where type = 'challenge_open' and user_id = ad),
    'Challenge Day: sign ups are open | ' || to_char(v_today + 11, 'FMDay FMDD FMMonth') || ' · %. Sign up by '
      || to_char(v_today + 5, 'Dy FMDD Mon') || '.');
  perform pg_temp.expect('A12 the event is stamped',
    (select (challenge_announced_at is not null)::text from public.events where id = ev), 'true');
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L)::text', ev));
  perform pg_temp.expect('A13 a second call returns 0', v_got, '0');
  perform pg_temp.expect('A14 and sends nothing more',
    (select count(*)::text from public.notifications where type = 'challenge_open'), v_expected::text);

  -- ---------------- B. challenge_email_candidates ----------------
  -- the adult vs a guest, the kid vs a guest kid; both fights sent, both sides pending
  insert into public.challenge_entries (event_id, student_id, weight_kg, created_via) values (ev, ad_sid, 74, 'staff') returning id into e_ad;
  insert into public.challenge_entries (event_id, student_id, weight_kg, created_via) values (ev, kid, 30, 'staff') returning id into e_kid;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, weight_kg, created_via)
  values (ev, 'Daniel Price', 'Other Gym', 'blue', 'adult', 76, 'staff') returning id into e_g1;
  insert into public.challenge_entries (event_id, guest_name, guest_gym, guest_belt, guest_prog, weight_kg, created_via)
  values (ev, 'Noah Kent', 'Other Gym', 'grey/white', 'kids', 29, 'staff') returning id into e_g2;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at) values (ev, e_ad, e_g1, 'sent', now()) returning id into f_ad;
  insert into public.challenge_fights (event_id, entry_a, entry_b, state, sent_at) values (ev, e_kid, e_g2, 'sent', now()) returning id into f_kid;

  v_got := pg_temp.as_val(ad, ad_email, format('select count(*)::text from public.challenge_email_candidates(%L)', v_now));
  perform pg_temp.expect_like('B1 members cannot read candidates', v_got, 'ERR 42501%');
  v_got := pg_temp.as_role('service_role', format('select count(*)::text from public.challenge_email_candidates(%L)', v_now));
  perform pg_temp.expect_like('B2 service_role can', v_got, '%');
  if v_got like 'ERR%' then raise exception 'FAIL B2: %', v_got; end if;

  perform pg_temp.expect('B3 no guest ever appears',
    (select count(*)::text from public.challenge_email_candidates(v_now) c where c.entry_id in (e_g1, e_g2)), '0');
  select count(*) into v_n from public.email_recipients_for_student(ad_sid, 'challenge');
  perform pg_temp.expect('B4 the adult''s pending side: one row per recipient, period_key = fight',
    (select count(*) || ' ' || bool_and(period_key = f_ad::text) || ' ' || bool_and(not is_guardian)
       from public.challenge_email_candidates(v_now) c where c.fight_id = f_ad), v_n || ' true true');
  if v_n = 0 then raise exception 'FAIL B4: the adult has no email recipient'; end if;
  perform pg_temp.expect('B5 opponent details for the email',
    (select string_agg(distinct opponent_name || '|' || opponent_gym || '|' || opponent_belt || '|' || event_date, ',')
       from public.challenge_email_candidates(v_now) c where c.fight_id = f_ad),
    'Daniel Price|Other Gym|blue|' || (v_today + 11));
  select count(*) into v_n from public.email_recipients_for_student(kid, 'challenge');
  perform pg_temp.expect('B6 the kid''s side goes to guardians, with the child''s first name',
    (select count(*) || ' ' || bool_and(is_guardian) || ' ' || bool_and(first_name = v_kid_first) || ' ' || min(opponent_name)
       from public.challenge_email_candidates(v_now) c where c.fight_id = f_kid),
    v_n || ' true true Noah K.');
  if v_n = 0 then raise exception 'FAIL B6: the kid has no guardian address'; end if;

  -- the adult responds: their rows go
  v_got := pg_temp.as_val(ad, ad_email, format('select public.challenge_respond(%L, %L, %L)', f_ad, e_ad, 'confirmed'));
  perform pg_temp.expect('B7 the adult confirms', v_got, 'proposed');
  perform pg_temp.expect('B8 after responding, the adult''s rows are gone',
    (select count(*)::text from public.challenge_email_candidates(v_now) c where c.fight_id = f_ad), '0');

  -- the kid's rows: an email_sends row hides them, a real failure brings them back for a retry
  insert into public.email_sends (kind, period_key, student_id, recipient_email, status, error)
  select 'challenge', f_kid::text, kid, c.recipient, 'failed', 'sending'
    from public.challenge_email_candidates(v_now) c where c.fight_id = f_kid;
  perform pg_temp.expect('B9 an in-flight claim hides the row',
    (select count(*)::text from public.challenge_email_candidates(v_now) c where c.fight_id = f_kid), '0');
  update public.email_sends set error = 'Resend 500' where kind = 'challenge' and period_key = f_kid::text;
  perform pg_temp.expect('B10 a real failure comes back as a retry',
    (select string_agg(distinct attempt_status, ',') from public.challenge_email_candidates(v_now) c where c.fight_id = f_kid), 'failed');
  update public.email_sends set status = 'sent', error = null, sent_at = now() where kind = 'challenge' and period_key = f_kid::text;
  perform pg_temp.expect('B11 once sent, gone for good',
    (select count(*)::text from public.challenge_email_candidates(v_now) c where c.fight_id = f_kid), '0');

  -- a fresh pending fight after the event has passed (p_now later) never shows
  delete from public.email_sends where kind = 'challenge' and period_key = f_kid::text;
  perform pg_temp.expect('B12 after the event date, nothing is due',
    (select count(*)::text from public.challenge_email_candidates((v_today + 12)::timestamp at time zone 'Australia/Sydney')), '0');
  -- a draft or a pulled-out fight never shows
  update public.challenge_fights set b_response = 'declined' where id = f_kid;
  perform pg_temp.expect('B13 a pulled-out fight is not due',
    (select count(*)::text from public.challenge_email_candidates(v_now) c where c.fight_id = f_kid), '0');
end $$;

select line as "197 verify" from v197 order by n;

rollback;
