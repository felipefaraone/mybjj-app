-- 196_students_select_drop_peer_equivalence.sql
--
-- Run BEFORE applying 196, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/196_students_select_drop_peer_equivalence.sql
-- One transaction ending in ROLLBACK: measure OLD (195 state), include the
-- migration, measure NEW, compare. Nothing persists (the migration and the
-- active_unit_id switches included).
--
-- Personas and units: resolved exactly as in 195_peer_scope_helpers_equivalence.sql
-- (anchor users.id 38109e98-…, John, Patricia, Felipe, and when they exist a
-- parent, an active guardianship holder, a pending user; units = Felipe's staff
-- and student units plus the anchor's unit). Every persona in every unit.
--
-- Expected (PASS when met, FAIL otherwise):
--   students   staff/admin (is_staff() or is_admin() for that persona): OLD = NEW.
--              everyone else: NEW = exactly their own rows (user_id or
--              parent_user_id = them, or id in guardian_student_ids()).
--              OLD and NEW counts printed.
--   attendance, promotions, wall_reactions, member_peers: OLD = NEW for every
--              approved persona. A persona that is not approved may lose rows
--              ONLY when they are peer-derived (the row's student is an adult of
--              the current unit and not one of their own rows); each such
--              difference is listed (DIFF). Any added row, or a removed row that
--              is not peer-derived, is FAIL.
--   get_class_history (the same 30 candidates as 195, picked under OLD):
--              OLD = NEW for every approved persona. Not approved: a call may
--              change only from a result to ERR:42501 for a peer-only student
--              (listed as DIFF).
-- PERF = OLD/NEW ms per table (count(*) as the persona), informational.
-- Last line: ALL EQUIVALENT, or an error.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table e196_persona (tag text primary key, uid uuid not null, email text, role text, status text);
create temp table e196_unit (id uuid primary key, name text);
create temp table e196_cand (rn integer primary key, sid uuid not null);
create temp table e196_res (phase text, tag text, unit_id uuid, metric text, val text, ms numeric,
                            primary key (phase, tag, unit_id, metric));
create temp table e196_ids (phase text, tag text, unit_id uuid, tbl text, ids uuid[],
                            primary key (phase, tag, unit_id, tbl));
create temp table e196_out (n serial, line text);
grant all on e196_persona, e196_unit, e196_cand, e196_res, e196_ids, e196_out to authenticated;
grant usage on sequence e196_out_n_seq to authenticated;

create function pg_temp.say(p text) returns void language sql as $f$ insert into e196_out (line) values (p) $f$;

-- personas, units, candidates (as in 195) ---------------------------------------
do $$
declare
  v_anchor_uid constant uuid := '38109e98-dfde-4ac5-960c-b60613735c40';   -- a public.users.id
  v_anchor_sid uuid;                                                         -- their students.id, resolved below
  v_felipe uuid;
begin
  insert into e196_persona
  select 'student', u.id, u.email, u.role, u.status from public.users u where u.id = v_anchor_uid;
  if not found then raise exception 'FAIL setup: anchor user % not found in public.users', v_anchor_uid; end if;
  select s.id into v_anchor_sid from public.students s
   where s.user_id = v_anchor_uid
   order by (s.prog = 'adult' and s.active) desc, s.id
   limit 1;
  if v_anchor_sid is null then
    raise exception 'FAIL setup: anchor user % has no students row', v_anchor_uid;
  end if;

  insert into e196_persona
  select x.tag, u.id, u.email, u.role, u.status
    from (values ('john', 'me@johnluhr.com.au'), ('patricia', 'info@mybjj.com.au'),
                 ('felipe', 'felipe.silvamma@gmail.com')) x(tag, em)
    join public.users u on lower(u.email) = x.em;
  if (select count(*) from e196_persona) <> 4 then
    raise exception 'FAIL setup: John, Patricia or Felipe not found in public.users';
  end if;

  insert into e196_persona
  select 'parent', u.id, u.email, u.role, u.status from public.users u
   where exists (select 1 from public.students k where k.parent_user_id = u.id)
     and u.id not in (select uid from e196_persona)
   order by (u.status = 'approved') desc, u.id limit 1;
  insert into e196_persona
  select 'guardian', u.id, u.email, u.role, u.status
    from public.guardianships g join public.users u on u.id = g.guardian_user_id
   where g.status = 'active' and u.id not in (select uid from e196_persona)
   order by u.id limit 1;
  insert into e196_persona
  select 'pending', u.id, u.email, u.role, u.status from public.users u
   where u.status = 'pending' and u.id not in (select uid from e196_persona)
   order by exists (select 1 from public.students s where s.user_id = u.id and s.prog = 'adult' and s.active) desc, u.id
   limit 1;

  select uid into v_felipe from e196_persona where tag = 'felipe';
  insert into e196_unit
  select x.id, x.name from public.units x
   where x.active and x.id in (select unit_id from public.staff where user_id = v_felipe
                               union select unit_id from public.students where user_id = v_felipe
                               union select unit_id from public.students where id = v_anchor_sid);
  if (select count(*) from e196_unit) < 2 then
    raise exception 'FAIL setup: expected two active units from Felipe''s staff/student rows, got %', (select count(*) from e196_unit);
  end if;

  insert into e196_cand (rn, sid)
  select row_number() over (order by mu desc, hp desc, s.id), s.id
    from public.students s
    cross join lateral (select count(distinct a.unit_id) as mu from public.attendance a
                         where a.student_id = s.id and a.status = 'present') a
    cross join lateral (select count(*) > 0 as hp from public.promotions p
                         where p.student_id = s.id and coalesce(p.source, 'academy') = 'academy') p;
end $$;

-- measure ------------------------------------------------------------------------
create function pg_temp.measure(p_phase text) returns void language plpgsql as $f$
declare
  p record; u record; v_orig uuid; t text; c bigint; h text; t0 timestamptz;
  v_sids uuid[]; v_sid uuid; r jsonb; v text; v_ids uuid[]; v_approved boolean;
begin
  for p in select * from e196_persona order by tag loop
    select active_unit_id into v_orig from public.users where id = p.uid;
    for u in select * from e196_unit order by name loop
      update public.users set active_unit_id = u.id where id = p.uid;       -- as postgres; rolled back
      perform set_config('request.jwt.claims',
        json_build_object('sub', p.uid, 'role', 'authenticated', 'email', p.email)::text, true);

      -- facts as postgres (no RLS), with the persona's claims
      v_approved := coalesce(public.current_status() = 'approved', false);
      insert into e196_res values
        (p_phase, p.tag, u.id, 'current_unit', coalesce(public.current_unit()::text, 'null'), null),
        (p_phase, p.tag, u.id, 'staffish', (coalesce(public.is_admin(), false) or coalesce(public.is_staff(), false))::text, null),
        (p_phase, p.tag, u.id, 'approved', v_approved::text, null);
      select count(*) || ' ' || md5(coalesce(string_agg(s.id::text, ',' order by s.id), ''))
        into v from public.students s
       where s.user_id = p.uid or s.parent_user_id = p.uid
          or s.id = any ((select public.guardian_student_ids())::uuid[]);
      insert into e196_res values (p_phase, p.tag, u.id, 'own', v, null);

      if p_phase = 'NEW' then
        select array_agg(substr(metric, 5)::uuid order by metric) into v_sids
          from e196_res where phase = 'OLD' and tag = p.tag and unit_id = u.id and metric like 'gch:%';
      end if;

      execute 'set local role authenticated';

      foreach t in array array['students', 'attendance', 'promotions', 'wall_reactions'] loop
        t0 := clock_timestamp();
        execute format('select count(*), md5(coalesce(string_agg(id::text, '','' order by id), '''')) from public.%I', t)
          into c, h;
        insert into e196_res values (p_phase, p.tag, u.id, 'tbl:' || t, c || ' ' || h,
                                     round(extract(epoch from clock_timestamp() - t0) * 1000, 1));
        -- not approved: keep the ids so a difference can be classified and listed
        if not v_approved and t <> 'students' then
          execute format('select array_agg(id order by id) from public.%I', t) into v_ids;
          insert into e196_ids values (p_phase, p.tag, u.id, t, coalesce(v_ids, '{}'));
        end if;
      end loop;

      if p_phase = 'OLD' then
        select array_agg(x.sid order by x.rn) into v_sids
          from (select c.sid, c.rn from e196_cand c
                 where exists (select 1 from public.students s where s.id = c.sid)
                 order by c.rn limit 30) x;
      end if;
      foreach v_sid in array coalesce(v_sids, '{}') loop
        begin
          r := public.get_class_history(v_sid);
          v := md5(r::text) || ' classes=' ||
               (select coalesce(sum((e ->> 'classes')::numeric), 0) from jsonb_array_elements(r) e)::text ||
               ' periods=' || jsonb_array_length(r);
        exception when others then
          v := 'ERR:' || sqlstate;
        end;
        insert into e196_res values (p_phase, p.tag, u.id, 'gch:' || v_sid, v, null);
      end loop;

      begin
        select count(*) || ' ' || md5(coalesce(string_agg(id::text, ',' order by id), '')) into v from public.member_peers();
      exception when others then
        v := 'ERR:' || sqlstate;
      end;
      insert into e196_res values (p_phase, p.tag, u.id, 'peers', v, null);

      execute 'reset role';
      perform set_config('request.jwt.claims', '', true);
    end loop;
    update public.users set active_unit_id = v_orig where id = p.uid;
  end loop;
end $f$;

select pg_temp.measure('OLD');

\ir 196_students_select_drop_peer.sql

select pg_temp.measure('NEW');

-- compare ------------------------------------------------------------------------
-- peer-derived: the student is an adult of the persona's current unit and is not
-- one of the persona's own rows (user_id / parent_user_id / guardianship).
create function pg_temp.peer_only(p_uid uuid, p_cu uuid, p_sid uuid) returns boolean language plpgsql as $f$
declare v boolean;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  select coalesce(s.prog = 'adult' and s.unit_id = p_cu
                  and s.user_id is distinct from p_uid and s.parent_user_id is distinct from p_uid
                  and not (s.id = any ((select public.guardian_student_ids())::uuid[])), false)
    into v from public.students s where s.id = p_sid;
  perform set_config('request.jwt.claims', '', true);
  return coalesce(v, false);
end $f$;

do $$
declare
  p record; u record; r record; x record;
  v_cu uuid; v_staff boolean; v_appr boolean; v_own text; v_old text; v_new text;
  v_line text; v_perf text; v_removed uuid[]; v_added uuid[]; v_sid uuid; v_bad integer; n_list integer;
  n_gch integer := 0; n_gdiff integer := 0;
begin
  perform pg_temp.say('== personas');
  for p in select * from e196_persona order by tag loop
    perform pg_temp.say(format('INFO %-8s %s role=%s status=%s', p.tag, p.uid, p.role, p.status));
  end loop;
  for u in select * from e196_unit order by name loop
    perform pg_temp.say(format('INFO unit %s %s', u.name, u.id));
  end loop;

  for p in select * from e196_persona order by tag loop
    for u in select * from e196_unit order by name loop
      select val::uuid into v_cu from e196_res where phase = 'OLD' and tag = p.tag and unit_id = u.id and metric = 'current_unit' and val <> 'null';
      select val::boolean into v_staff from e196_res where phase = 'OLD' and tag = p.tag and unit_id = u.id and metric = 'staffish';
      select val::boolean into v_appr  from e196_res where phase = 'OLD' and tag = p.tag and unit_id = u.id and metric = 'approved';
      select val into v_own from e196_res where phase = 'OLD' and tag = p.tag and unit_id = u.id and metric = 'own';

      -- students
      select o.val, n.val into v_old, v_new from e196_res o join e196_res n using (tag, unit_id, metric)
       where o.phase = 'OLD' and n.phase = 'NEW' and o.tag = p.tag and o.unit_id = u.id and o.metric = 'tbl:students';
      if v_staff then
        if v_old is distinct from v_new then
          perform pg_temp.say(format('FAIL %s @%s students (staff/admin) OLD=%s NEW=%s', p.tag, u.name, v_old, v_new));
        else
          perform pg_temp.say(format('PASS %s @%s students staff/admin identical: OLD=%s NEW=%s', p.tag, u.name,
            split_part(v_old, ' ', 1), split_part(v_new, ' ', 1)));
        end if;
      else
        if v_new is distinct from v_own then
          perform pg_temp.say(format('FAIL %s @%s students NEW=%s is not exactly the own rows %s (OLD=%s)', p.tag, u.name, v_new, v_own, v_old));
        else
          perform pg_temp.say(format('PASS %s @%s students non-staff: OLD=%s NEW=%s = own rows (user_id / parent_user_id / guardianship)',
            p.tag, u.name, split_part(v_old, ' ', 1), split_part(v_new, ' ', 1)));
        end if;
      end if;

      -- attendance, promotions, wall_reactions
      v_line := ''; v_perf := '';
      for r in select substr(o.metric, 5) as t, o.val as ov, n.val as nv, o.ms as oms, n.ms as nms
                 from e196_res o join e196_res n using (tag, unit_id, metric)
                where o.phase = 'OLD' and n.phase = 'NEW' and o.tag = p.tag and o.unit_id = u.id
                  and o.metric like 'tbl:%' order by o.metric loop
        v_perf := v_perf || format(' %s %s/%s', r.t, r.oms, r.nms);
        continue when r.t = 'students';
        if r.ov is not distinct from r.nv then
          v_line := v_line || format(' %s=%s', r.t, split_part(r.ov, ' ', 1));
          continue;
        end if;
        if v_appr then
          perform pg_temp.say(format('FAIL %s @%s %s (approved) OLD=%s NEW=%s', p.tag, u.name, r.t, r.ov, r.nv));
          continue;
        end if;
        -- not approved: classify
        select array(select unnest(o.ids) except select unnest(n.ids)),
               array(select unnest(n.ids) except select unnest(o.ids))
          into v_removed, v_added
          from e196_ids o join e196_ids n using (tag, unit_id, tbl)
         where o.phase = 'OLD' and n.phase = 'NEW' and o.tag = p.tag and o.unit_id = u.id and o.tbl = r.t;
        if cardinality(v_added) > 0 then
          perform pg_temp.say(format('FAIL %s @%s %s: %s row(s) ADDED (%s)', p.tag, u.name, r.t, cardinality(v_added), v_added));
        end if;
        v_bad := 0; n_list := 0;
        for x in
          select rid,
                 case r.t
                   when 'attendance' then (select a.student_id from public.attendance a where a.id = rid)
                   when 'promotions' then (select pr.student_id from public.promotions pr where pr.id = rid)
                   else (select case w.target_type
                                  when 'promotion' then (select pr.student_id from public.promotions pr where pr.id = w.target_id)
                                  when 'member'    then w.target_id
                                end
                           from public.wall_reactions w where w.id = rid)
                 end as sid,
                 case when r.t = 'attendance' then (select a.status from public.attendance a where a.id = rid) end as st
            from unnest(v_removed) rid order by rid loop
          if x.sid is null or v_cu is null or not pg_temp.peer_only(p.uid, v_cu, x.sid)
             or (r.t = 'attendance' and x.st not in ('going', 'present')) then
            v_bad := v_bad + 1;
            perform pg_temp.say(format('FAIL %s @%s %s row %s removed but NOT peer-derived (student %s, status %s)',
              p.tag, u.name, r.t, x.rid, x.sid, x.st));
          else
            n_list := n_list + 1;
            if n_list <= 25 then
              perform pg_temp.say(format('DIFF %s @%s %s row %s removed: peer-derived (student %s%s)',
                p.tag, u.name, r.t, x.rid, x.sid, coalesce(', status ' || x.st, '')));
            end if;
          end if;
        end loop;
        if n_list > 25 then
          perform pg_temp.say(format('DIFF %s @%s %s ... %s more peer-derived row(s) not listed', p.tag, u.name, r.t, n_list - 25));
        end if;
        v_line := v_line || format(' %s=%s->%s', r.t, split_part(r.ov, ' ', 1), split_part(r.nv, ' ', 1));
        if v_bad = 0 and cardinality(v_added) = 0 then
          perform pg_temp.say(format('PASS %s @%s %s not approved: %s row(s) removed, all peer-derived (listed above)',
            p.tag, u.name, r.t, cardinality(v_removed)));
        end if;
      end loop;

      -- member_peers
      select o.val, n.val into v_old, v_new from e196_res o join e196_res n using (tag, unit_id, metric)
       where o.phase = 'OLD' and n.phase = 'NEW' and o.tag = p.tag and o.unit_id = u.id and o.metric = 'peers';
      if v_old is distinct from v_new then
        perform pg_temp.say(format('FAIL %s @%s member_peers OLD=%s NEW=%s', p.tag, u.name, v_old, v_new));
      else
        v_line := v_line || format(' member_peers=%s', split_part(v_old, ' ', 1));
      end if;

      perform pg_temp.say(format('PASS %s @%s %s current_unit=%s:%s', p.tag, u.name,
        case when v_appr then 'approved' else 'NOT approved' end, coalesce(v_cu::text, 'null'), v_line));
      perform pg_temp.say(format('PERF %s @%s OLD/NEW ms:%s', p.tag, u.name, v_perf));
    end loop;
  end loop;

  perform pg_temp.say('== get_class_history, OLD vs NEW (same 30 candidates per persona and unit)');
  for r in select o.tag, o.unit_id, substr(o.metric, 5)::uuid as sid, o.val as ov, n.val as nv
             from e196_res o join e196_res n using (tag, unit_id, metric)
            where o.phase = 'OLD' and n.phase = 'NEW' and o.metric like 'gch:%'
            order by o.tag, o.unit_id, o.metric loop
    n_gch := n_gch + 1;
    continue when r.ov is not distinct from r.nv;
    select val::boolean into v_appr from e196_res where phase = 'OLD' and tag = r.tag and unit_id = r.unit_id and metric = 'approved';
    select val::uuid into v_cu from e196_res where phase = 'OLD' and tag = r.tag and unit_id = r.unit_id and metric = 'current_unit' and val <> 'null';
    if not v_appr and r.ov not like 'ERR:%' and r.nv = 'ERR:42501' and v_cu is not null
       and pg_temp.peer_only((select uid from e196_persona where tag = r.tag), v_cu, r.sid) then
      n_gdiff := n_gdiff + 1;
      perform pg_temp.say(format('DIFF %s @%s get_class_history(%s): %s -> ERR:42501 (peer-only student, caller not approved)',
        r.tag, (select name from e196_unit where id = r.unit_id), r.sid, substring(r.ov from 'classes=\S+ periods=\S+')));
    else
      perform pg_temp.say(format('FAIL %s @%s get_class_history(%s) OLD=%s NEW=%s',
        r.tag, (select name from e196_unit where id = r.unit_id), r.sid, r.ov, r.nv));
    end if;
  end loop;
  perform pg_temp.say(format('PASS get_class_history: %s calls compared, %s identical, %s DIFF (not approved, peer-only)',
    n_gch, n_gch - n_gdiff - (select count(*) from e196_out where line like 'FAIL%get_class_history%'), n_gdiff));
end $$;

select line from e196_out order by n;

do $$
declare n integer := (select count(*) from e196_out where line like 'FAIL%');
begin
  if n > 0 then
    raise exception '196 equivalence: % FAIL line(s) above', n;
  end if;
  raise notice '196 equivalence: ALL EQUIVALENT';
end $$;

select 'ALL EQUIVALENT' as result;

rollback;
