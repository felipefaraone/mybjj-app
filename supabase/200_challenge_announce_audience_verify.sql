-- 200_challenge_announce_audience_verify.sql
--
-- Run AFTER 200 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/200_challenge_announce_audience_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints "PASS ..."
-- (NOTICE, and the rows listed at the end); the first failure stops with "FAIL ...".
-- People are real and picked by SELECT (a staff user, an approved adult member who is
-- nobody's guardian, a parent with no student row of their own and an active kid). The
-- Challenge Day events are made here (one per audience, since announce works once per
-- event) and rolled back.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v200 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v200 (line) values (p_line);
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

-- recipients 197's loop would notify for an event's gyms, filtered like 200
create function pg_temp.expected(p_units uuid[], p_aud text) returns int language sql as $f$
  select count(distinct n.user_id)::int
    from public.students s
    cross join lateral public._competition_notify_recipients(s.id) n
    join public.users u on u.id = n.user_id
   where s.unit_id = any(p_units) and s.active is not false and u.status = 'approved'
     and (p_aud = 'all' or (p_aud = 'adults' and s.prog = 'adult') or (p_aud = 'kids' and s.prog = 'kids'))
$f$;
create function pg_temp.told(p_user uuid, p_ev uuid) returns text language sql as $f$
  select (count(*) > 0)::text from public.notifications
   where user_id = p_user and type = 'challenge_open' and related_entity_type = 'event' and related_entity_id = p_ev
$f$;

do $$
declare
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  stf uuid; stf_email text;
  ad uuid; ad_email text; ad_sid uuid;
  pa uuid; pa_email text; kid uuid;
  v_units uuid[];
  e_all uuid; e_ad uuid; e_kid uuid; e_one uuid; e_named uuid;
  v_got text;
begin
  -- ---------------- people ----------------
  select u.id, u.email into stf, stf_email from public.users u
   where u.status = 'approved' and u.role in ('instructor','admin')
     and exists (select 1 from public.staff s where s.user_id = u.id and s.active is not false)
   order by u.created_at limit 1;
  select u.id, u.email, s.id into ad, ad_email, ad_sid from public.users u
    join public.students s on s.user_id = u.id and s.active is not false and s.prog = 'adult' and s.unit_id is not null
   where u.status = 'approved' and u.role = 'student'
     and not exists (select 1 from public.guardianships g where g.guardian_user_id = u.id and g.status = 'active')
   order by u.created_at limit 1;
  select u.id, u.email, g.student_id into pa, pa_email, kid from public.users u
    join public.guardianships g on g.guardian_user_id = u.id and g.status = 'active' and g.access = 'manage'
    join public.students s on s.id = g.student_id and s.prog = 'kids' and s.active is not false and s.unit_id is not null
   where u.status = 'approved'
     and not exists (select 1 from public.students me where me.user_id = u.id)
     -- a parent of kids only: an active guardianship of an adult row (their own adult
     -- record, say) would rightly get them the 'adults' notification too
     and not exists (select 1 from public.guardianships g2
                       join public.students s2 on s2.id = g2.student_id
                      where g2.guardian_user_id = u.id and g2.status = 'active'
                        and s2.prog is distinct from 'kids')
   order by u.created_at limit 1;
  if stf is null or ad is null or pa is null then
    raise exception 'FAIL setup: need a staff user (%), an approved adult member who is nobody''s guardian (%), a parent who guards active kids only, with no adult row of their own or by guardianship (%)', stf, ad, pa;
  end if;
  select array_agg(distinct unit_id) into v_units from public.students where id in (ad_sid, kid);
  perform pg_temp.ok('INFO staff ' || stf_email || ', adult ' || ad_email || ', parent ' || pa_email
                     || ', gyms ' || array_length(v_units, 1)
                     || ', expected all/adults/kids ' || pg_temp.expected(v_units,'all') || '/'
                     || pg_temp.expected(v_units,'adults') || '/' || pg_temp.expected(v_units,'kids'));

  -- ---------------- one Challenge Day per call ----------------
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz200 all', v_today + 11, 'challenge_day', v_units, v_today + 5, v_today + 8) returning id into e_all;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz200 adults', v_today + 11, 'challenge_day', v_units, v_today + 5, v_today + 8) returning id into e_ad;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz200 kids', v_today + 11, 'challenge_day', v_units, v_today + 5, v_today + 8) returning id into e_kid;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz200 one arg', v_today + 11, 'challenge_day', v_units, v_today + 5, v_today + 8) returning id into e_one;
  insert into public.events (title, "date", type, unit_ids, signups_close_on, pullouts_close_on)
  values ('zz200 named', v_today + 11, 'challenge_day', v_units, v_today + 5, v_today + 8) returning id into e_named;

  -- ---------------- A. shape ----------------
  perform pg_temp.expect('A1 one challenge_announce, (uuid, text)',
    (select string_agg(p.oid::regprocedure::text, ',') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'public' and p.proname = 'challenge_announce'),
    'challenge_announce(uuid,text)');
  perform pg_temp.expect('A2 anon cannot run it',
    left(pg_temp.as_role('anon', format('select public.challenge_announce(%L, %L)::text', e_all, 'all')), 9), 'ERR 42501');
  perform pg_temp.expect_like('A3 a member is refused',
    pg_temp.as_val(ad, ad_email, format('select public.challenge_announce(%L, %L)::text', e_all, 'all')), 'ERR %');
  perform pg_temp.expect('A3b the refused call told nobody', pg_temp.told(ad, e_all), 'false');

  -- ---------------- B. invalid audience ----------------
  perform pg_temp.expect_like('B1 audience ''teens'' raises',
    pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L, %L)::text', e_all, 'teens')), 'ERR P0001 Unknown audience%');
  perform pg_temp.expect_like('B2 audience null raises',
    pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L, null)::text', e_all)), 'ERR P0001 Unknown audience%');
  perform pg_temp.expect('B3 a refused audience does not mark the event told',
    (select (challenge_announced_at is null)::text from public.events where id = e_all), 'true');

  -- ---------------- C. the three audiences ----------------
  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L, %L)::text', e_ad, 'adults'));
  perform pg_temp.expect('C1 adults: count = adult students'' people', v_got, pg_temp.expected(v_units,'adults')::text);
  perform pg_temp.expect('C2 adults: the adult is told', pg_temp.told(ad, e_ad), 'true');
  perform pg_temp.expect('C3 adults: the parent is not', pg_temp.told(pa, e_ad), 'false');

  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L, %L)::text', e_kid, 'kids'));
  perform pg_temp.expect('C4 kids: count = kids'' guardians', v_got, pg_temp.expected(v_units,'kids')::text);
  perform pg_temp.expect('C5 kids: the parent is told', pg_temp.told(pa, e_kid), 'true');
  perform pg_temp.expect('C6 kids: the adult is not', pg_temp.told(ad, e_kid), 'false');
  perform pg_temp.expect('C6b kids: no kid account is told',
    (select count(*)::text from public.notifications n join public.students s on s.user_id = n.user_id and s.prog = 'kids'
      where n.related_entity_id = e_kid and n.type = 'challenge_open'), '0');

  v_got := pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L, %L)::text', e_all, 'all'));
  perform pg_temp.expect('C7 all: count = 197''s recipients', v_got, pg_temp.expected(v_units,'all')::text);
  perform pg_temp.expect('C8 all: the adult is told', pg_temp.told(ad, e_all), 'true');
  perform pg_temp.expect('C9 all: the parent is told', pg_temp.told(pa, e_all), 'true');

  -- ---------------- D. once only ----------------
  perform pg_temp.expect('D1 second call (all) returns 0',
    pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L, %L)::text', e_all, 'all')), '0');
  perform pg_temp.expect('D2 second call with another audience returns 0',
    pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L, %L)::text', e_ad, 'kids')), '0');
  perform pg_temp.expect('D3 the parent still has no adults-event notification', pg_temp.told(pa, e_ad), 'false');

  -- ---------------- E. the old app call ----------------
  perform pg_temp.expect('E1 one-arg call = all',
    pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(%L)::text', e_one)), pg_temp.expected(v_units,'all')::text);
  perform pg_temp.expect('E2 named {p_event} only (as PostgREST sends it) = all',
    pg_temp.as_val(stf, stf_email, format('select public.challenge_announce(p_event => %L)::text', e_named)), pg_temp.expected(v_units,'all')::text);
  perform pg_temp.expect('E3 one-arg call told the adult and the parent',
    pg_temp.told(ad, e_one) || ',' || pg_temp.told(pa, e_one), 'true,true');
end $$;

select line from v200 order by n;

rollback;
