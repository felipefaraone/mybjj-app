-- 203_challenge_invites_verify.sql
--
-- Run AFTER 203 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/203_challenge_invites_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints "PASS ..."
-- (NOTICE, and the rows listed at the end); the first failure stops with "FAIL ...".
-- People are real and picked by SELECT: a staff user (instructor/admin), two adult
-- members with the app (one acts for themselves only, one is the fighter already signed
-- up), two kids (one with a guardian who has the app). Events, entries, fights,
-- attendance, weights and notifications are made here and rolled back.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v203 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v203 (line) values (p_line);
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
  st uuid; st_email text;
  ad uuid; ad_email text; ad_sid uuid;            -- the member invited (acts for themselves only)
  x_user uuid; x_email text; x_sid uuid;          -- the adult already signed up
  m2 uuid; m3 uuid; m4 uuid; m5 uuid;            -- adults: close + recent, old attendance, inactive, entered
  kid_e uuid; kid_i uuid; pa uuid; pa_email text; -- kid signed up, kid invited, the invited kid's guardian
  v_units uuid[];
  ev uuid; eX uuid; eM5 uuid; eK uuid;
  f1 uuid; f2 uuid; f3 uuid; eAD uuid; eM2 uuid; eKI uuid;
  v_got text; v_n int; r record;
begin
  -- ---------------- people ----------------
  select u.id, u.email into st, st_email from public.users u
   where u.status = 'approved' and u.role in ('instructor','admin')
   order by (u.role = 'instructor') desc, u.created_at limit 1;
  select u.id, u.email, s.id into ad, ad_email, ad_sid from public.users u
    join public.students s on s.user_id = u.id and s.active is not false and s.prog = 'adult' and s.unit_id is not null
   where u.status = 'approved' and u.role = 'student'
     and not exists (select 1 from public.guardianships g where g.guardian_user_id = u.id and g.status = 'active')
   order by u.created_at limit 1;
  select u.id, u.email, s.id into x_user, x_email, x_sid from public.students s
    join public.users u on u.id = s.user_id and u.status = 'approved'
   where s.active is not false and s.prog = 'adult' and s.unit_id is not null and s.id <> ad_sid
     and (u.id is distinct from st)
   order by s.created_at limit 1;
  if x_sid is null then   -- the staff user's own student row will do
    select u.id, u.email, s.id into x_user, x_email, x_sid from public.students s
      join public.users u on u.id = s.user_id and u.status = 'approved'
     where s.active is not false and s.prog = 'adult' and s.unit_id is not null and s.id <> ad_sid
     order by s.created_at limit 1;
  end if;
  select u.id, u.email, g.student_id into pa, pa_email, kid_i from public.users u
    join public.guardianships g on g.guardian_user_id = u.id and g.status = 'active' and g.access = 'manage'
    join public.students s on s.id = g.student_id and s.prog = 'kids' and s.active is not false and s.unit_id is not null
   where u.status = 'approved'
   order by u.created_at limit 1;
  select s.id into kid_e from public.students s
   where s.prog = 'kids' and s.active is not false and s.unit_id is not null and s.id <> kid_i
   order by s.created_at limit 1;
  if st is null or ad is null or x_sid is null or pa is null or kid_e is null then
    raise exception 'FAIL setup: need a staff user (%), an approved adult member with the app who is nobody''s guardian (%), a second adult with the app (%), a guardian (manage) of an active kid (%), a second kid (%)',
      st, ad, x_sid, pa, kid_e;
  end if;
  select array_agg(distinct unit_id) into v_units from public.students where id in (ad_sid, x_sid, kid_e, kid_i);
  select s.id into m2 from public.students s where s.active is not false and s.prog = 'adult' and s.unit_id = any(v_units)
     and s.id not in (ad_sid, x_sid) order by s.created_at limit 1;
  select s.id into m3 from public.students s where s.active is not false and s.prog = 'adult' and s.unit_id = any(v_units)
     and s.id not in (ad_sid, x_sid, m2) order by s.created_at limit 1;
  select s.id into m5 from public.students s where s.active is not false and s.prog = 'adult' and s.unit_id = any(v_units)
     and s.id not in (ad_sid, x_sid, m2, m3) order by s.created_at limit 1;
  select s.id into m4 from public.students s where s.active is false and s.prog = 'adult' and s.unit_id = any(v_units) limit 1;
  if m2 is null or m3 is null or m5 is null then raise exception 'FAIL setup: need 5 adult students at these gyms'; end if;
  perform pg_temp.ok('INFO staff ' || st_email || ', invited ' || ad_email || ', signed up ' || x_email || ', guardian ' || pa_email
    || ', inactive adult ' || coalesce(m4::text, 'none (check S2c skipped)'));

  -- ---------------- fixture ----------------
  -- profiles: X 75 kg / 178 cm / 30; AD 76 kg / 30 (close); M2 90 kg (far); M3 old attendance; M5 entered
  update public.students set weight_kg = 75, height_cm = 178, date_of_birth = v_today - interval '30 years' where id = x_sid;
  update public.students set weight_kg = 76, height_cm = null, date_of_birth = v_today - interval '30 years' where id = ad_sid;
  update public.students set weight_kg = 90, height_cm = 190, date_of_birth = v_today - interval '41 years' where id = m2;
  update public.students set weight_kg = 75 where id = m3;
  -- attendance: recent for AD, M2, M5, M4, kid_i; only 70 days ago for M3
  delete from public.attendance where student_id in (ad_sid, m2, m3, m5, kid_i, kid_e) or (m4 is not null and student_id = m4);
  insert into public.attendance (student_id, class_date, status, unit_id)
  select sid, d, 'present', (select unit_id from public.students where id = sid)
    from (values (ad_sid, v_today - 3), (m2, v_today - 10), (m5, v_today - 1), (kid_i, v_today - 2), (m3, v_today - 70)) t(sid, d);
  if m4 is not null then
    insert into public.attendance (student_id, class_date, status, unit_id) values (m4, v_today - 1, 'present', (select unit_id from public.students where id = m4));
  end if;

  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz203 day', v_today + 14, 'challenge_day', v_units, v_today + 7, v_today + 10) returning id into ev;
  insert into public.challenge_entries (event_id, student_id, weight_kg, created_via) values (ev, x_sid, 75, 'staff') returning id into eX;
  insert into public.challenge_entries (event_id, student_id, created_via, withdrawn_at) values (ev, m5, 'staff', now()) returning id into eM5;
  insert into public.challenge_entries (event_id, student_id, created_via) values (ev, kid_e, 'staff') returning id into eK;

  -- ---------------- A. shapes ----------------
  perform pg_temp.expect('A1 challenge_member_suggest returns the brief''s columns (no photo)',
    pg_get_function_result('public.challenge_member_suggest(uuid,integer)'::regprocedure),
    'TABLE(student_id uuid, name text, gym text, belt text, degree integer, prog text, weight_kg numeric, height_cm numeric, age integer, distance numeric)');
  perform pg_temp.expect('A2 challenge_email_candidates: 197''s columns, then is_invite',
    pg_get_function_result('public.challenge_email_candidates(timestamptz)'::regprocedure),
    'TABLE(fight_id uuid, entry_id uuid, student_id uuid, event_id uuid, period_key text, recipient text, recipient_name text, is_guardian boolean, first_name text, opponent_name text, opponent_gym text, opponent_belt text, opponent_degree integer, opponent_prog text, event_date date, pullouts_close_on date, unit_name text, attempt_status text, is_invite boolean)');
  select count(*) into v_n from public.challenge_entries a join public.challenge_entries b on b.event_id = a.event_id and b.id <> a.id
   cross join lateral public.challenge_entry_profile(a.id) pa1 cross join lateral public.challenge_entry_profile(b.id) pb1
   where public.challenge_distance(a.id, b.id) is distinct from (
      coalesce(abs( (public.challenge_belt_rank(pa1.belt,pa1.prog)*10 + least(pa1.degree,4)*2)
                  - (public.challenge_belt_rank(pb1.belt,pb1.prog)*10 + least(pb1.degree,4)*2))::numeric, 20)
    + coalesce(abs(pa1.weight_kg - pb1.weight_kg)::numeric, 15)
    + coalesce(abs(pa1.age - pb1.age)::numeric * case when pa1.prog = 'kids' then 3 else 1 end, 6)
    + coalesce(abs(pa1.height_cm - pb1.height_cm)::numeric / 4, 4));
  perform pg_temp.expect('A3 challenge_distance = 191''s formula on every entry pair (one shared source)', v_n::text, '0');

  -- ---------------- S. challenge_member_suggest ----------------
  perform pg_temp.expect_like('S1 a member is refused', pg_temp.as_val(ad, ad_email,
    format('select count(*)::text from public.challenge_member_suggest(%L)', eX)), 'ERR 42501%');
  -- The full list: a large p_limit (the function caps it at 50, 203 :172). Real members
  -- can outrank the fixture ones, so "is in" means: listed, or the list is full and the
  -- member's own distance is no closer than the last listed row (cut by the cap only).
  v_got := pg_temp.as_val(st, st_email, format('select string_agg(student_id::text, '','') from public.challenge_member_suggest(%L, 1000)', eX));
  v_n := pg_temp.as_val(st, st_email, format('select count(*)::text from public.challenge_member_suggest(%L, 1000)', eX))::int;
  declare v_max numeric; v_in text := '';
  begin
    v_max := pg_temp.as_val(st, st_email, format('select max(distance)::text from public.challenge_member_suggest(%L, 1000)', eX))::numeric;
    for r in select s.id, (position(s.id::text in coalesce(v_got,'')) > 0) as listed,
                    public._challenge_distance_core(p.prog, p.belt, p.degree, p.weight_kg, p.age, p.height_cm,
                      s.prog, s.belt, coalesce(s.degree,0), s.weight_kg, date_part('year', age(s.date_of_birth))::int, s.height_cm) as d
               from public.students s, public.challenge_entry_profile(eX) p where s.id in (ad_sid, m2) loop
      if not (r.listed or (v_n >= 50 and r.d >= v_max)) then
        raise exception 'FAIL S2a: member % (distance %) missing from a list of % (last distance %)', r.id, r.d, v_n, v_max;
      end if;
      v_in := v_in || case when r.listed then 'listed ' else 'past the 50 cap ' end;
    end loop;
    perform pg_temp.ok('PASS S2a the close, recent members are in  [' || btrim(v_in) || ', ' || v_n || ' rows]');
  end;
  perform pg_temp.expect('S2b not: old attendance only, already entered (even withdrawn), the entry''s own student, a kid',
    (position(m3::text in coalesce(v_got,'')) = 0 and position(m5::text in coalesce(v_got,'')) = 0
     and position(x_sid::text in coalesce(v_got,'')) = 0 and position(kid_i::text in coalesce(v_got,'')) = 0)::text, 'true');
  if m4 is not null then
    perform pg_temp.expect('S2c not: an inactive member', (position(m4::text in coalesce(v_got,'')) = 0)::text, 'true');
  end if;
  perform pg_temp.expect('S2d the default call returns at most 10 rows', pg_temp.as_val(st, st_email,
    format('select (count(*) <= 10)::text from public.challenge_member_suggest(%L)', eX)), 'true');
  v_got := pg_temp.as_val(st, st_email, format('select string_agg(student_id::text, '','') from public.challenge_member_suggest(%L, 50)', eX));
  select bool_and(s.prog = 'adult' and s.active is not false and s.unit_id = any(v_units)
        and exists (select 1 from public.attendance a where a.student_id = s.id and a.status = 'present' and a.class_date >= v_today - 56)
        and not exists (select 1 from public.challenge_entries e where e.event_id = ev and e.student_id = s.id))::text
    into v_got from public.students s where s.id = any(string_to_array(v_got, ',')::uuid[]);
  perform pg_temp.expect('S3 every row: same programme, active, at these gyms, trained in 56 days, not entered', v_got, 'true');
  -- order: the whole list by (distance, name); between the fixture rows only RELATIVE order
  v_got := pg_temp.as_val(st, st_email, format(
    'select (array_agg(m.distance order by o) = array_agg(m.distance order by m.distance, m.name, o)
             and coalesce((select (a.o < b.o) = ((a.distance, a.name) < (b.distance, b.name))
                             from (select x.*, row_number() over () o from public.challenge_member_suggest(%L, 1000) x) a,
                                  (select x.*, row_number() over () o from public.challenge_member_suggest(%L, 1000) x) b
                            where a.student_id = %L and b.student_id = %L), true))::text
       from (select x.*, row_number() over () o from public.challenge_member_suggest(%L, 1000) x) m', eX, eX, ad_sid, m2, eX));
  perform pg_temp.expect('S4 ordered by distance, then name (fixture rows: relative order only)', v_got, 'true');
  -- the formula, on the first listed member (whoever it is)
  v_got := pg_temp.as_val(st, st_email, format('select student_id::text || ''='' || distance::text from public.challenge_member_suggest(%L, 1000) limit 1', eX));
  select (split_part(v_got, '=', 2)::numeric = public._challenge_distance_core(p.prog, p.belt, p.degree, p.weight_kg, p.age, p.height_cm,
            s.prog, s.belt, coalesce(s.degree,0), s.weight_kg, date_part('year', age(s.date_of_birth))::int, s.height_cm))::text
    into v_got from public.challenge_entry_profile(eX) p, public.students s where s.id = split_part(v_got, '=', 1)::uuid;
  perform pg_temp.expect('S5 distance is the shared formula on the member''s profile', v_got, 'true');
  v_got := pg_temp.as_val(st, st_email, format(
    'select string_agg(prog || '':'' || (name ~ ''^\S+( [A-Z]\.)?$'')::text, '','') from public.challenge_member_suggest(%L)', eK));
  perform pg_temp.expect_like('S6 for a kid: kids only, named "First L."', v_got, 'kids:true%');
  if v_got like '%adult%' or v_got like '%false%' then raise exception 'FAIL S6b: %', v_got; end if;
  perform pg_temp.expect('S7 p_limit caps the rows', pg_temp.as_val(st, st_email, format('select count(*)::text from public.challenge_member_suggest(%L, 1)', eX)), '1');

  -- ---------------- I. challenge_invite_fight ----------------
  perform pg_temp.expect_like('I1 a member is refused', pg_temp.as_val(ad, ad_email,
    format('select public.challenge_invite_fight(%L, %L)::text', eX, ad_sid)), 'ERR 42501%');
  perform pg_temp.expect_like('I2 a kid cannot be invited to an adult''s fight', pg_temp.as_val(st, st_email,
    format('select public.challenge_invite_fight(%L, %L)::text', eX, kid_i)), 'ERR % Adults fight adults and kids fight kids');
  perform pg_temp.expect_like('I3 someone already entered (withdrawn too) cannot be invited', pg_temp.as_val(st, st_email,
    format('select public.challenge_invite_fight(%L, %L)::text', eX, m5)), 'ERR % already in this Challenge Day''s sign ups');
  f1 := pg_temp.as_val(st, st_email, format('select public.challenge_invite_fight(%L, %L)::text', eX, ad_sid))::uuid;
  select case when entry_a = eX then entry_b else entry_a end into eAD from public.challenge_fights where id = f1;
  perform pg_temp.expect('I4 one step: a DRAFT fight X vs the new entry, at the end of the order',
    (select concat_ws('|', state, entry_a = eX, bout_order = (select max(bout_order) from public.challenge_fights where event_id = ev and state <> 'cancelled'))
       from public.challenge_fights where id = f1), 'draft|t|t');
  perform pg_temp.expect('I5 the entry: staff add + invite stamp (invited_by = the coach), weight snapshot from the profile',
    (select concat_ws('|', student_id = ad_sid, created_via, created_by = st, invited_by = st, invited_at is not null, invite_declined_at is null, weight_kg)
       from public.challenge_entries where id = eAD), 't|staff|t|t|t|t|76');
  perform pg_temp.expect_like('I6 the signed up side is no longer free', pg_temp.as_val(st, st_email,
    format('select public.challenge_invite_fight(%L, %L)::text', eX, m2)), 'ERR % already has a fight');
  perform pg_temp.expect('I7 board: the new entry is invited',
    pg_temp.as_val(st, st_email, format('select x->>''invited'' from jsonb_array_elements(public.challenge_board(%L)->''entries'') x where x->>''entry_id'' = %L', ev, eAD)), 'true');
  perform pg_temp.expect('I8 board: entries added before stay not invited',
    pg_temp.as_val(st, st_email, format('select x->>''invited'' from jsonb_array_elements(public.challenge_board(%L)->''entries'') x where x->>''entry_id'' = %L', ev, eX)), 'false');
  perform pg_temp.expect('I9 the invited member sees nothing while the fight is a draft',
    pg_temp.as_val(ad, ad_email, format('select concat_ws(''|'', coalesce(p->>''entry_id'',''null''), coalesce(p->>''status'',''null''), p->>''invited'') from jsonb_array_elements(public.challenge_my_status(%L)->''people'') p where p->>''student_id'' = %L', ev, ad_sid)),
    'null|null|false');

  -- ---------------- N. send: the invite words ----------------
  delete from public.notifications where related_entity_id = f1;
  perform pg_temp.expect('N1 send', pg_temp.as_val(st, st_email, format('select public.challenge_send_fights(%L, array[%L]::uuid[])::text', ev, f1)), '1');
  perform pg_temp.expect('N2 the invited member: invite title and words',
    (select string_agg(n.title || ' / ' || n.body, ' ;; ') from public.notifications n where n.related_entity_id = f1 and n.user_id = ad),
    'Challenge Day invite / A coach thinks you''d be a good match for ' || public._challenge_display_name(eX) || '. Want to fight?');
  perform pg_temp.expect_like('N3 the signed up side: the usual "you have an opponent"',
    (select string_agg(n.title, ' ;; ') from public.notifications n where n.related_entity_id = f1 and n.user_id = x_user), 'Challenge Day: you have an opponent');
  perform pg_temp.expect('N4 my_status: opponent found, invited',
    pg_temp.as_val(ad, ad_email, format('select concat_ws(''|'', p->>''status'', p->>''invited'', p->''fight''->''opponent''->>''name'') from jsonb_array_elements(public.challenge_my_status(%L)->''people'') p where p->>''student_id'' = %L', ev, ad_sid)),
    'opponent_found|true|' || public._challenge_display_name(eX));
  perform pg_temp.expect('N5 email candidates: is_invite on the invited side only',
    (select string_agg(distinct (c.entry_id = eAD)::text || '=' || c.is_invite::text, ',') from public.challenge_email_candidates(now()) c where c.fight_id = f1),
    case when exists (select 1 from public.email_recipients_for_student(x_sid, 'challenge')) then 'false=false,true=true' else 'true=true' end);

  -- ---------------- D. decline: the invitation leaves the event ----------------
  delete from public.notifications where related_entity_id = f1;
  perform pg_temp.expect('D1 Can''t make it (challenge_respond declined)', pg_temp.as_val(ad, ad_email,
    format('select public.challenge_respond(%L, %L, ''declined'', ''Busy'')', f1, eAD)), 'pulled_out');
  perform pg_temp.expect('D2 the fight is cancelled: no response, no reason, no late mark (off the card)',
    (select concat_ws('|', state, coalesce(a_response,'-'), coalesce(b_response,'-'), coalesce(pullout_reason,'null'), coalesce(pullout_late::text,'null')) from public.challenge_fights where id = f1),
    'cancelled|pending|pending|null|false');
  perform pg_temp.expect('D3 the entry: withdrawn, declined stamp, no reason (kept: the fight cascades from it)',
    (select concat_ws('|', withdrawn_at is not null, invite_declined_at is not null, coalesce(withdraw_reason,'null')) from public.challenge_entries where id = eAD), 't|t|null');
  perform pg_temp.expect('D4 the opponent is looking again, as after any pull out',
    public.challenge_entry_status(eX), 'looking_again');
  perform pg_temp.expect('D5 ... and told so',
    (select string_agg(n.type || ' / ' || n.title, ' ;; ') from public.notifications n where n.related_entity_id = f1 and n.user_id = x_user and n.type <> 'challenge_pull_out'),
    'challenge_looking_again / Your Challenge Day opponent pulled out');
  perform pg_temp.expect('D6 staff are told it was a declined invite',
    (select (count(*) > 0)::text from public.notifications n where n.type = 'challenge_pull_out' and n.related_entity_id = f1 and n.title like '% declined the Challenge Day invite'), 'true');
  perform pg_temp.expect('D7 board: the entry is gone, the fight too',
    pg_temp.as_val(st, st_email, format('select concat_ws(''|'',
       (select count(*) from jsonb_array_elements(b->''entries'') x where x->>''entry_id'' = %L),
       (select count(*) from jsonb_array_elements(b->''fights'') x where x->>''fight_id'' = %L))
       from public.challenge_board(%L) b', eAD, f1, ev)), '0|0');
  perform pg_temp.expect('D8 the member reads no entry (can sign up)',
    pg_temp.as_val(ad, ad_email, format('select concat_ws(''|'', coalesce(p->>''entry_id'',''null''), coalesce(p->>''status'',''null''), p->>''invited'') from jsonb_array_elements(public.challenge_my_status(%L)->''people'') p where p->>''student_id'' = %L', ev, ad_sid)),
    'null|null|false');
  perform pg_temp.expect('D9 a declined member is not suggested again',
    pg_temp.as_val(st, st_email, format('select count(*)::text from public.challenge_member_suggest(%L, 50) where student_id = %L', eX, ad_sid)), '0');
  perform pg_temp.expect('D10 no email candidate left for the cancelled fight',
    (select count(*)::text from public.challenge_email_candidates(now()) c where c.fight_id = f1), '0');

  -- ---------------- C. confirmed, then pulls out: the normal path ----------------
  f2 := pg_temp.as_val(st, st_email, format('select public.challenge_invite_fight(%L, %L)::text', eX, m2))::uuid;
  select case when entry_a = eX then entry_b else entry_a end into eM2 from public.challenge_fights where id = f2;
  perform pg_temp.as_val(st, st_email, format('select public.challenge_send_fights(%L, array[%L]::uuid[])::text', ev, f2));
  perform pg_temp.expect('C1 confirmed (by the coach for them)', pg_temp.as_val(st, st_email, format('select public.challenge_confirm_for(%L, %L)', f2, eM2)), 'proposed');
  perform pg_temp.expect('C2 once confirmed, no longer an invitation (board)',
    pg_temp.as_val(st, st_email, format('select x->>''invited'' from jsonb_array_elements(public.challenge_board(%L)->''entries'') x where x->>''entry_id'' = %L', ev, eM2)), 'false');
  perform pg_temp.as_val(st, st_email, format('select public.challenge_staff_pull_out(%L, ''Knee'')::text', eM2));
  perform pg_temp.expect('C3 then a pull out is the normal one: fight pulled_out with the reason, entry listed, no declined stamp',
    (select concat_ws('|', public.challenge_fight_status(f), coalesce(f.pullout_reason,'null'), e.invite_declined_at is null, e.withdraw_reason)
       from public.challenge_fights f, public.challenge_entries e where f.id = f2 and e.id = eM2), 'pulled_out|Knee|t|Knee');
  perform pg_temp.expect('C4 ... and still on the board (Pulled out)',
    pg_temp.as_val(st, st_email, format('select x->>''withdrawn'' from jsonb_array_elements(public.challenge_board(%L)->''entries'') x where x->>''entry_id'' = %L', ev, eM2)), 'true');

  -- ---------------- K. a kid: the guardian is invited ----------------
  f3 := pg_temp.as_val(st, st_email, format('select public.challenge_invite_fight(%L, %L)::text', eK, kid_i))::uuid;
  select case when entry_a = eK then entry_b else entry_a end into eKI from public.challenge_fights where id = f3;
  delete from public.notifications where related_entity_id = f3;
  perform pg_temp.as_val(st, st_email, format('select public.challenge_send_fights(%L, array[%L]::uuid[])::text', ev, f3));
  select coalesce(nullif(btrim(first_name),''), split_part(btrim(full_name),' ',1)) into v_got from public.students where id = kid_i;
  perform pg_temp.expect('K1 the guardian: invite words with the child''s first name',
    (select string_agg(n.title || ' / ' || n.body, ' ;; ') from public.notifications n where n.related_entity_id = f3 and n.user_id = pa),
    'Challenge Day invite / A coach thinks ' || v_got || ' would be a good match for ' || rtrim(public._challenge_display_name(eK), '.') || '. Want ' || v_got || ' to fight?');
  perform pg_temp.expect('K2 the guardian''s my_status: invited',
    pg_temp.as_val(pa, pa_email, format('select concat_ws(''|'', p->>''status'', p->>''invited'') from jsonb_array_elements(public.challenge_my_status(%L)->''people'') p where p->>''student_id'' = %L', ev, kid_i)),
    'opponent_found|true');

  -- ---------------- G. grants ----------------
  perform pg_temp.expect('G1 grants: suggest / invite authenticated not anon; internals and candidates closed',
    has_function_privilege('authenticated','public.challenge_member_suggest(uuid,integer)','execute')::text
    || has_function_privilege('anon','public.challenge_member_suggest(uuid,integer)','execute')::text
    || has_function_privilege('authenticated','public.challenge_invite_fight(uuid,uuid)','execute')::text
    || has_function_privilege('anon','public.challenge_invite_fight(uuid,uuid)','execute')::text
    || has_function_privilege('authenticated','public._challenge_invite_pending(uuid)','execute')::text
    || has_function_privilege('authenticated','public._challenge_notify_invite(uuid,uuid,text)','execute')::text
    || has_function_privilege('authenticated','public.challenge_email_candidates(timestamptz)','execute')::text
    || has_function_privilege('service_role','public.challenge_email_candidates(timestamptz)','execute')::text,
    'truefalsetruefalsefalsefalsefalsetrue');
end $$;

select line from v203 order by n;

rollback;
