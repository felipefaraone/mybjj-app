-- 200_challenge_announce_audience_rollback.sql
-- Undo 200: back to 197's challenge_announce(p_event uuid), exact body and grants.
-- ORDER: first ship an app build that calls challenge_announce with {p_event} only
-- (an app sending p_audience would fail against the one-arg function), then run this.

begin;

drop function if exists public.challenge_announce(uuid, text);

create or replace function public.challenge_announce(p_event uuid)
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

revoke all on function public.challenge_announce(uuid) from public, anon;
grant execute on function public.challenge_announce(uuid) to authenticated;

do $$
declare v text;
begin
  select md5(prosrc) into v from pg_proc where oid = 'public.challenge_announce(uuid)'::regprocedure;
  if v <> '688a95f8cedeb9e170b5535b44c3c574' then
    raise exception '200 rollback: restored body md5 % is not 197''s', v;
  end if;
  if not has_function_privilege('authenticated', 'public.challenge_announce(uuid)', 'execute')
     or has_function_privilege('anon', 'public.challenge_announce(uuid)', 'execute') then
    raise exception '200 rollback: grants';
  end if;
  raise notice '200 rolled back: challenge_announce(uuid) is 197''s (md5 %)', v;
end $$;

commit;
