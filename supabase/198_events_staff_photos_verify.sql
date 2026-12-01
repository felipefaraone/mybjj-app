-- 198_events_staff_photos_verify.sql
--
-- Run AFTER 198 is applied, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/198_events_staff_photos_verify.sql
-- One transaction ending in ROLLBACK: nothing persists. Every check prints "PASS ..."
-- (NOTICE, and the rows listed at the end); the first failure stops with "FAIL ...".
-- People are real and picked by SELECT: an approved instructor who owns no unit, an
-- approved student, a pending user. Events and photo rows are made here.
-- Storage: the policies are checked by definition and role (S1-S4). Storage itself is
-- exercised by the app test, not here (a local storage.objects may be a stub).

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table v198 (n serial, line text);
create function pg_temp.ok(p_line text) returns void language plpgsql as $f$
begin
  insert into v198 (line) values (p_line);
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
-- a statement as a user: its single text result (or the row count for DML without
-- RETURNING, as 'rows=N'), or "ERR <sqlstate> <message>"
create function pg_temp.as_val(u uuid, e text, q text) returns text language plpgsql as $f$
declare v text; n bigint;
begin
  begin
    perform pg_temp.v_as(u, e);
    if q ~* '^\s*(update|delete)' and q !~* 'returning' then
      execute q; get diagnostics n = row_count; v := 'rows=' || n;
    else
      execute q into v;
    end if;
    perform pg_temp.v_reset();
    return v;
  exception when others then
    perform pg_temp.v_reset();
    return 'ERR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
create function pg_temp.as_anon(q text) returns text language plpgsql as $f$
declare v text;
begin
  begin
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    execute 'set local role anon';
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
  ins uuid; ins_email text; ins_unit uuid;     -- instructor, owns no unit
  stu uuid; stu_email text;                   -- approved student
  pen uuid; pen_email text;                   -- pending user
  v_got text; ev uuid; ev2 uuid; i int;
begin
  select u.id, u.email into ins, ins_email from public.users u
   where u.role = 'instructor' and u.status = 'approved'
     and not exists (select 1 from public.unit_owners o where o.user_id = u.id)
   order by u.created_at limit 1;
  select u.id, u.email into stu, stu_email from public.users u
   where u.role = 'student' and u.status = 'approved' order by u.created_at limit 1;
  select u.id, u.email into pen, pen_email from public.users u
   where u.status is distinct from 'approved' order by u.created_at limit 1;
  if ins is null or stu is null then
    raise exception 'FAIL setup: need an approved non-owner instructor (%) and an approved student (%)', ins, stu;
  end if;
  perform pg_temp.v_as(ins, ins_email);
  ins_unit := public.current_unit();
  perform pg_temp.v_reset();
  perform pg_temp.ok('INFO instructor ' || ins_email || ' (unit ' || coalesce(ins_unit::text, 'none') || '), student '
                     || stu_email || ', pending ' || coalesce(pen_email, 'none'));
  if ins_unit is null then raise exception 'FAIL setup: the instructor has no current unit'; end if;

  -- ---------------- A. events writes ----------------
  v_got := pg_temp.as_val(ins, ins_email, format(
    'insert into public.events (title, "date", type, unit_ids) values (%L, current_date + 7, %L, array[%L]::uuid[]) returning id::text',
    '198 staff event', 'social', ins_unit));
  if v_got like 'ERR%' then raise exception 'FAIL A1 instructor insert: %', v_got; end if;
  ev := v_got::uuid;
  perform pg_temp.ok('PASS A1 an instructor who owns no unit inserts an event');
  perform pg_temp.expect('A2 and updates it',
    pg_temp.as_val(ins, ins_email, format('update public.events set title = %L where id = %L', '198 renamed', ev)), 'rows=1');
  perform pg_temp.expect('A3 and sets its cover_path',
    pg_temp.as_val(ins, ins_email, format('update public.events set cover_path = %L where id = %L', ev || '/cover/x.webp', ev)), 'rows=1');

  perform pg_temp.expect_like('A4 a student cannot insert an event',
    pg_temp.as_val(stu, stu_email, format(
      'insert into public.events (title, "date", type, unit_ids) values (%L, current_date, %L, array[%L]::uuid[]) returning id::text',
      'x', 'social', ins_unit)), 'ERR 42501%');
  perform pg_temp.expect('A5 a student cannot update an event',
    pg_temp.as_val(stu, stu_email, format('update public.events set title = %L where id = %L', 'hack', ev)), 'rows=0');
  perform pg_temp.expect('A6 a student cannot delete an event',
    pg_temp.as_val(stu, stu_email, format('delete from public.events where id = %L', ev)), 'rows=0');
  perform pg_temp.expect('A7 the event is untouched by the student',
    (select title from public.events where id = ev), '198 renamed');

  -- Challenge Day guards still hold for staff
  perform pg_temp.expect_like('A8 the Challenge Day deadlines check still refuses',
    pg_temp.as_val(ins, ins_email, format(
      'insert into public.events (title, "date", type, unit_ids) values (%L, current_date + 7, %L, array[%L]::uuid[]) returning id::text',
      'cd', 'challenge_day', ins_unit)), 'ERR 23514%');

  -- ---------------- B. event_photos ----------------
  perform pg_temp.expect('B1 an instructor adds a photo row',
    pg_temp.as_val(ins, ins_email, format(
      'insert into public.event_photos (event_id, path, thumb_path, width, height) values (%L, %L, %L, 1600, 1200) returning (created_by = auth.uid())::text',
      ev, ev || '/a.webp', ev || '/thumb/a.webp')), 'true');
  perform pg_temp.expect('B2 a student reads event_photos',
    pg_temp.as_val(stu, stu_email, format('select count(*)::text from public.event_photos where event_id = %L', ev)), '1');
  perform pg_temp.expect_like('B3 a student cannot add a photo row',
    pg_temp.as_val(stu, stu_email, format(
      'insert into public.event_photos (event_id, path, thumb_path) values (%L, %L, %L) returning id::text',
      ev, ev || '/b.webp', ev || '/thumb/b.webp')), 'ERR 42501%');
  perform pg_temp.expect('B4 a student cannot delete a photo row',
    pg_temp.as_val(stu, stu_email, format('delete from public.event_photos where event_id = %L', ev)), 'rows=0');
  perform pg_temp.expect_like('B5 nobody updates a photo row (no UPDATE grant)',
    pg_temp.as_val(ins, ins_email, format('update public.event_photos set width = 1 where event_id = %L', ev)), 'ERR 42501%');
  if pen is not null then
    perform pg_temp.expect('B6 a pending user reads no photo rows',
      pg_temp.as_val(pen, pen_email, format('select count(*)::text from public.event_photos where event_id = %L', ev)), '0');
  end if;
  perform pg_temp.expect_like('B7 a path outside the event folder is refused',
    pg_temp.as_val(ins, ins_email, format(
      'insert into public.event_photos (event_id, path, thumb_path) values (%L, %L, %L) returning id::text',
      ev, 'other/a.webp', ev || '/thumb/a.webp')), 'ERR 23514%');

  -- fill to 60, then the 61st
  for i in 2..60 loop
    insert into public.event_photos (event_id, path, thumb_path) values (ev, ev || '/' || i || '.webp', ev || '/thumb/' || i || '.webp');
  end loop;
  perform pg_temp.expect('B8 60 photos', (select count(*)::text from public.event_photos where event_id = ev), '60');
  perform pg_temp.expect_like('B9 the 61st photo is refused',
    pg_temp.as_val(ins, ins_email, format(
      'insert into public.event_photos (event_id, path, thumb_path) values (%L, %L, %L) returning id::text',
      ev, ev || '/61.webp', ev || '/thumb/61.webp')), 'ERR 23514%up to 60 photos%');
  perform pg_temp.expect('B10 an instructor deletes a photo row',
    pg_temp.as_val(ins, ins_email, format('delete from public.event_photos where path = %L', ev || '/60.webp')), 'rows=1');
  perform pg_temp.expect_like('B11 and then one more fits',
    pg_temp.as_val(ins, ins_email, format(
      'insert into public.event_photos (event_id, path, thumb_path) values (%L, %L, %L) returning id::text',
      ev, ev || '/61.webp', ev || '/thumb/61.webp')), '________-%');

  -- ---------------- C. anon ----------------
  perform pg_temp.expect_like('C1 anon cannot read event_photos',
    pg_temp.as_anon('select count(*)::text from public.event_photos'), 'ERR 42501%');
  perform pg_temp.expect('C2 anon reads no events',
    pg_temp.as_anon('select count(*)::text from public.events'), '0');
  perform pg_temp.expect_like('C3 anon cannot write events',
    pg_temp.as_anon(format('insert into public.events (title, "date", type) values (%L, current_date, %L) returning id::text', 'x', 'social')),
    'ERR 42501%');

  -- the instructor deletes the event (photos cascade)
  perform pg_temp.expect('A9 the instructor deletes the event',
    pg_temp.as_val(ins, ins_email, format('delete from public.events where id = %L', ev)), 'rows=1');
  perform pg_temp.expect('A10 its photo rows went with it',
    (select count(*)::text from public.event_photos where event_id = ev), '0');

  -- ---------------- S. storage ----------------
  perform pg_temp.expect('S1 bucket event-photos: private, 1 MB, JPEG / WebP',
    (select public::text || ' ' || file_size_limit || ' ' || array_to_string(allowed_mime_types, ',')
       from storage.buckets where id = 'event-photos'), 'false 1048576 image/jpeg,image/webp');
  perform pg_temp.expect('S2 read policy: SELECT, authenticated, approved only',
    (select polcmd::text || ' ' || array_to_string(array(select rolname from pg_roles where oid = any(polroles)), ',') || ' ' || pg_get_expr(polqual, polrelid)
       from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'event_photos_read'),
    'r authenticated ((bucket_id = ''event-photos''::text) AND (( SELECT current_status() AS current_status) = ''approved''::text))');
  perform pg_temp.expect('S3 insert policy: INSERT, authenticated, staff',
    (select polcmd::text || ' ' || array_to_string(array(select rolname from pg_roles where oid = any(polroles)), ',') || ' ' || pg_get_expr(polwithcheck, polrelid)
       from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'event_photos_insert'),
    'a authenticated ((bucket_id = ''event-photos''::text) AND (is_staff() OR is_admin()))');
  perform pg_temp.expect('S4 delete policy: DELETE, authenticated, staff',
    (select polcmd::text || ' ' || array_to_string(array(select rolname from pg_roles where oid = any(polroles)), ',') || ' ' || pg_get_expr(polqual, polrelid)
       from pg_policy where polrelid = 'storage.objects'::regclass and polname = 'event_photos_delete'),
    'd authenticated ((bucket_id = ''event-photos''::text) AND (is_staff() OR is_admin()))');
  perform pg_temp.expect('S5 no UPDATE and no anon policy for the bucket',
    (select count(*)::text from pg_policy where polrelid = 'storage.objects'::regclass
       and (coalesce(pg_get_expr(polqual, polrelid), '') || coalesce(pg_get_expr(polwithcheck, polrelid), '')) like '%event-photos%'
       and (polcmd = 'w' or not (polroles = array[(select oid from pg_roles where rolname = 'authenticated')]))), '0');
end $$;

select line as "198 verify" from v198 order by n;

rollback;
