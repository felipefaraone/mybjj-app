-- 204_challenge_same_sex_verify.sql
--
-- Run AFTER 204 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/204_challenge_same_sex_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints "PASS ..."
-- (NOTICE, and the rows listed at the end); the first failure stops with "FAIL ...".
-- People are real and picked by SELECT: a staff user (instructor/admin), four active adults
-- and two active kids at a gym. Their sex, birth date, belt, weight and attendance are set
-- here; the event, the guests (adults and kids of every age the rule cares about), the
-- fights and the invitations are made here. All rolled back.
-- INFO E0 reports how many fights that already exist (not cancelled) the rule would refuse.
-- 204 leaves them as they are; the number should be 0.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v204 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v204 (line) values (p_line);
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
  c_refused constant text := 'ERR P0001 Adults and teens are only matched with the same sex.';
  st uuid; st_email text;
  am uuid; mf uuid; mm uuid; mo uuid;     -- adults: entered (Male); members not signed up: Female, 'm', Other
  kf11 uuid; kf14 uuid;                    -- kids not signed up: Female 11, Female 14
  v_units uuid[]; v_unit uuid; v_unit_name text;
  ev uuid; eAm uuid;
  gF uuid; gM uuid; gN uuid; gO uuid; gP uuid;                            -- adult guests
  k10M uuid; k11F uuid; k12F uuid; k13M uuid; k14F uuid; k15M uuid; kNM uuid;   -- kid guests
  v_got text; v_n int;
begin
  -- ---------------- E0. fights that exist ----------------
  select count(*) into v_n
    from public.challenge_fights f
    cross join lateral public.challenge_entry_profile(f.entry_a) pa
    cross join lateral public.challenge_entry_profile(f.entry_b) pb
   where f.state <> 'cancelled'
     and not public._challenge_sex_ok(pa.gender, pa.age, pa.prog, pb.gender, pb.age, pb.prog);
  perform pg_temp.ok('INFO E0 existing non-cancelled fights the rule would refuse: ' || v_n || ' (should be 0; 204 leaves them as they are)');

  -- ---------------- people ----------------
  select u.id, u.email into st, st_email from public.users u
   where u.status = 'approved' and u.role in ('instructor','admin')
   order by (u.role = 'instructor') desc, u.created_at limit 1;
  -- the gym with the most active kids (then adults) holds everyone
  select s.unit_id into v_unit from public.students s
   where s.active is not false and s.unit_id is not null
   group by s.unit_id
  having count(*) filter (where s.prog = 'kids') >= 2 and count(*) filter (where s.prog = 'adult') >= 4
   order by count(*) filter (where s.prog = 'kids') desc limit 1;
  select array_agg(id order by n) into v_units from (
    select s.id, row_number() over (order by s.created_at) n from public.students s
     where s.active is not false and s.prog = 'adult' and s.unit_id = v_unit) q where n <= 4;
  am := v_units[1]; mf := v_units[2]; mm := v_units[3]; mo := v_units[4];
  select array_agg(id order by n) into v_units from (
    select s.id, row_number() over (order by s.created_at) n from public.students s
     where s.active is not false and s.prog = 'kids' and s.unit_id = v_unit) q where n <= 2;
  kf11 := v_units[1]; kf14 := v_units[2];
  if st is null or v_unit is null or mo is null or kf14 is null then
    raise exception 'FAIL setup: need a staff user (%) and a gym with 4 active adults and 2 active kids (%)', st, v_unit;
  end if;
  select name into v_unit_name from public.units where id = v_unit;
  perform pg_temp.ok('INFO staff ' || st_email || ', gym ' || coalesce(v_unit_name, v_unit::text));

  -- ---------------- fixture ----------------
  -- adults: one profile (white 0, 75 kg, 178 cm, 30) so the members not signed up sort first
  update public.students set belt = 'white', degree = 0, weight_kg = 75, height_cm = 178,
         date_of_birth = v_today - interval '30 years 2 days'
   where id in (am, mf, mm, mo);
  update public.students set gender = 'Male'   where id = am;
  update public.students set gender = 'Female' where id = mf;
  update public.students set gender = 'm'      where id = mm;    -- a legacy short code reads as Male
  update public.students set gender = 'Other'  where id = mo;    -- 'Other' reads as not set
  update public.students set belt = 'white', degree = 0, weight_kg = 30, height_cm = 140 where id in (kf11, kf14);
  update public.students set gender = 'Female', date_of_birth = v_today - interval '11 years 2 days' where id = kf11;
  update public.students set gender = 'Female', date_of_birth = v_today - interval '14 years 2 days' where id = kf14;
  delete from public.attendance where student_id in (mf, mm, mo, kf11, kf14);
  insert into public.attendance (student_id, class_date, status, unit_id)
  select sid, v_today - 2, 'present', v_unit from unnest(array[mf, mm, mo, kf11, kf14]) sid;

  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz204 day', v_today + 14, 'challenge_day', array[v_unit], v_today + 7, v_today + 10) returning id into ev;
  insert into public.challenge_entries (event_id, student_id, weight_kg, created_via) values (ev, am, 75, 'staff') returning id into eAm;

  -- guests through challenge_add_guest as staff (p_gender last; one without it, as the app before 204 calls it)
  gF := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 gF', 'zz gym', 'white', 'adult', 0, 30, 75, 178, 'Female')::text$q$, ev))::uuid;
  gM := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 gM', 'zz gym', 'white', 'adult', 0, 30, 75, 178, ' male ')::text$q$, ev))::uuid;
  gO := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 gO', 'zz gym', 'white', 'adult', 0, 30, 75, 178, 'Other')::text$q$, ev))::uuid;
  gP := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 gP', 'zz gym', 'white', 'adult', 0, 30, 75, 178, '')::text$q$, ev))::uuid;
  gN := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(p_event => %L, p_name => 'zz204 gN', p_gym => 'zz gym', p_belt => 'white', p_prog => 'adult', p_degree => 0, p_age => 30, p_weight_kg => 75, p_height_cm => 178)::text$q$, ev))::uuid;
  k10M := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 k10M', 'zz gym', 'white', 'kids', 0, 10, 30, 140, 'Male')::text$q$, ev))::uuid;
  k11F := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 k11F', 'zz gym', 'white', 'kids', 0, 11, 30, 140, 'Female')::text$q$, ev))::uuid;
  k12F := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 k12F', 'zz gym', 'white', 'kids', 0, 12, 30, 140, 'Female')::text$q$, ev))::uuid;
  k13M := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 k13M', 'zz gym', 'white', 'kids', 0, 13, 30, 140, 'Male')::text$q$, ev))::uuid;
  k14F := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 k14F', 'zz gym', 'white', 'kids', 0, 14, 30, 140, 'Female')::text$q$, ev))::uuid;
  k15M := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 k15M', 'zz gym', 'white', 'kids', 0, 15, 30, 140, 'Male')::text$q$, ev))::uuid;
  kNM := pg_temp.as_val(st, st_email, format($q$select public.challenge_add_guest(%L, 'zz204 kNM', 'zz gym', 'white', 'kids', 0, null, 30, 140, 'Male')::text$q$, ev))::uuid;
  -- a raw 'Other' on a guest (only possible by hand) still reads as not set
  update public.challenge_entries set guest_gender = 'Other' where id = gO;

  -- ---------------- R. the rule ----------------
  perform pg_temp.expect('R1 adults M vs F: refused',            public._challenge_sex_ok('Male',30,'adult','Female',30,'adult')::text, 'false');
  perform pg_temp.expect('R2 adults m vs F (short codes, case, spaces): refused', public._challenge_sex_ok(' m ',30,'adult','FEMALE',25,'adult')::text, 'false');
  perform pg_temp.expect('R3 adults M vs male: allowed',          public._challenge_sex_ok('Male',30,'adult','male',22,'adult')::text, 'true');
  perform pg_temp.expect('R4 not set never refused (null / empty / Other / Prefer not to say)',
    public._challenge_sex_ok('Male',30,'adult',null,30,'adult')::text || public._challenge_sex_ok('','30','adult','Female',30,'adult')::text
    || public._challenge_sex_ok('Other',30,'adult','Female',30,'adult')::text || public._challenge_sex_ok('Male',30,'adult','Prefer not to say',30,'adult')::text
    || public._challenge_sex_ok('Male',14,'kids','other',10,'kids')::text, 'truetruetruetruetrue');
  perform pg_temp.expect('R5 kids 10 M vs 11 F: allowed',         public._challenge_sex_ok('Male',10,'kids','Female',11,'kids')::text, 'true');
  perform pg_temp.expect('R6 kids 12 M vs 12 F: allowed',         public._challenge_sex_ok('Male',12,'kids','Female',12,'kids')::text, 'true');
  perform pg_temp.expect('R7 kids 13 M vs 12 F: refused (13 is a teen)', public._challenge_sex_ok('Male',13,'kids','Female',12,'kids')::text, 'false');
  perform pg_temp.expect('R8 kids 10 M vs 14 F: refused',         public._challenge_sex_ok('Male',10,'kids','Female',14,'kids')::text, 'false');
  perform pg_temp.expect('R9 kid no age M vs 12 F: allowed (no age = under 13)', public._challenge_sex_ok('Male',null,'kids','Female',12,'kids')::text, 'true');
  perform pg_temp.expect('R10 kid no age M vs 13 F: refused',     public._challenge_sex_ok('Male',null,'kids','Female',13,'kids')::text, 'false');
  perform pg_temp.expect('R11 kids no age vs no age, M vs F: allowed', public._challenge_sex_ok('Male',null,'kids','Female',null,'kids')::text, 'true');
  perform pg_temp.expect('R12 adults under 13 are still adults: refused', public._challenge_sex_ok('Male',12,'adult','Female',12,'adult')::text, 'false');
  perform pg_temp.expect('R13 adult no age M vs F: refused',      public._challenge_sex_ok('Male',null,'adult','Female',null,'adult')::text, 'false');

  -- ---------------- A. shapes, guest gender, grants ----------------
  perform pg_temp.expect('A1 challenge_entry_profile ends with gender',
    pg_get_function_result('public.challenge_entry_profile(uuid)'::regprocedure),
    'TABLE(entry_id uuid, event_id uuid, student_id uuid, is_guest boolean, prog text, belt text, degree integer, age integer, weight_kg integer, height_cm integer, gym text, unit_id uuid, withdrawn boolean, gender text)');
  perform pg_temp.expect('A2 challenge_suggest ends with gender',
    pg_get_function_result('public.challenge_suggest(uuid)'::regprocedure),
    'TABLE(entry_id uuid, name text, gym text, belt text, degree integer, prog text, age integer, weight_kg integer, height_cm integer, distance numeric, gender text)');
  perform pg_temp.expect('A3 challenge_member_suggest ends with gender',
    pg_get_function_result('public.challenge_member_suggest(uuid,integer)'::regprocedure),
    'TABLE(student_id uuid, name text, gym text, belt text, degree integer, prog text, weight_kg numeric, height_cm numeric, age integer, distance numeric, gender text)');
  perform pg_temp.expect('A4 guest gender stored: Female, '' male ''->Male, Other->not set, ''''->not set, no p_gender->not set',
    (select string_agg(coalesce(guest_gender, '-'), ',' order by guest_name) from public.challenge_entries
      where id in (gF, gM, gP, gN)) || ',' || (select count(*) from public.challenge_entries where id = gO)::text,
    'Female,Male,-,-,1');
  perform pg_temp.expect('A5 profile gender: member from students.gender, guest from guest_gender',
    (select gender from public.challenge_entry_profile(eAm)) || ',' || (select gender from public.challenge_entry_profile(gF)), 'Male,Female');
  perform pg_temp.expect('A6 board entries carry gender (member Male, guest Female)',
    pg_temp.as_val(st, st_email, format($q$select string_agg(x->>'gender', ',' order by x->>'name') from jsonb_array_elements(public.challenge_board(%L)->'entries') x where x->>'entry_id' in (%L, %L)$q$, ev, eAm, gF)),
    (select string_agg(g, ',' order by nm) from (values ((select full_name from public.students where id = am), 'Male'), ('zz204 gF', 'Female')) v(nm, g)));
  perform pg_temp.expect('A7 grants: the rule and the profile are internal',
    has_function_privilege('authenticated','public._challenge_sex_ok(text,integer,text,text,integer,text)','execute')::text
    || has_function_privilege('authenticated','public._challenge_gender_norm(text)','execute')::text
    || has_function_privilege('authenticated','public.challenge_entry_profile(uuid)','execute')::text
    || has_function_privilege('authenticated','public.challenge_suggest(uuid)','execute')::text
    || has_function_privilege('anon','public.challenge_suggest(uuid)','execute')::text, 'falsefalsefalsetruefalse');

  -- ---------------- S. challenge_suggest (signed up) ----------------
  perform pg_temp.expect('S1 adult Male: Female guest left out; Male, not set and Other in',
    pg_temp.as_val(st, st_email, format($q$select string_agg(name, ',' order by name) from public.challenge_suggest(%L) where name like 'zz204%%'$q$, eAm)),
    'zz204 gM,zz204 gN,zz204 gO,zz204 gP');
  perform pg_temp.expect('S2 adult Female guest: Male member and Male guest left out',
    pg_temp.as_val(st, st_email, format($q$select string_agg(name, ',' order by name) from public.challenge_suggest(%L) where name like 'zz204%%' or entry_id = %L$q$, gF, eAm)),
    'zz204 gN,zz204 gO,zz204 gP');
  perform pg_temp.expect('S3 kid 10 M: girls under 13 in, 14 F out, boys any age in',
    pg_temp.as_val(st, st_email, format($q$select string_agg(name, ',' order by name) from public.challenge_suggest(%L) where name like 'zz204%%'$q$, k10M)),
    'zz204 k11F,zz204 k12F,zz204 k13M,zz204 k15M,zz204 kNM');
  perform pg_temp.expect('S4 kid no age M counts as under 13: 14 F out only',
    pg_temp.as_val(st, st_email, format($q$select string_agg(name, ',' order by name) from public.challenge_suggest(%L) where name like 'zz204%%'$q$, kNM)),
    'zz204 k10M,zz204 k11F,zz204 k12F,zz204 k13M,zz204 k15M');
  perform pg_temp.expect('S5 teen in kids, 14 F: only girls',
    pg_temp.as_val(st, st_email, format($q$select string_agg(name, ',' order by name) from public.challenge_suggest(%L) where name like 'zz204%%'$q$, k14F)),
    'zz204 k11F,zz204 k12F');
  perform pg_temp.expect('S6 teen in kids, 13 M: only boys',
    pg_temp.as_val(st, st_email, format($q$select string_agg(name, ',' order by name) from public.challenge_suggest(%L) where name like 'zz204%%'$q$, k13M)),
    'zz204 k10M,zz204 k15M,zz204 kNM');
  perform pg_temp.expect('S7 kid 12 F: boys under 13 (and no age) in, 13 M and 15 M out',
    pg_temp.as_val(st, st_email, format($q$select string_agg(name, ',' order by name) from public.challenge_suggest(%L) where name like 'zz204%%'$q$, k12F)),
    'zz204 k10M,zz204 k11F,zz204 k14F,zz204 kNM');
  perform pg_temp.expect('S8 rows carry gender',
    pg_temp.as_val(st, st_email, format($q$select string_agg(coalesce(gender,'-'), ',' order by name) from public.challenge_suggest(%L) where name like 'zz204%%'$q$, eAm)),
    'Male,-,Other,-');

  -- ---------------- M. challenge_member_suggest (not signed up) ----------------
  -- The fixture members share the entry's profile (distance 0), so the 50 cap never hides them.
  perform pg_temp.expect('M1 adult Male: the Female member out, ''m'' and Other in',
    pg_temp.as_val(st, st_email, format($q$select concat_ws(',', bool_or(student_id = %L)::text, bool_or(student_id = %L)::text, bool_or(student_id = %L)::text) from public.challenge_member_suggest(%L, 1000)$q$, mf, mm, mo, eAm)),
    'false,true,true');
  perform pg_temp.expect('M2 adult Male: no Female member at all in the list',
    pg_temp.as_val(st, st_email, format($q$select count(*)::text from public.challenge_member_suggest(%L, 1000) where lower(btrim(gender)) in ('female','f')$q$, eAm)), '0');
  perform pg_temp.expect('M3 adult Female guest: the Female and Other members in, ''m'' out; no Male at all',
    pg_temp.as_val(st, st_email, format($q$select concat_ws(',', bool_or(student_id = %L)::text, bool_or(student_id = %L)::text, bool_or(student_id = %L)::text, count(*) filter (where lower(btrim(gender)) in ('male','m'))) from public.challenge_member_suggest(%L, 1000)$q$, mf, mm, mo, gF)),
    'true,false,true,0');
  perform pg_temp.expect('M4 kid 10 M: the 11 F member in, the 14 F member out',
    pg_temp.as_val(st, st_email, format($q$select concat_ws(',', bool_or(student_id = %L)::text, bool_or(student_id = %L)::text) from public.challenge_member_suggest(%L, 1000)$q$, kf11, kf14, k10M)),
    'true,false');
  perform pg_temp.expect('M5 kid 14 F: both girls in',
    pg_temp.as_val(st, st_email, format($q$select concat_ws(',', bool_or(student_id = %L)::text, bool_or(student_id = %L)::text) from public.challenge_member_suggest(%L, 1000)$q$, kf11, kf14, k14F)),
    'true,true');
  perform pg_temp.expect('M6 rows carry gender (the Other member)',
    pg_temp.as_val(st, st_email, format($q$select gender from public.challenge_member_suggest(%L, 1000) where student_id = %L$q$, eAm, mo)), 'Other');

  -- ---------------- C. challenge_create_fight ----------------
  perform pg_temp.expect('C1 adult Male vs Female guest: refused',
    pg_temp.as_val(st, st_email, format('select public.challenge_create_fight(%L, %L, %L)::text', ev, eAm, gF)), c_refused);
  perform pg_temp.expect('C2 kid 14 F vs kid 10 M: refused',
    pg_temp.as_val(st, st_email, format('select public.challenge_create_fight(%L, %L, %L)::text', ev, k14F, k10M)), c_refused);
  perform pg_temp.expect('C3 kid 13 M vs kid 12 F: refused',
    pg_temp.as_val(st, st_email, format('select public.challenge_create_fight(%L, %L, %L)::text', ev, k12F, k13M)), c_refused);
  perform pg_temp.expect('C4 nothing was created by a refusal',
    (select count(*) from public.challenge_fights where event_id = ev)::text, '0');
  perform pg_temp.expect_like('C5 kid 11 F vs kid 10 M: created',
    pg_temp.as_val(st, st_email, format('select public.challenge_create_fight(%L, %L, %L)::text', ev, k11F, k10M)), '________-____-____-____-____________');
  perform pg_temp.expect_like('C6 adult Male vs Other guest: created (Other = not set)',
    pg_temp.as_val(st, st_email, format('select public.challenge_create_fight(%L, %L, %L)::text', ev, eAm, gO)), '________-____-____-____-____________');
  perform pg_temp.expect_like('C7 Female guest vs not set guest: created',
    pg_temp.as_val(st, st_email, format('select public.challenge_create_fight(%L, %L, %L)::text', ev, gF, gN)), '________-____-____-____-____________');
  perform pg_temp.expect_like('C8 kid 12 F vs kid no age M: created',
    pg_temp.as_val(st, st_email, format('select public.challenge_create_fight(%L, %L, %L)::text', ev, k12F, kNM)), '________-____-____-____-____________');

  -- ---------------- I. challenge_invite_fight ----------------
  perform pg_temp.expect('I1 adult Male guest invites the Female member: refused, nobody added',
    pg_temp.as_val(st, st_email, format('select public.challenge_invite_fight(%L, %L)::text', gM, mf))
    || ' / ' || (select count(*) from public.challenge_entries where event_id = ev and student_id = mf), c_refused || ' / 0');
  perform pg_temp.expect('I2 kid 15 M invites the 11 F member: refused, nobody added',
    pg_temp.as_val(st, st_email, format('select public.challenge_invite_fight(%L, %L)::text', k15M, kf11))
    || ' / ' || (select count(*) from public.challenge_entries where event_id = ev and student_id = kf11), c_refused || ' / 0');
  perform pg_temp.expect_like('I3 adult Male guest invites the ''m'' member: invited',
    pg_temp.as_val(st, st_email, format('select public.challenge_invite_fight(%L, %L)::text', gM, mm)), '________-____-____-____-____________');
  perform pg_temp.expect_like('I4 kid 14 F invites the 14 F member: invited',
    pg_temp.as_val(st, st_email, format('select public.challenge_invite_fight(%L, %L)::text', k14F, kf14)), '________-____-____-____-____________');
  perform pg_temp.expect_like('I5 adult not set guest invites the Female member: invited',
    pg_temp.as_val(st, st_email, format('select public.challenge_invite_fight(%L, %L)::text', gP, mf)), '________-____-____-____-____________');

  -- ---------------- U. Edit details (challenge_update_entry) ----------------
  perform pg_temp.as_val(st, st_email, format('select public.challenge_update_entry(p_entry => %L, p_weight_kg => 76, p_height_cm => null)::text', eAm));
  perform pg_temp.expect('U1 no p_gender (the app before 204): weight saved, sex unchanged',
    (select weight_kg || ',' || gender from public.students where id = am), '76,Male');
  perform pg_temp.as_val(st, st_email, format($q$select public.challenge_update_entry(%L, 76, null, 'Female')::text$q$, eAm));
  perform pg_temp.expect('U2 member set to Female: saved to students.gender',
    (select gender from public.students where id = am), 'Female');
  perform pg_temp.as_val(st, st_email, format($q$select public.challenge_update_entry(%L, 76, null, '')::text$q$, eAm));
  perform pg_temp.expect('U3 member set to not set: students.gender cleared',
    (select coalesce(gender, '-') from public.students where id = am), '-');
  perform pg_temp.expect('U4 anything else is refused',
    pg_temp.as_val(st, st_email, format($q$select public.challenge_update_entry(%L, 76, null, 'Other')::text$q$, eAm)),
    'ERR P0001 Sex must be Male, Female or not set');
  perform pg_temp.as_val(st, st_email, format($q$select public.challenge_update_entry(%L, 80, null, 'male')::text$q$, gN));
  perform pg_temp.expect('U5 guest set to male: guest_gender Male, weight saved',
    (select guest_gender || ',' || weight_kg from public.challenge_entries where id = gN), 'Male,80');
  perform pg_temp.expect('U6 fights that exist are left alone when a sex changes later',
    (select count(*) from public.challenge_fights where event_id = ev and state <> 'cancelled')::text, '7');
end $$;

select line from v204 order by n;

rollback;
