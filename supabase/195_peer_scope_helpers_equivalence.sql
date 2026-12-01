-- 195_peer_scope_helpers_equivalence.sql
--
-- Run BEFORE applying 195, from the repo root:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/195_peer_scope_helpers_equivalence.sql
-- One transaction ending in ROLLBACK: measure OLD, include the migration, measure
-- NEW, compare. Nothing persists (the migration and the active_unit_id switches
-- included).
--
-- Personas (resolved here): the anchor user 38109e98-… (users.id; their students row,
-- adult and active first), John (instructor),
-- Patricia (admin), Felipe Silva (staff in one unit, student in the other), and
-- when they exist: a parent, an active guardianship holder, a pending user.
-- Units: Felipe's staff unit(s), Felipe's student unit(s), the anchor's unit.
-- Every persona is measured in every unit (users.active_unit_id set as postgres).
--
-- Per persona and unit, OLD vs NEW:
--   students, attendance, promotions, wall_reactions: count + md5 of ordered ids
--   get_class_history for up to 30 students visible to the persona (md5; ERR:<sqlstate>)
--   member_peers() (NEW only) vs the adult-peer rows the peer branch shows today
-- Output: one line per check. PERF = OLD/NEW ms per table (count(*) as the
-- persona). WARN = attendance or promotions NEW > OLD x1.10 (and > 5 ms more);
-- WARN is not FAIL. FAIL = not equivalent. DIFF = get_class_history
-- changed ONLY because OLD hid rows from the caller through RLS (finding D):
-- attendance in another unit for staff, or promotions a non-'student' role could
-- not read. Those are listed, not failed. Last line: ALL EQUIVALENT, or an error.

\pset pager off
\set ON_ERROR_STOP 1

begin;
set local statement_timeout = 0;

create temp table e195_persona (tag text primary key, uid uuid not null, email text, role text, status text);
create temp table e195_unit (id uuid primary key, name text);
create temp table e195_cand (rn integer primary key, sid uuid not null);
create temp table e195_res (phase text, tag text, unit_id uuid, metric text, val text, ms numeric,
                            primary key (phase, tag, unit_id, metric));
create temp table e195_out (n serial, line text);
grant all on e195_persona, e195_unit, e195_cand, e195_res, e195_out to authenticated;
grant usage on sequence e195_out_n_seq to authenticated;

create function pg_temp.say(p text) returns void language sql as $f$ insert into e195_out (line) values (p) $f$;

-- personas, units, candidates ----------------------------------------------------
do $$
declare
  v_anchor_uid constant uuid := '38109e98-dfde-4ac5-960c-b60613735c40';   -- a public.users.id
  v_anchor_sid uuid;                                                         -- their students.id, resolved below
  v_felipe uuid;
begin
  insert into e195_persona
  select 'student', u.id, u.email, u.role, u.status from public.users u where u.id = v_anchor_uid;
  if not found then raise exception 'FAIL setup: anchor user % not found in public.users', v_anchor_uid; end if;
  select s.id into v_anchor_sid from public.students s
   where s.user_id = v_anchor_uid
   order by (s.prog = 'adult' and s.active) desc, s.id
   limit 1;
  if v_anchor_sid is null then
    raise exception 'FAIL setup: anchor user % has no students row', v_anchor_uid;
  end if;

  insert into e195_persona
  select x.tag, u.id, u.email, u.role, u.status
    from (values ('john', 'me@johnluhr.com.au'), ('patricia', 'info@mybjj.com.au'),
                 ('felipe', 'felipe.silvamma@gmail.com')) x(tag, em)
    join public.users u on lower(u.email) = x.em;
  if (select count(*) from e195_persona) <> 4 then
    raise exception 'FAIL setup: John, Patricia or Felipe not found in public.users';
  end if;

  insert into e195_persona
  select 'parent', u.id, u.email, u.role, u.status from public.users u
   where exists (select 1 from public.students k where k.parent_user_id = u.id)
     and u.id not in (select uid from e195_persona)
   order by (u.status = 'approved') desc, u.id limit 1;
  insert into e195_persona
  select 'guardian', u.id, u.email, u.role, u.status
    from public.guardianships g join public.users u on u.id = g.guardian_user_id
   where g.status = 'active' and u.id not in (select uid from e195_persona)
   order by u.id limit 1;
  insert into e195_persona
  select 'pending', u.id, u.email, u.role, u.status from public.users u
   where u.status = 'pending' and u.id not in (select uid from e195_persona)
   order by exists (select 1 from public.students s where s.user_id = u.id and s.prog = 'adult' and s.active) desc, u.id
   limit 1;

  select uid into v_felipe from e195_persona where tag = 'felipe';
  insert into e195_unit
  select x.id, x.name from public.units x
   where x.active and x.id in (select unit_id from public.staff where user_id = v_felipe
                               union select unit_id from public.students where user_id = v_felipe
                               union select unit_id from public.students where id = v_anchor_sid);
  if (select count(*) from e195_unit) < 2 then
    raise exception 'FAIL setup: expected two active units from Felipe''s staff/student rows, got %', (select count(*) from e195_unit);
  end if;

  -- get_class_history candidates: students with present attendance in more than
  -- one unit first (finding D), then with academy promotions, then the rest.
  insert into e195_cand (rn, sid)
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
  v_sids uuid[]; v_sid uuid; r jsonb; v text; v_branch bigint; v_exp bigint; v_cu uuid;
begin
  for p in select * from e195_persona order by tag loop
    select active_unit_id into v_orig from public.users where id = p.uid;
    for u in select * from e195_unit order by name loop
      update public.users set active_unit_id = u.id where id = p.uid;       -- as postgres; rolled back
      perform set_config('request.jwt.claims',
        json_build_object('sub', p.uid, 'role', 'authenticated', 'email', p.email)::text, true);

      -- facts as postgres (no RLS), with the persona's claims
      v_cu := public.current_unit();
      select count(*) into v_branch from public.students s
       where s.unit_id = public.current_unit() and s.prog = 'adult' and public.is_adult_peer_here();
      v_exp := case when public.current_status() = 'approved' then v_branch else 0 end;
      if p_phase = 'OLD' then
        insert into e195_res values ('OLD', p.tag, u.id, 'current_unit', coalesce(v_cu::text, 'null'), null),
                                    ('OLD', p.tag, u.id, 'peer_branch', v_branch::text, null),
                                    ('OLD', p.tag, u.id, 'peers_expected', v_exp::text, null);
      else
        select array_agg(substr(metric, 5)::uuid order by metric) into v_sids
          from e195_res where phase = 'OLD' and tag = p.tag and unit_id = u.id and metric like 'gch:%';
      end if;

      execute 'set local role authenticated';

      foreach t in array array['students', 'attendance', 'promotions', 'wall_reactions'] loop
        t0 := clock_timestamp();
        execute format('select count(*), md5(coalesce(string_agg(id::text, '','' order by id), '''')) from public.%I', t)
          into c, h;
        insert into e195_res values (p_phase, p.tag, u.id, 'tbl:' || t, c || ' ' || h,
                                     round(extract(epoch from clock_timestamp() - t0) * 1000, 1));
      end loop;

      if p_phase = 'OLD' then
        select array_agg(x.sid order by x.rn) into v_sids
          from (select c.sid, c.rn from e195_cand c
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
        insert into e195_res values (p_phase, p.tag, u.id, 'gch:' || v_sid, v, null);
        if p_phase = 'OLD' then        -- what RLS let this caller see, for the DIFF explanation
          insert into e195_res values ('OLD', p.tag, u.id, 'gvis:' || v_sid,
            (select count(*) from public.attendance a where a.student_id = v_sid and a.status = 'present')::text || ' ' ||
            (select count(*) from public.promotions x where x.student_id = v_sid and coalesce(x.source, 'academy') = 'academy')::text,
            null);
        end if;
      end loop;

      if p_phase = 'NEW' then
        begin
          select count(*) into c from public.member_peers();
          v := c::text;
        exception when others then
          v := 'ERR:' || sqlstate;
        end;
        insert into e195_res values ('NEW', p.tag, u.id, 'peers', v, null);
      end if;

      execute 'reset role';
      perform set_config('request.jwt.claims', '', true);
    end loop;
    update public.users set active_unit_id = v_orig where id = p.uid;
  end loop;
end $f$;

select pg_temp.measure('OLD');

\ir 195_peer_scope_helpers.sql

select pg_temp.measure('NEW');

-- compare ------------------------------------------------------------------------
do $$
declare
  p record; u record; r record; v_line text; v_perf text; v_warn text; v_att_all bigint; v_pro_all bigint;
  v_att_vis bigint; v_pro_vis bigint; n_gch integer := 0; n_diff integer := 0; v_why text;
begin
  perform pg_temp.say('== personas');
  for p in select * from e195_persona order by tag loop
    perform pg_temp.say(format('INFO %-8s %s role=%s status=%s', p.tag, p.uid, p.role, p.status));
  end loop;
  for u in select * from e195_unit order by name loop
    perform pg_temp.say(format('INFO unit %s %s', u.name, u.id));
  end loop;

  perform pg_temp.say('== tables (count, md5 of ordered ids), OLD vs NEW');
  for p in select * from e195_persona order by tag loop
    for u in select * from e195_unit order by name loop
      v_line := ''; v_perf := ''; v_warn := '';
      for r in select o.metric, o.val as ov, n.val as nv, o.ms as oms, n.ms as nms
                 from e195_res o join e195_res n using (tag, unit_id, metric)
                where o.phase = 'OLD' and n.phase = 'NEW' and o.tag = p.tag and o.unit_id = u.id
                  and o.metric like 'tbl:%' order by o.metric loop
        if r.ov is distinct from r.nv then
          perform pg_temp.say(format('FAIL %s @%s %s OLD=%s NEW=%s', p.tag, u.name, r.metric, r.ov, r.nv));
        end if;
        v_line := v_line || format(' %s=%s', substr(r.metric, 5), split_part(r.ov, ' ', 1));
        v_perf := v_perf || format(' %s %s/%s', substr(r.metric, 5), r.oms, r.nms);
        if substr(r.metric, 5) in ('attendance', 'promotions') and r.nms > r.oms * 1.10 and r.nms - r.oms > 5 then
          v_warn := v_warn || format(' %s %s -> %s ms', substr(r.metric, 5), r.oms, r.nms);
        end if;
      end loop;
      perform pg_temp.say(format('PASS %s @%s current_unit=%s:%s', p.tag, u.name,
        (select val from e195_res where phase = 'OLD' and tag = p.tag and unit_id = u.id and metric = 'current_unit'), v_line));
      perform pg_temp.say(format('PERF %s @%s OLD/NEW ms:%s', p.tag, u.name, v_perf));
      if v_warn <> '' then
        perform pg_temp.say(format('WARN %s @%s NEW slower than OLD x1.10:%s', p.tag, u.name, v_warn));
      end if;
    end loop;
  end loop;

  perform pg_temp.say('== get_class_history, OLD vs NEW');
  for r in select o.tag, o.unit_id, substr(o.metric, 5)::uuid as sid, o.val as ov, n.val as nv
             from e195_res o join e195_res n using (tag, unit_id, metric)
            where o.phase = 'OLD' and n.phase = 'NEW' and o.metric like 'gch:%'
            order by o.tag, o.unit_id, o.metric loop
    n_gch := n_gch + 1;
    continue when r.ov is not distinct from r.nv;
    select count(*) into v_att_all from public.attendance a where a.student_id = r.sid and a.status = 'present';
    select count(*) into v_pro_all from public.promotions x where x.student_id = r.sid and coalesce(x.source, 'academy') = 'academy';
    select split_part(val, ' ', 1)::bigint, split_part(val, ' ', 2)::bigint into v_att_vis, v_pro_vis
      from e195_res where phase = 'OLD' and tag = r.tag and unit_id = r.unit_id and metric = 'gvis:' || r.sid;
    v_why := concat_ws(', ',
      case when v_att_vis < v_att_all then format('attendance visible %s of %s', v_att_vis, v_att_all) end,
      case when v_pro_vis < v_pro_all then format('academy promotions visible %s of %s', v_pro_vis, v_pro_all) end);
    if r.ov not like 'ERR:%' and r.nv not like 'ERR:%' and v_why <> '' then
      n_diff := n_diff + 1;
      perform pg_temp.say(format('DIFF %s @%s student %s | OLD %s | NEW %s | %s',
        r.tag, (select name from e195_unit where id = r.unit_id), r.sid,
        substring(r.ov from 'classes=\S+ periods=\S+'), substring(r.nv from 'classes=\S+ periods=\S+'), v_why));
    else
      perform pg_temp.say(format('FAIL %s @%s get_class_history(%s) OLD=%s NEW=%s (no RLS explanation: %s)',
        r.tag, (select name from e195_unit where id = r.unit_id), r.sid, r.ov, r.nv, coalesce(nullif(v_why, ''), 'none')));
    end if;
  end loop;
  perform pg_temp.say(format('PASS get_class_history: %s calls compared, %s identical, %s DIFF (finding D, explained above)',
    n_gch, n_gch - n_diff - (select count(*) from e195_out where line like 'FAIL%get_class_history%'), n_diff));

  perform pg_temp.say('== member_peers() vs the peer branch today');
  for p in select * from e195_persona order by tag loop
    for u in select * from e195_unit order by name loop
      select n.val as got, e.val as exp, b.val as branch into r
        from e195_res n
        join e195_res e on e.phase = 'OLD' and e.tag = n.tag and e.unit_id = n.unit_id and e.metric = 'peers_expected'
        join e195_res b on b.phase = 'OLD' and b.tag = n.tag and b.unit_id = n.unit_id and b.metric = 'peer_branch'
       where n.phase = 'NEW' and n.tag = p.tag and n.unit_id = u.id and n.metric = 'peers';
      if r.got is distinct from r.exp then
        perform pg_temp.say(format('FAIL %s @%s member_peers=%s expected=%s (peer branch rows %s)', p.tag, u.name, r.got, r.exp, r.branch));
      else
        perform pg_temp.say(format('PASS %s @%s member_peers=%s (peer branch rows today %s%s)', p.tag, u.name, r.got, r.branch,
          case when r.branch <> r.exp then '; gate excludes: caller not approved' else '' end));
      end if;
    end loop;
  end loop;
end $$;

select line from e195_out order by n;

do $$
declare n integer := (select count(*) from e195_out where line like 'FAIL%');
begin
  if n > 0 then
    raise exception '195 equivalence: % FAIL line(s) above', n;
  end if;
  raise notice '195 equivalence: ALL EQUIVALENT';
end $$;

select 'ALL EQUIVALENT' as result;

rollback;
