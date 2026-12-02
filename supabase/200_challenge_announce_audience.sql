-- 200_challenge_announce_audience
-- "Tell members" can pick an audience: Everyone, Adults or Kids (their parents).
--   challenge_announce(p_event uuid)  ->  challenge_announce(p_event uuid, p_audience text default 'all')
-- The one-arg function is DROPPED in this migration, so PostgREST sees one function and
-- the old app call {p_event} still works through the default ('all' = 197 exactly).
-- Everything else is 197's body unchanged: staff gate, today or later, once only
-- (challenge_announced_at), title, body, type challenge_open, grants.
--
-- Backward compatible (Phase A): ship this before the app that sends p_audience.
-- One transaction. Re-runnable (the preflight accepts the 197 body or the 200 body).
-- Verify: 200_challenge_announce_audience_verify.sql. Undo: 200_challenge_announce_audience_rollback.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight: 197's body is live (or 200 is already applied).
-- ---------------------------------------------------------------------------
do $$
declare v_old text; v_new text;
begin
  select md5(prosrc) into v_old from pg_proc
   where oid = to_regprocedure('public.challenge_announce(uuid)');
  select md5(prosrc) into v_new from pg_proc
   where oid = to_regprocedure('public.challenge_announce(uuid,text)');
  if v_old is null and v_new is null then
    raise exception '200 preflight: challenge_announce is missing (apply 197 first)';
  end if;
  if v_old is not null and v_old <> '688a95f8cedeb9e170b5535b44c3c574' then
    raise exception '200 preflight: challenge_announce(uuid) is not the 197 body (md5 %)', v_old;
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'students' and column_name = 'prog') <> 1 then
    raise exception '200 preflight: students.prog is missing';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1. Drop the one-arg function, create the two-arg one (197 body + audience).
-- ---------------------------------------------------------------------------
drop function if exists public.challenge_announce(uuid);

create or replace function public.challenge_announce(p_event uuid, p_audience text default 'all')
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_ev    public.events%rowtype;
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  v_units text;
  v_title text := 'Challenge Day: sign ups are open';
  v_body  text;
  v_count integer := 0;
  v_id    uuid;
  r       record;
begin
  perform public._challenge_require_staff();

  -- 200: who is told. 'all' is 197 exactly; 'adults' / 'kids' filter on the student
  -- (students.prog is 'adult' or 'kids'); a kid's recipients are their guardians.
  if coalesce(p_audience, '') not in ('all', 'adults', 'kids') then
    raise exception 'Unknown audience: choose everyone, adults or kids';
  end if;

  select * into v_ev from public.events where id = p_event for update;
  if not found or v_ev.type is distinct from 'challenge_day' then
    raise exception 'This is not a Challenge Day event';
  end if;
  if v_ev."date" < v_today then
    raise exception 'This Challenge Day has already happened';
  end if;
  if v_ev.challenge_announced_at is not null then
    return 0;
  end if;

  select string_agg(btrim(u.name), ', ' order by btrim(u.name)) into v_units
    from public.units u where u.id = any(v_ev.unit_ids);
  v_body := to_char(v_ev."date", 'FMDay FMDD FMMonth')
         || coalesce(' · ' || nullif(v_units, ''), '') || '.'
         || coalesce(' Sign up by ' || to_char(v_ev.signups_close_on, 'Dy FMDD Mon') || '.', '');

  for r in
    select distinct n.user_id
      from public.students s
      cross join lateral public._competition_notify_recipients(s.id) n
      join public.users u on u.id = n.user_id
     where s.unit_id = any(v_ev.unit_ids)
       and s.active is not false
       and u.status = 'approved'
       and (p_audience = 'all'
            or (p_audience = 'adults' and s.prog = 'adult')
            or (p_audience = 'kids'   and s.prog = 'kids'))
  loop
    begin
      v_id := public.create_notification(
        r.user_id, 'challenge_open', v_title, v_body, 'event', v_ev.id,
        jsonb_build_object('event_id', v_ev.id), false);
      if v_id is not null then v_count := v_count + 1; end if;
    exception when others then
      raise warning 'challenge announce notify failed: %', sqlerrm;
    end;
  end loop;

  update public.events set challenge_announced_at = now() where id = v_ev.id;
  return v_count;
end $$;

revoke all on function public.challenge_announce(uuid, text) from public, anon;
grant execute on function public.challenge_announce(uuid, text) to authenticated;

-- ---------------------------------------------------------------------------
-- 2. Postflight: exactly one challenge_announce, SECURITY DEFINER, path pinned,
--    authenticated may run it, anon and public may not.
-- ---------------------------------------------------------------------------
do $$
declare v_n int; v_p pg_proc%rowtype;
begin
  select count(*) into v_n from pg_proc p join pg_namespace s on s.oid = p.pronamespace
   where s.nspname = 'public' and p.proname = 'challenge_announce';
  if v_n <> 1 then raise exception '200 postflight: % challenge_announce functions', v_n; end if;
  select * into v_p from pg_proc where oid = 'public.challenge_announce(uuid,text)'::regprocedure;
  if not v_p.prosecdef then raise exception '200 postflight: not security definer'; end if;
  if not (v_p.proconfig @> array['search_path=public, pg_temp']) then
    raise exception '200 postflight: search_path not pinned';
  end if;
  if not has_function_privilege('authenticated', 'public.challenge_announce(uuid,text)', 'execute')
     or has_function_privilege('anon', 'public.challenge_announce(uuid,text)', 'execute') then
    raise exception '200 postflight: grants';
  end if;
  raise notice '200 applied: challenge_announce(uuid, text) md5 %', md5(v_p.prosrc);
end $$;

commit;
