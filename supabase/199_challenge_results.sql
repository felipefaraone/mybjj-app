-- 199_challenge_results
-- Challenge Day, lot 3: results, fight records, the Wall card, the gym TV.
--   A. challenge_fights.result_* (winner entry or a draw, method, detail, who / when),
--      events.challenge_closed_at / challenge_closed_by, and the source function
--      challenge_fight_outcome(fight, entry) -> 'win' / 'loss' / 'draw' / null.
--   B. Staff RPCs (191's gate): challenge_set_result, challenge_clear_result,
--      challenge_close_day (Wall item + one challenge_result notification per fighter's
--      recipients, 191's route, related to the fight (metadata.event_id opens the card); idempotent). Read RPC challenge_results(event): staff
--      always, members only once the day is closed.
--   C. The Wall: challenge_result_posts (one per closed event with adult results; its id
--      is the Oss target 'challenge_results'), challenge_results_feed() (adults only,
--      results read live so a correction shows), _challenge_results_visible, toggle_oss
--      (the type list and one branch; the rest is the live text) and a wall_reactions
--      SELECT policy, as 172 / 176.
--   D. member_fights: fights from other competitions. RLS on, no policies: written only
--      through member_fight_add / member_fight_remove (the person, or a guardian with
--      'manage': 191's _challenge_actable_students), read only through fight_record.
--   E. fight_record(student): THE record (totals, Challenge Day from closed events, then
--      the outside fights). Visibility inside: an adult's for any approved user; a kid's
--      only for their guardians, themselves and staff. With no caller (the TV, inside
--      _tv_payload): adults only. Every surface calls it.
--   F. _tv_payload: one challenge block (_tv_challenge) and its screens after the races.
--      Only for a TV whose unit is in the event's unit_ids: before the day (a confirmed
--      fight) the main event, the adult card, the kids card; after a closed day, for 7
--      days, the adult results. Pages of 14. No such event: the payload is unchanged
--      (no 'challenge' key, same playlist).
--
-- Additive except the replaced CHECK, toggle_oss and _tv_payload (both checked by md5
-- before; owner, grants, SECURITY DEFINER and search_path checked unchanged after).
-- Run as ONE transaction. Re-runnable: every preflight accepts 197/189/176's state or 199's.
-- Verify: 199_challenge_results_verify.sql. Undo: 199_challenge_results_rollback.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight
-- ---------------------------------------------------------------------------
do $$
declare
  v_def  text;
  v_vals text[];
  v_md5  text;
  r      record;
begin
  foreach v_def in array array[
    'public._challenge_require_staff()', 'public._challenge_display_name(uuid)',
    'public.challenge_entry_profile(uuid)', 'public.challenge_fight_status(public.challenge_fights)',
    'public._challenge_actable_students()', 'public._competition_notify_recipients(uuid)',
    'public.create_notification(uuid, text, text, text, text, uuid, jsonb, boolean)',
    'public.challenge_announce(uuid)', 'public.is_staff()', 'public.is_admin()',
    'public.is_unit_owner_any()', 'public.current_unit()', 'public.current_status()', 'public."current_role"()'] loop
    if to_regprocedure(v_def) is null then
      raise exception '199 preflight: % missing (apply 191 / 197 first)', v_def;
    end if;
  end loop;
  if to_regclass('public.event_photos') is null then
    raise exception '199 preflight: apply 198 first';
  end if;

  -- _tv_payload: 189's body, or 199's on a re-run
  v_md5 := md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure('public._tv_payload(uuid, date, time)')), ''));
  if v_md5 not in ('c4a6ad42f787b97edf6d34e5130f275a', 'f4a69fba1572df9e378624d8d2fd6312') then
    raise exception '199 preflight: _tv_payload body md5 is %, not 189''s c4a6ad42f787b97edf6d34e5130f275a; stop and compare', v_md5;
  end if;
  -- toggle_oss: 176's body, or 199's on a re-run
  v_md5 := md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure('public.toggle_oss(text, uuid)')), ''));
  if v_md5 not in ('797d7bf7673a92239b40cfb963bbc894', 'afea2ac878d4708979706753f078c7d2') then
    raise exception '199 preflight: toggle_oss body md5 is %, not 176''s 797d7bf7673a92239b40cfb963bbc894; stop and compare', v_md5;
  end if;

  -- notifications CHECKs: exactly what 197 left (or 197's + 199's on a re-run)
  for r in select * from (values
    ('notifications_type_check',
     array['admin_message','challenge_fight_confirmed','challenge_looking_again','challenge_open','challenge_opponent_found',
           'challenge_pull_out','competition_points','competition_result','feedback_received',
           'guardian_request','photo_approved','photo_rejected','promotion'],
     array['challenge_result']),
    ('notifications_related_entity_type_check',
     array['admin_message','challenge_fight','competition_award','competition_result','event','feedback',
           'guardianship','photo_approval','promotion','trial_referral'],
     array[]::text[])
  ) as t(conname, expected, added) loop
    select pg_get_constraintdef(c.oid) into v_def
      from pg_constraint c
     where c.conrelid = 'public.notifications'::regclass and c.conname = r.conname;
    if v_def is null then
      raise exception '199 preflight: constraint % not found on public.notifications', r.conname;
    end if;
    select array_agg(m[1] order by m[1]) into v_vals
      from regexp_matches(v_def, '''([^'']+)''', 'g') as m;
    if not (v_vals = r.expected
            or v_vals = (select array_agg(x order by x) from unnest(r.expected || r.added) x)) then
      raise exception '199 preflight: % is % (expected 197''s %)', r.conname, v_vals, r.expected;
    end if;
  end loop;
end $$;

create temp table acl199 on commit drop as
  select p.oid, p.proowner, p.proacl::text as acl, p.prosecdef, p.provolatile, p.proconfig::text as cfg
    from pg_proc p
   where p.oid in (to_regprocedure('public.toggle_oss(text, uuid)'), to_regprocedure('public._tv_payload(uuid, date, time)'));

-- ---------------------------------------------------------------------------
-- A. Results on challenge_fights; the closed day on events
-- ---------------------------------------------------------------------------
alter table public.challenge_fights
  add column if not exists result_winner_entry uuid references public.challenge_entries(id),
  add column if not exists result_method       text,
  add column if not exists result_detail       text,
  add column if not exists result_at           timestamptz,
  add column if not exists result_by           uuid references public.users(id) on delete set null;

alter table public.challenge_fights drop constraint if exists challenge_fights_result_method_chk;
alter table public.challenge_fights add constraint challenge_fights_result_method_chk
  check (result_method is null or result_method in ('submission','points','decision','draw'));
alter table public.challenge_fights drop constraint if exists challenge_fights_result_detail_chk;
alter table public.challenge_fights add constraint challenge_fights_result_detail_chk
  check (result_detail is null or char_length(result_detail) between 1 and 60);
-- no result: nothing set. A draw: no winner, no detail. Otherwise a winner from this fight.
alter table public.challenge_fights drop constraint if exists challenge_fights_result_chk;
alter table public.challenge_fights add constraint challenge_fights_result_chk check (
  (result_method is null and result_winner_entry is null and result_detail is null)
  or (result_method = 'draw' and result_winner_entry is null and result_detail is null)
  or (result_method in ('submission','points','decision')
      and result_winner_entry is not null and result_winner_entry in (entry_a, entry_b)));

alter table public.events
  add column if not exists challenge_closed_at timestamptz,
  add column if not exists challenge_closed_by uuid references public.users(id) on delete set null;
comment on column public.events.challenge_closed_at is
  'Challenge Day: when staff closed the day (199, challenge_close_day). Members see results only after it.';

-- SOURCE: the result of a fight for one of its fighters. Null = no result yet.
create or replace function public.challenge_fight_outcome(f public.challenge_fights, p_entry uuid)
returns text language sql immutable set search_path = public as $$
  select case
    when f.result_method is null then null
    when p_entry is distinct from f.entry_a and p_entry is distinct from f.entry_b then null
    when f.result_method = 'draw' then 'draw'
    when f.result_winner_entry = p_entry then 'win'
    else 'loss'
  end
$$;

-- ---------------------------------------------------------------------------
-- notifications: 197's values + challenge_result (related type: 191's 'challenge_fight')
-- ---------------------------------------------------------------------------
alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type = any (array[
  'photo_approved','photo_rejected','feedback_received','promotion','admin_message',
  'guardian_request','competition_points','competition_result',
  'challenge_opponent_found','challenge_looking_again','challenge_fight_confirmed','challenge_pull_out',
  'challenge_open',
  'challenge_result'                                                      -- 199
]::text[]));

-- ---------------------------------------------------------------------------
-- C1. The Wall item: one per closed event with adult results
-- ---------------------------------------------------------------------------
create table if not exists public.challenge_result_posts (
  id           uuid primary key default gen_random_uuid(),
  event_id     uuid not null unique references public.events(id) on delete cascade,
  published_at timestamptz not null default now()
);
comment on table public.challenge_result_posts is
  'A Challenge Day results card on the Wall (199): one per closed event with adult results. id is the Oss target (challenge_results).';
alter table public.challenge_result_posts enable row level security;

-- ---------------------------------------------------------------------------
-- D. member_fights
-- ---------------------------------------------------------------------------
create table if not exists public.member_fights (
  id            uuid primary key default gen_random_uuid(),
  student_id    uuid not null references public.students(id) on delete cascade,
  fight_date    date not null,
  competition   text not null,
  opponent_name text,
  result        text not null,
  method        text not null,
  created_by    uuid default auth.uid() references public.users(id) on delete set null,
  created_at    timestamptz not null default now(),
  constraint member_fights_result_chk check (result in ('win','loss','draw')),
  constraint member_fights_method_chk check (method in ('submission','points','decision','other')),
  constraint member_fights_competition_chk check (char_length(btrim(competition)) between 1 and 80),
  constraint member_fights_opponent_chk check (opponent_name is null or char_length(btrim(opponent_name)) between 1 and 60)
);
comment on table public.member_fights is
  'Fights from other competitions (199). Written by member_fight_add / member_fight_remove, read by fight_record only.';
create index if not exists member_fights_student_idx on public.member_fights (student_id, fight_date desc);
alter table public.member_fights enable row level security;

-- ---------------------------------------------------------------------------
-- E. fight_record(student): the one source for a fight record
-- ---------------------------------------------------------------------------
create or replace function public.fight_record(p_student uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid  uuid := auth.uid();
  v_prog text;
  v_ok   boolean := false;
  v_edit boolean := false;
  v_ch   jsonb;
  v_ot   jsonb;
  v_w    integer;
  v_l    integer;
  v_d    integer;
begin
  select s.prog into v_prog from public.students s where s.id = p_student;
  if not found then return null; end if;

  if v_uid is null then
    -- no caller: only from inside SECURITY DEFINER code (the TV). anon cannot EXECUTE.
    v_ok := v_prog = 'adult';
  elsif coalesce(public.current_status(), '') <> 'approved' then
    v_ok := false;
  else
    v_edit := exists (select 1 from public._challenge_actable_students() a where a.student_id = p_student);
    v_ok := v_edit
         or public.is_staff() or public.is_admin()
         or exists (select 1 from public.students s where s.id = p_student and s.user_id = v_uid)
         or exists (select 1 from public.guardianships g
                     where g.student_id = p_student and g.guardian_user_id = v_uid and g.status = 'active')
         or v_prog = 'adult';
  end if;
  if not v_ok then return null; end if;

  -- Challenge Day: confirmed fights with a result, on a closed day
  select coalesce(jsonb_agg(jsonb_build_object(
           'fight_id', q.fid, 'event_id', q.eid, 'date', q.d, 'event_title', q.title,
           'result', q.res, 'method', q.method, 'detail', q.detail, 'opponent', q.opp)
           order by q.d desc, q.fid), '[]'::jsonb)
    into v_ch
    from (
      select f.id as fid, ev.id as eid, ev."date" as d, ev.title as title,
             public.challenge_fight_outcome(f, me.id) as res, f.result_method as method, f.result_detail as detail,
             public._challenge_display_name(case when f.entry_a = me.id then f.entry_b else f.entry_a end) as opp
        from public.challenge_entries me
        join public.challenge_fights f on f.entry_a = me.id or f.entry_b = me.id
        join public.events ev on ev.id = f.event_id
       where me.student_id = p_student
         and ev.type = 'challenge_day' and ev.challenge_closed_at is not null
         and public.challenge_fight_status(f) = 'confirmed'
         and f.result_method is not null
    ) q;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', m.id, 'date', m.fight_date, 'competition', m.competition,
           'opponent', m.opponent_name, 'result', m.result, 'method', m.method)
           order by m.fight_date desc, m.created_at desc, m.id), '[]'::jsonb)
    into v_ot
    from public.member_fights m
   where m.student_id = p_student;

  select count(*) filter (where x ->> 'result' = 'win'),
         count(*) filter (where x ->> 'result' = 'loss'),
         count(*) filter (where x ->> 'result' = 'draw')
    into v_w, v_l, v_d
    from jsonb_array_elements(v_ch || v_ot) x;

  return jsonb_build_object(
    'student_id', p_student, 'prog', v_prog, 'can_edit', v_edit,
    'wins', v_w, 'losses', v_l, 'draws', v_d, 'total', v_w + v_l + v_d,
    'challenge', v_ch, 'other', v_ot);
end $$;

-- the person, or a guardian with 'manage' (191's actable rule)
create or replace function public.member_fight_add(
  p_student uuid, p_fight_date date, p_competition text, p_opponent_name text, p_result text, p_method text)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_id    uuid;
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  v_comp  text := nullif(btrim(coalesce(p_competition, '')), '');
  v_opp   text := nullif(btrim(coalesce(p_opponent_name, '')), '');
begin
  if auth.uid() is null or coalesce(public.current_status(), '') <> 'approved' then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from public._challenge_actable_students() a where a.student_id = p_student) then
    raise exception 'You can only add fights for yourself or your child' using errcode = '42501';
  end if;
  if v_comp is null then raise exception 'Add the competition' using errcode = 'check_violation'; end if;
  if char_length(v_comp) > 80 then raise exception 'The competition name is too long' using errcode = 'check_violation'; end if;
  if v_opp is not null and char_length(v_opp) > 60 then raise exception 'The opponent''s name is too long' using errcode = 'check_violation'; end if;
  if p_fight_date is null or p_fight_date > v_today or p_fight_date < date '1990-01-01' then
    raise exception 'Pick the date of the fight' using errcode = 'check_violation';
  end if;
  if p_result is null or p_result not in ('win','loss','draw') then
    raise exception 'Pick win, loss or draw' using errcode = 'check_violation';
  end if;
  if p_method is null or p_method not in ('submission','points','decision','other') then
    raise exception 'Pick how' using errcode = 'check_violation';
  end if;
  insert into public.member_fights (student_id, fight_date, competition, opponent_name, result, method, created_by)
  values (p_student, p_fight_date, v_comp, v_opp, p_result, p_method, auth.uid())
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.member_fight_remove(p_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_student uuid;
begin
  if auth.uid() is null or coalesce(public.current_status(), '') <> 'approved' then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  select m.student_id into v_student from public.member_fights m where m.id = p_id;
  if v_student is null then return false; end if;
  if not exists (select 1 from public._challenge_actable_students() a where a.student_id = v_student) then
    raise exception 'You can only remove fights for yourself or your child' using errcode = '42501';
  end if;
  delete from public.member_fights where id = p_id;
  return true;
end $$;

-- ---------------------------------------------------------------------------
-- B. Staff RPCs: results and closing the day
-- ---------------------------------------------------------------------------
create or replace function public.challenge_set_result(
  p_fight uuid, p_winner_entry uuid, p_method text, p_detail text default null)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  f       public.challenge_fights%rowtype;
  v_date  date;
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  v_det   text := nullif(btrim(coalesce(p_detail, '')), '');
begin
  perform public._challenge_require_staff();
  select * into f from public.challenge_fights where id = p_fight for update;
  if not found then raise exception 'Fight not found'; end if;
  if public.challenge_fight_status(f) <> 'confirmed' then
    raise exception 'Only a confirmed fight can have a result' using errcode = 'check_violation';
  end if;
  select ev."date" into v_date from public.events ev where ev.id = f.event_id;
  if v_date > v_today then
    raise exception 'Results go in on the day' using errcode = 'check_violation';
  end if;
  if p_method is null or p_method not in ('submission','points','decision','draw') then
    raise exception 'Pick how the fight ended' using errcode = 'check_violation';
  end if;
  if p_method = 'draw' then
    p_winner_entry := null; v_det := null;
  elsif p_winner_entry is null or p_winner_entry not in (f.entry_a, f.entry_b) then
    raise exception 'Pick who won' using errcode = 'check_violation';
  end if;
  if v_det is not null and char_length(v_det) > 60 then
    raise exception 'Keep the detail under 60 characters' using errcode = 'check_violation';
  end if;
  update public.challenge_fights
     set result_winner_entry = p_winner_entry, result_method = p_method, result_detail = v_det,
         result_at = now(), result_by = auth.uid()
   where id = p_fight;
  return jsonb_build_object('fight_id', p_fight, 'winner_entry', p_winner_entry, 'method', p_method, 'detail', v_det);
end $$;

-- Before the day is closed only (after it, change the result instead).
create or replace function public.challenge_clear_result(p_fight uuid)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare f public.challenge_fights%rowtype; v_closed timestamptz;
begin
  perform public._challenge_require_staff();
  select * into f from public.challenge_fights where id = p_fight for update;
  if not found then raise exception 'Fight not found'; end if;
  if public.challenge_fight_status(f) <> 'confirmed' then
    raise exception 'Only a confirmed fight can have a result' using errcode = 'check_violation';
  end if;
  select ev.challenge_closed_at into v_closed from public.events ev where ev.id = f.event_id;
  if v_closed is not null then
    raise exception 'The day is closed: change the result instead' using errcode = 'check_violation';
  end if;
  update public.challenge_fights
     set result_winner_entry = null, result_method = null, result_detail = null, result_at = null, result_by = null
   where id = p_fight;
  return true;
end $$;

-- Text of one result for one fighter: "Win by submission · Armbar · vs Daniel Price"
create or replace function public._challenge_result_line(f public.challenge_fights, p_entry uuid)
returns text language sql stable security definer set search_path = public as $$
  select case public.challenge_fight_outcome(f, p_entry)
           when 'win' then 'Win by ' || f.result_method
           when 'loss' then 'Loss by ' || f.result_method
           else 'Draw' end
      || coalesce(' · ' || f.result_detail, '')
      || ' · vs ' || public._challenge_display_name(case when f.entry_a = p_entry then f.entry_b else f.entry_a end)
$$;

create or replace function public.challenge_close_day(p_event uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_ev      public.events%rowtype;
  v_today   date := (now() at time zone 'Australia/Sydney')::date;
  v_total   integer;
  v_missing integer;
  v_adults  integer;
  v_post    uuid;
  v_count   integer := 0;
  v_id      uuid;
  f         public.challenge_fights%rowtype;
  v_ent     uuid;
  v_student uuid;
  v_first   text;
  r         record;
begin
  perform public._challenge_require_staff();
  select * into v_ev from public.events where id = p_event for update;
  if not found or v_ev.type is distinct from 'challenge_day' then
    raise exception 'This is not a Challenge Day event';
  end if;
  if v_ev.challenge_closed_at is not null then
    return jsonb_build_object('closed_at', v_ev.challenge_closed_at, 'already', true, 'notified', 0,
                              'post_id', (select p.id from public.challenge_result_posts p where p.event_id = p_event));
  end if;
  if v_ev."date" > v_today then
    raise exception 'The day can be closed on the day or after it' using errcode = 'check_violation';
  end if;

  select count(*), count(*) filter (where x.result_method is null)
    into v_total, v_missing
    from public.challenge_fights x
   where x.event_id = p_event and public.challenge_fight_status(x) = 'confirmed';
  if v_total = 0 then
    raise exception 'There are no confirmed fights to close' using errcode = 'check_violation';
  end if;
  if v_missing > 0 then
    raise exception '% % still need a result', v_missing, case when v_missing = 1 then 'fight' else 'fights' end
      using errcode = 'check_violation';
  end if;

  update public.events set challenge_closed_at = now(), challenge_closed_by = auth.uid() where id = p_event;

  -- the Wall item: adults only, and only when there is an adult fight
  select count(*) into v_adults
    from public.challenge_fights x
    cross join lateral public.challenge_entry_profile(x.entry_a) pa
   where x.event_id = p_event and public.challenge_fight_status(x) = 'confirmed' and pa.prog = 'adult';
  if v_adults > 0 then
    insert into public.challenge_result_posts (event_id) values (p_event)
    on conflict (event_id) do nothing
    returning id into v_post;
  end if;

  -- every fighter (student, not guest): themselves and their guardians (191's route)
  for f in
    select * from public.challenge_fights x
     where x.event_id = p_event and public.challenge_fight_status(x) = 'confirmed'
     order by x.bout_order nulls last, x.start_time nulls last, x.id
  loop
    foreach v_ent in array array[f.entry_a, f.entry_b] loop
      select e.student_id, coalesce(nullif(btrim(s.first_name),''), split_part(btrim(s.full_name),' ',1))
        into v_student, v_first
        from public.challenge_entries e left join public.students s on s.id = e.student_id
       where e.id = v_ent;
      continue when v_student is null;
      for r in select * from public._competition_notify_recipients(v_student) loop
        begin
          v_id := public.create_notification(
            r.user_id, 'challenge_result',
            case when r.is_guardian then coalesce(v_first, 'Your child') || '''s Challenge Day result'
                 else 'Your Challenge Day result' end,
            public._challenge_result_line(f, v_ent), 'challenge_fight', f.id,   -- per fight: create_notification dedupes per entity
            jsonb_build_object('event_id', p_event, 'fight_id', f.id, 'entry_id', v_ent, 'student_id', v_student), false);
          if v_id is not null then v_count := v_count + 1; end if;
        exception when others then
          raise warning 'challenge result notify failed: %', sqlerrm;
        end;
      end loop;
    end loop;
  end loop;

  return jsonb_build_object('closed_at', now(), 'already', false, 'notified', v_count, 'post_id', v_post);
end $$;

-- Read: the results of one event. Staff always, every fight. Anyone who can see the
-- event's card (challenge_fight_card's rule) only once the day is closed, and then the
-- adult fights plus the fights of the people they act for: a kid's result reaches only
-- their parents (and the kid), never other members.
create or replace function public.challenge_results(p_event uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare v_ev public.events%rowtype; v_staff boolean; v_fights jsonb;
begin
  select * into v_ev from public.events where id = p_event and type = 'challenge_day';
  if not found then return null; end if;
  v_staff := public.is_staff() or public.is_admin();
  if not (v_staff or public.current_unit() = any(v_ev.unit_ids)) then return null; end if;
  if v_staff or v_ev.challenge_closed_at is not null then
    select coalesce(jsonb_agg(jsonb_build_object(
             'fight_id', f.id, 'winner_entry', f.result_winner_entry,
             'winner', case when f.result_winner_entry = f.entry_a then 'a' when f.result_winner_entry = f.entry_b then 'b' end,
             'method', f.result_method, 'detail', f.result_detail)
             order by f.bout_order nulls last, f.start_time nulls last, f.id), '[]'::jsonb)
      into v_fights
      from public.challenge_fights f
      cross join lateral public.challenge_entry_profile(f.entry_a) pa
     where f.event_id = p_event and public.challenge_fight_status(f) = 'confirmed' and f.result_method is not null
       and ( v_staff or pa.prog = 'adult'
             or exists (select 1 from public._challenge_actable_students() a
                          join public.challenge_entries e on e.student_id = a.student_id
                         where e.id in (f.entry_a, f.entry_b)) );
  else
    v_fights := '[]'::jsonb;
  end if;
  return jsonb_build_object('event_id', p_event, 'date', v_ev."date",
                            'closed_at', v_ev.challenge_closed_at, 'fights', v_fights);
end $$;

-- ---------------------------------------------------------------------------
-- C2. The Wall feed and the Oss rule
-- ---------------------------------------------------------------------------
-- An adult fight's result, for the Wall and the TV (main event first, then co-main, then bout order)
create or replace function public._challenge_adult_results(p_event uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'fight_id', f.id, 'billing', f.billing, 'start_time', to_char(f.start_time, 'HH24:MI'),
           'a_name', public._challenge_display_name(f.entry_a), 'b_name', public._challenge_display_name(f.entry_b),
           'a_student_id', pa.student_id, 'b_student_id', pb.student_id,
           'a_gym', pa.gym, 'b_gym', pb.gym,
           'winner', case when f.result_winner_entry = f.entry_a then 'a' when f.result_winner_entry = f.entry_b then 'b' end,
           'method', f.result_method, 'detail', f.result_detail)
           order by (f.billing = 'main') desc, (f.billing = 'co_main') desc, f.bout_order nulls last, f.start_time nulls last, f.id), '[]'::jsonb)
    from public.challenge_fights f
    cross join lateral public.challenge_entry_profile(f.entry_a) pa
    cross join lateral public.challenge_entry_profile(f.entry_b) pb
   where f.event_id = p_event and public.challenge_fight_status(f) = 'confirmed'
     and f.result_method is not null and pa.prog = 'adult'
$$;

create or replace function public._challenge_results_visible(p_target uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1
      from public.challenge_result_posts p
      join public.events ev on ev.id = p.event_id
     where p.id = p_target
       and ev.type = 'challenge_day' and ev.challenge_closed_at is not null
       and ( public.is_unit_owner_any() or public.current_unit() = any(ev.unit_ids) )
       and jsonb_array_length(public._challenge_adult_results(ev.id)) > 0)
$$;

create or replace function public.challenge_results_feed()
returns table (
  id           uuid,
  event_id     uuid,
  title        text,
  event_date   date,
  unit_ids     uuid[],
  unit_names   text[],
  published_at timestamptz,
  fights       jsonb
)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  if coalesce(public.current_status(), '') <> 'approved' then
    raise exception 'not allowed' using errcode = 'insufficient_privilege';
  end if;
  return query
    select p.id, ev.id, ev.title::text, ev."date", ev.unit_ids,
           array(select btrim(u.name)::text from public.units u where u.id = any(ev.unit_ids) order by btrim(u.name)),
           p.published_at, x.fights
      from public.challenge_result_posts p
      join public.events ev on ev.id = p.event_id
      cross join lateral (select public._challenge_adult_results(ev.id) as fights) x
     where ev.type = 'challenge_day' and ev.challenge_closed_at is not null
       and ( public.is_unit_owner_any() or public.current_unit() = any(ev.unit_ids) )
       and jsonb_array_length(x.fights) > 0
     order by p.published_at desc, p.id;
end $$;

-- ---------------------------------------------------------------------------
-- F1. The TV's Challenge Day block for one unit (null = no screens)
-- ---------------------------------------------------------------------------
create or replace function public._tv_challenge_fighter(p_entry uuid, p_tape boolean)
returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare p record; v_photo text; v_rec jsonb; v_out jsonb;
begin
  select * into p from public.challenge_entry_profile(p_entry);
  if p.entry_id is null then return null; end if;
  if p.prog = 'adult' and p.student_id is not null then
    select nullif(s.photo_url::text, '') into v_photo from public.students s where s.id = p.student_id;
    v_rec := public.fight_record(p.student_id);          -- the TV has no caller: adults only
    if coalesce((v_rec ->> 'total')::integer, 0) > 0 then
      v_rec := jsonb_build_object('wins', v_rec -> 'wins', 'losses', v_rec -> 'losses', 'draws', v_rec -> 'draws');
    else
      v_rec := null;
    end if;
  end if;
  v_out := jsonb_build_object('name', public._challenge_display_name(p_entry), 'minor', p.prog = 'kids',
             'belt', p.belt, 'degree', p.degree, 'gym', p.gym,
             'photo_path', case when p.prog = 'adult' then v_photo end,      -- kids and guests: never
             'record', v_rec);
  if p_tape and p.prog = 'adult' then
    v_out := v_out || jsonb_build_object('age', p.age, 'height_cm', p.height_cm, 'weight_kg', p.weight_kg);
  end if;
  return v_out;
end $$;

create or replace function public._tv_challenge(p_unit uuid, p_today date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_ev    public.events%rowtype;
  v_phase text;
  v_main  jsonb;
  v_ad    jsonb := '[]'::jsonb;
  v_kd    jsonb := '[]'::jsonb;
  v_res   jsonb := '[]'::jsonb;
  v_scr   text[] := '{}';
  v_first text;
  v_total integer;
  v_pages integer;
  k       integer;
  f       record;
  v_fj    jsonb;
begin
  if p_unit is null or p_today is null then return null; end if;

  -- before the day: the soonest open event (today or later) with a confirmed fight
  select ev.* into v_ev
    from public.events ev
   where ev.type = 'challenge_day' and p_unit = any(ev.unit_ids)
     and ev."date" >= p_today and ev.challenge_closed_at is null
     and exists (select 1 from public.challenge_fights x
                  where x.event_id = ev.id and public.challenge_fight_status(x) = 'confirmed')
   order by ev."date", ev.id
   limit 1;
  if found then
    v_phase := 'card';
  else
    -- after the day: a closed event dated in the last 7 days, with adult results
    select ev.* into v_ev
      from public.events ev
     where ev.type = 'challenge_day' and p_unit = any(ev.unit_ids)
       and ev.challenge_closed_at is not null
       and ev."date" between p_today - 7 and p_today
       and jsonb_array_length(public._challenge_adult_results(ev.id)) > 0
     order by ev."date" desc, ev.id
     limit 1;
    if not found then return null; end if;
    v_phase := 'results';
  end if;

  select to_char(min(x.start_time), 'HH24:MI'), count(*) into v_first, v_total
    from public.challenge_fights x
   where x.event_id = v_ev.id and public.challenge_fight_status(x) = 'confirmed';

  if v_phase = 'card' then
    for f in
      select x.id, x.billing, x.start_time, pa.prog, x.entry_a, x.entry_b
        from public.challenge_fights x
        cross join lateral public.challenge_entry_profile(x.entry_a) pa
       where x.event_id = v_ev.id and public.challenge_fight_status(x) = 'confirmed'
       order by x.bout_order nulls last, x.start_time nulls last, x.created_at, x.id
    loop
      v_fj := jsonb_build_object('fight_id', f.id, 'billing', f.billing, 'prog', f.prog,
                'start_time', to_char(f.start_time, 'HH24:MI'),
                'a', public._tv_challenge_fighter(f.entry_a, f.billing = 'main' and v_main is null),
                'b', public._tv_challenge_fighter(f.entry_b, f.billing = 'main' and v_main is null));
      if f.billing = 'main' and v_main is null then
        v_main := v_fj;
      elsif f.prog = 'kids' then
        v_kd := v_kd || jsonb_build_array(v_fj);
      else
        v_ad := v_ad || jsonb_build_array(v_fj);
      end if;
    end loop;
    if v_main is not null then v_scr := v_scr || 'challenge_main'::text; end if;
    v_pages := ceil(jsonb_array_length(v_ad) / 14.0)::integer;
    for k in 1 .. v_pages loop
      v_scr := v_scr || (case when k = 1 then 'challenge_card_adults' else 'challenge_card_p' || k || '_adults' end);
    end loop;
    v_pages := ceil(jsonb_array_length(v_kd) / 14.0)::integer;
    for k in 1 .. v_pages loop
      v_scr := v_scr || (case when k = 1 then 'challenge_card_kids' else 'challenge_card_p' || k || '_kids' end);
    end loop;
  else
    for f in select value as r from jsonb_array_elements(public._challenge_adult_results(v_ev.id)) loop
      select jsonb_build_object('fight_id', x.id, 'billing', x.billing, 'start_time', to_char(x.start_time, 'HH24:MI'),
               'a', public._tv_challenge_fighter(x.entry_a, false), 'b', public._tv_challenge_fighter(x.entry_b, false),
               'result', jsonb_build_object('winner', f.r ->> 'winner', 'method', x.result_method, 'detail', x.result_detail))
        into v_fj
        from public.challenge_fights x where x.id = (f.r ->> 'fight_id')::uuid;
      v_res := v_res || jsonb_build_array(v_fj);
    end loop;
    v_pages := ceil(jsonb_array_length(v_res) / 14.0)::integer;
    for k in 1 .. v_pages loop
      v_scr := v_scr || (case when k = 1 then 'challenge_results' else 'challenge_results_p' || k end);
    end loop;
  end if;

  if coalesce(array_length(v_scr, 1), 0) = 0 then return null; end if;

  return jsonb_build_object(
    'event_id', v_ev.id, 'title', v_ev.title, 'date', v_ev."date", 'phase', v_phase,
    'units', to_jsonb(array(select btrim(u.name)::text from public.units u where u.id = any(v_ev.unit_ids) order by btrim(u.name))),
    'host', (select btrim(u.name) from public.units u where u.id = v_ev.unit_ids[1]),
    'pullouts_close_on', v_ev.pullouts_close_on,
    'results_until', v_ev."date" + 7,
    'first_time', v_first, 'total', v_total,
    'main', v_main, 'adults', v_ad, 'kids', v_kd, 'results', v_res,
    'per_page', 14,
    'screens', to_jsonb(v_scr));
end $$;

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------
revoke all on public.member_fights, public.challenge_result_posts from public, anon, authenticated;
grant all on public.member_fights, public.challenge_result_posts to service_role;

do $$
declare v text;
begin
  -- member / staff RPCs: authenticated only (each one checks who inside)
  foreach v in array array[
    'public.challenge_set_result(uuid, uuid, text, text)', 'public.challenge_clear_result(uuid)',
    'public.challenge_close_day(uuid)', 'public.challenge_results(uuid)', 'public.challenge_results_feed()',
    'public.fight_record(uuid)', 'public.member_fight_add(uuid, date, text, text, text, text)',
    'public.member_fight_remove(uuid)',
    'public._challenge_results_visible(uuid)'] loop          -- the wall_reactions policy runs as the caller (176)
    execute format('revoke all on function %s from public, anon', v);
    execute format('grant execute on function %s to authenticated', v);
  end loop;
  -- internal: only from inside SECURITY DEFINER code
  foreach v in array array[
    'public.challenge_fight_outcome(public.challenge_fights, uuid)',
    'public._challenge_result_line(public.challenge_fights, uuid)',
    'public._challenge_adult_results(uuid)', 'public._tv_challenge_fighter(uuid, boolean)',
    'public._tv_challenge(uuid, date)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', v);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- C3. Oss on the results card: toggle_oss (the live 176 text; ONLY the type list and
-- the 'challenge_results' branch change) and its wall_reactions SELECT policy
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.toggle_oss(p_target_type text, p_target_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_uid uuid := auth.uid();
  v_ok boolean; v_exist uuid; v_count integer; v_react boolean;
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  if public.current_status() <> 'approved' then raise exception 'not approved'; end if;
  if public.current_role() not in ('student','instructor') then raise exception 'not allowed'; end if;
  if p_target_type not in ('promotion','post','member','champions','month_champions','race_start','challenge_results') then raise exception 'unsupported target type'; end if;

  if p_target_type = 'promotion' then
    select true into v_ok
    from public.promotions p
    join public.students s on s.id = p.student_id
    where p.id = p_target_id and s.prog = 'adult'
      and ( public.is_unit_owner_any() or s.unit_id = public.current_unit() )
    limit 1;
  elsif p_target_type = 'member' then
    -- A welcome card. Same visibility rule as a promotion: adult only, so a
    -- child is never reactable, and same unit unless the caller owns units.
    select true into v_ok
    from public.students s
    where s.id = p_target_id and s.prog = 'adult' and s.active is true
      and ( public.is_unit_owner_any() or s.unit_id = public.current_unit() )
    limit 1;
  elsif p_target_type = 'champions' then
    -- 161: a Cup champions card (target = the adult division). Adults only, a
    -- published event, same unit unless the caller owns units.
    select true into v_ok
    from public.competition_divisions d
    join public.competitions c on c.id = d.competition_id
    where d.id = p_target_id and d.audience = 'adult'
      and c.kind = 'event' and c.published_at is not null
      and ( public.is_unit_owner_any() or d.unit_id = public.current_unit() )
    limit 1;
  elsif p_target_type = 'month_champions' then
    -- 172: a Monthly race champions card (target = _month_champions_target of
    -- the adult division and the month). Adults only, a published month, same
    -- unit unless the caller owns units.
    v_ok := public._month_champions_visible(p_target_id);
  elsif p_target_type = 'race_start' then
    -- 176: a race start post (target = competition_start_posts.id). Adult
    -- divisions only, never a draft, same unit unless the caller owns units.
    v_ok := public._race_start_visible(p_target_id);
  elsif p_target_type = 'challenge_results' then
    -- 199: a Challenge Day results card (target = challenge_result_posts.id).
    -- Adult fights only, a closed day, the event's units unless the caller owns units.
    v_ok := public._challenge_results_visible(p_target_id);
  else
    select true into v_ok
    from public.posts po
    where po.id = p_target_id and po.active is true
      and ( public.is_unit_owner_any() or po.unit_id = public.current_unit() )
    limit 1;
  end if;
  if v_ok is not true then raise exception 'target not visible'; end if;

  select id into v_exist from public.wall_reactions
  where target_type = p_target_type and target_id = p_target_id
    and reactor_user_id = v_uid and kind = 'oss';

  if v_exist is not null then
    delete from public.wall_reactions where id = v_exist;
    v_react := false;
  else
    insert into public.wall_reactions(target_type, target_id, reactor_user_id, kind)
    values (p_target_type, p_target_id, v_uid, 'oss');
    v_react := true;
  end if;

  select count(*) into v_count from public.wall_reactions
  where target_type = p_target_type and target_id = p_target_id and kind = 'oss';

  return jsonb_build_object('count', v_count, 'reacted', v_react);
end $function$
;

drop policy if exists wall_reactions_select_challenge_results on public.wall_reactions;
create policy wall_reactions_select_challenge_results on public.wall_reactions for select using (
  target_type = 'challenge_results' and public.current_status() = 'approved'
  and ( public.current_role() = any (array['student','instructor']) or public.is_admin() )
  and public._challenge_results_visible(wall_reactions.target_id));

-- ---------------------------------------------------------------------------
-- F2. _tv_payload: the live 189 text; ONLY the two declares, the no-board branch, the
-- block after the Cup screens and the 'challenge' key on the return change
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._tv_payload(p_screen uuid, p_today date, p_now time without time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c          public.competitions;
  v_unit     uuid;
  v_unit_nm  text;
  v_phase    text;
  v_from     date;
  v_to       date;
  v_places   integer := 0;
  v_week     jsonb;
  v_all      jsonb;     -- this unit's ranked rows, hidden members removed (sid internal)
  v_battle   jsonb;
  v_boards   jsonb := '{}'::jsonb;
  v_chase    jsonb := '{}'::jsonb;
  v_rules    jsonb;
  v_feed     jsonb;
  v_feed7    integer := 0;
  v_feed7a   integer := 0;     -- 157: adult items only
  v_feed7k   integer := 0;     -- 160: kids items only
  v_show_bat boolean := false; -- 157: tv_screens.show_battle
  v_cands    jsonb;            -- 157: today's classes (the next class bar's rows)
  v_focus    text;             -- 157: 'kids' / 'adult' / null (everything)
  v_bat_a    boolean;
  v_bat_k    boolean;
  v_cupc     public.competitions;   -- 161: the event that just ended here
  v_cup      jsonb;                 -- 161: its block (provisional / published)
  v_cupscr   text[] := '{}';        -- 161: its screens for this focus
  v_cupw     numeric[] := '{}';
  v_nr       integer;               -- 161: how many race screens lead the playlist
  v_nowm     numeric;          -- 158: now, minutes since midnight
  v_run      jsonb;            -- 158: classes running now
  v_wt       time;             -- 158: the window classes' start (latest start in the window)
  v_win      jsonb;            -- 158: window classes, held ones removed
  v_upnext   jsonb := '[]'::jsonb;  -- 158: one block per audience of the window classes
  v_g        record;
  v_blk      jsonb;
  v_psql     text;             -- 158: who is on a class's list, and their status
  v_state    text;             -- 158: next_class.state
  v_nc       jsonb;            -- 158: the class next_class describes
  v_ncid     uuid;
  v_nct      time;
  v_gi       jsonb;
  v_last     jsonb;
  v_next     jsonb;
  v_play     jsonb := '[]'::jsonb;
  v_list     jsonb;
  v_el       jsonb;
  v_a        jsonb;
  v_b        jsonb;
  v_gap      numeric;
  v_p        integer;
  v_aud      text;
  v_pf       date;
  v_pt       date;
  v_mc       uuid;              -- 174: the unit's Monthly race
  v_mpub     date;              -- 174: the Sydney day its last month was published
  v_exc      jsonb;
  v_arr      jsonb := '[]'::jsonb;  -- 164: who has arrived for the window classes
  v_cls      record;
  v_going    jsonb;
  v_screens  text[] := '{}';
  v_weights  numeric[] := '{}';
  v_sum      numeric;
  v_secs     integer[];
  v_left     integer;
  i          integer;
  v_curr     jsonb := jsonb_build_object('adult', null, 'kids', null);  -- 189: this week's curriculum per audience
  v_cw       integer;               -- 189: the unit's cycle week on p_today
  v_cwu      record;                -- 189: the unit's anchor and length
  v_cwr      record;                -- 189: the programme_weeks row
  v_cwb      jsonb;                 -- 189: the block both audiences may share
  v_cws      date;                  -- 189: first day of that cycle week
  v_chal     jsonb;                 -- 199: the Challenge Day block (null = none)
  v_chs      text[];                -- 199: its screens for this playlist
begin
  select s.unit_id, u.name::text, coalesce(s.show_battle, false) into v_unit, v_unit_nm, v_show_bat
    from public.tv_screens s join public.units u on u.id = s.unit_id
   where s.id = p_screen;
  if v_unit is null then
    return null;
  end if;

  -- The board in force (competition_for_date's choice; drafts never).
  select x.* into c
    from public.competitions x
   where x.status = 'active' and x.kind = 'event'
     and p_today between x.starts_on and x.ends_on                  -- 161: the event drives the board only while it runs
     and exists (select 1 from public.competition_divisions d where d.competition_id = x.id and d.unit_id = v_unit)
   order by x.starts_on desc, x.created_at desc
   limit 1;
  if c.id is null then
    select x.* into c
      from public.competitions x
     where x.status = 'active' and x.kind = 'monthly'
     order by x.created_at desc
     limit 1;
  end if;
  if c.id is null then
    -- 199: no board, but a Challenge Day for this unit: its screens alone
    v_chal := public._tv_challenge(v_unit, p_today);
    if v_chal is not null then
      v_chs := array(select x from jsonb_array_elements_text(v_chal -> 'screens') with ordinality t(x, o) order by o);
      select jsonb_agg(jsonb_build_object('screen', v_chs[n],
               'seconds', 90 / array_length(v_chs, 1) + case when n <= 90 % array_length(v_chs, 1) then 1 else 0 end) order by n)
        into v_play from generate_subscripts(v_chs, 1) n;
      return jsonb_build_object('generated_at', now(), 'today', p_today,
        'unit', jsonb_build_object('name', v_unit_nm), 'theme', null, 'competition', null,
        'playlist', v_play, 'challenge', v_chal);
    end if;
    return jsonb_build_object('generated_at', now(), 'today', p_today,
      'unit', jsonb_build_object('name', v_unit_nm), 'theme', null, 'competition', null,
      'playlist', '[]'::jsonb);
  end if;

  if c.kind = 'event' then
    v_from   := c.starts_on;
    v_to     := c.ends_on;
    v_phase  := 'live';                                              -- 161: no automatic final phase
    v_places := case when jsonb_typeof(c.prizes) = 'array' then jsonb_array_length(c.prizes) else 0 end;
  else
    v_from  := date_trunc('month', p_today)::date;
    v_to    := (date_trunc('month', p_today) + interval '1 month - 1 day')::date;
    v_phase := 'live';
  end if;

  -- Points in the last 7 days (the tale of the tape), same engine.
  select coalesce(jsonb_object_agg(w.student_id::text, w.points), '{}'::jsonb) into v_week
    from public._competition_scores(c.id, greatest(v_from, p_today - 6), least(v_to, p_today)) w
   where w.unit_id = v_unit and w.points > 0;

  -- One scoring run: this unit's rows. 159: the battle of both units comes from
  -- the one source, public._competition_battle (158's formula, same p_today).
  with r as materialized (
    select * from public._competition_ranked(c.id, v_from, v_to)
  )
  select
    -- 166: a hidden member keeps their spot as "Anonymous" (no id, name, photo or
    -- belt; 'anonymous' true); the feed, Up next and arrivals still never show them
    (select coalesce(jsonb_agg(jsonb_build_object(
              'sid', case when r.leaderboard_hidden is true then null else r.student_id end,
              'audience', r.audience, 'minor', r.minor, 'rank', r.rank, 'prize_rank', r.prize_rank,
              'name', case when r.leaderboard_hidden is true then 'Anonymous' else r.display_name end,
              'photo_path', case when r.minor or r.leaderboard_hidden is true then null else nullif(r.photo_url, '') end,
              'belt', case when r.leaderboard_hidden is true then null else r.belt end,
              'degree', case when r.leaderboard_hidden is true then 0 else coalesce(r.degree, 0) end,
              'points', r.points, 'classes', r.classes_count,
              'gi', r.gi_points, 'nogi', r.nogi_points,
              'week', coalesce((v_week ->> r.student_id::text)::numeric, 0),
              'staff', r.prize_eligible is false) || case when r.leaderboard_hidden is true then jsonb_build_object('anonymous', true) else '{}'::jsonb end
            order by r.audience, r.rank, case when r.leaderboard_hidden is true then 'Anonymous' else r.display_name end), '[]'::jsonb)
       from r
      where r.unit_id = v_unit),                                                -- 166: hidden rows kept, as Anonymous
    (select jsonb_build_object(
              'adult', coalesce(jsonb_agg(b.o order by b.nm) filter (where b.audience = 'adult'), '[]'::jsonb),
              'kids',  coalesce(jsonb_agg(b.o order by b.nm) filter (where b.audience = 'kids'),  '[]'::jsonb))
       from (select x.audience, x.unit_name as nm,                                         -- 159
                    jsonb_build_object('unit', x.unit_name, 'here', x.unit_id = v_unit,
                      'active', x.active_students,
                      'classes', x.total_classes,
                      'avg', case when x.active_students = 0 then 0::numeric else round(x.avg_classes, 2) end,
                      'points', x.points,
                      'base', x.base,
                      'per_member', x.per_member) as o
               from public._competition_battle(c.id, v_from, v_to, p_today) x
              where x.unit_name is not null) b)
    into v_all, v_battle;

  -- Boards (top 10 with points) and the chase, per audience.
  foreach v_aud in array array['adult', 'kids'] loop
    select coalesce(jsonb_agg(e order by (e ->> 'rank')::integer, e ->> 'name'), '[]'::jsonb) into v_list
      from jsonb_array_elements(v_all) e
     where e ->> 'audience' = v_aud and (e ->> 'points')::numeric > 0;
    v_boards := v_boards || jsonb_build_object(v_aud, jsonb_build_object(
      'count', jsonb_array_length(v_list),
      'rows', coalesce((select jsonb_agg(x - 'sid' order by n)
                          from jsonb_array_elements(v_list) with ordinality t(x, n) where n <= 10), '[]'::jsonb)));

    -- 175: the chase is between prize places only (staff have none). One list
    -- per audience, the one the event branch built: prize place, then name. A
    -- hidden member stays in it as Anonymous (hidden is not staff). v_list is
    -- not read after the board above, so it becomes that list.
    select coalesce(jsonb_agg(e order by (e ->> 'prize_rank')::integer, e ->> 'name'), '[]'::jsonb) into v_list
      from jsonb_array_elements(v_list) e where (e ->> 'staff')::boolean is false and e ->> 'prize_rank' is not null;
    v_el := null;
    if v_phase = 'live' and jsonb_array_length(v_list) >= 2 then
      v_a := v_list -> 0;
      v_b := v_list -> 1;
      v_gap := (v_a ->> 'points')::numeric - (v_b ->> 'points')::numeric;
      if v_gap <= greatest(3, (v_a ->> 'points')::numeric * 0.15) then
        -- place = the leader's prize place
        v_el := jsonb_build_object('kind', 'first', 'place', (v_a ->> 'prize_rank')::integer,
                  'a', v_a - 'sid', 'b', v_b - 'sid', 'gap', v_gap);
      else
        -- the fight for the last prize place; with no prizes (the monthly race),
        -- the fight for 3rd
        v_p := case when v_places > 0 then v_places else 3 end;
        v_a := v_list -> (v_p - 1);
        v_b := v_list -> v_p;
        if v_a is not null and v_b is not null then
          v_el := jsonb_build_object('kind', 'place', 'place', v_p, 'prize', v_places > 0,
                    'a', v_a - 'sid', 'b', v_b - 'sid',
                    'gap', (v_a ->> 'points')::numeric - (v_b ->> 'points')::numeric, 'lead_gap', v_gap);
        end if;
      end if;
    end if;
    v_chase := v_chase || jsonb_build_object(v_aud, v_el);
  end loop;

  -- How to score: the enabled rules that give points.
  select coalesce(jsonb_agg(jsonb_build_object('key', r.rule_key, 'label', k.label,
                    'description', k.description, 'points', r.points) order by k.sort, r.rule_key), '[]'::jsonb)
    into v_rules
    from public.competition_rules r
    join public.competition_rule_catalog k on k.key = r.rule_key
   where r.competition_id = c.id and r.enabled is true and r.points > 0;

  -- Latest points: awards that count and referral points, in the period up to
  -- today, for this unit's visible members (the scoring rules, not re-derived).
  with vis as (
    select (e ->> 'sid')::uuid as sid, e from jsonb_array_elements(v_all) e
  ),
  rl as (
    select r.rule_key, r.points, k.label, k.source
      from public.competition_rules r
      join public.competition_rule_catalog k on k.key = r.rule_key
     where r.competition_id = c.id and r.enabled is true and r.points > 0
  ),
  ev as (
    select w.student_id as sid, w.award_key as key, w.award_date as d, w.created_at as ts, rl.points, rl.label,
           w.class_id as cls, w.class_date as cd                                 -- 181
      from public.competition_awards w
      join rl on rl.rule_key = w.award_key and rl.source = 'award'
     where w.voided_at is null
       and w.award_date between v_from and least(v_to, p_today)
       and w.student_id in (select vis.sid from vis)
       and public._competition_award_counts(w.student_id, w.class_id, w.class_date)
    union all
    select tb.referred_by_student_id, x.key, x.d, x.ts, rl.points, rl.label, null::uuid, null::date
      from public.trial_bookings tb
     cross join lateral (values
       ('referral_trial',      public.trial_first_attended_on(tb.id), null::timestamptz),
       ('referral_conversion', (tb.converted_at at time zone 'Australia/Sydney')::date, tb.converted_at)
     ) as x(key, d, ts)
      join rl on rl.rule_key = x.key and rl.source = 'referral'
     where tb.referred_by_student_id in (select vis.sid from vis)
       and tb.converted_student_id is distinct from tb.referred_by_student_id
       and x.d between v_from and least(v_to, p_today)
  )
  select coalesce((select jsonb_agg(jsonb_build_object(
                     'name', v.e ->> 'name', 'audience', v.e ->> 'audience', 'minor', v.e -> 'minor', 'photo_path', v.e -> 'photo_path',
                     'belt', v.e -> 'belt', 'degree', v.e -> 'degree',                 -- 158
                     'key', z.key, 'label', z.label, 'points', z.points, 'date', z.d)
                     -- 181: a class challenge win names the challenge (177's text for the
                     -- class on that date) and the class's start; both null for a one-off
                     || case when z.key = 'class_challenge' then jsonb_build_object(
                          'challenge_text', (select f.text from public._class_challenge_for(z.cls, coalesce(z.cd, z.d)) f),
                          'class_time', (select to_char(k.time, 'HH24:MI') from public.classes k where k.id = z.cls))
                        else '{}'::jsonb end
                     order by z.d desc, z.ts desc nulls last, z.key)
                    from (select * from ev order by ev.d desc, ev.ts desc nulls last, ev.key limit 10) z
                    join vis v on v.sid = z.sid), '[]'::jsonb),
         (select count(*) from ev where ev.d >= p_today - 6)::integer,
         (select count(*) from ev join vis v on v.sid = ev.sid
           where ev.d >= p_today - 6 and v.e ->> 'audience' = 'adult')::integer,
         (select count(*) from ev join vis v on v.sid = ev.sid                        -- 160
           where ev.d >= p_today - 6 and v.e ->> 'audience' = 'kids')::integer
    into v_feed, v_feed7, v_feed7a, v_feed7k;

  -- Top in Gi and No-Gi (adults).
  select jsonb_build_object(
           'gi',   coalesce((select jsonb_agg(x - 'sid' order by n) from (
                      select e as x, row_number() over (order by (e ->> 'gi')::numeric desc, e ->> 'name') as n
                        from jsonb_array_elements(v_all) e
                       where e ->> 'audience' = 'adult' and (e ->> 'gi')::numeric > 0) q where n <= 3), '[]'::jsonb),
           'nogi', coalesce((select jsonb_agg(x - 'sid' order by n) from (
                      select e as x, row_number() over (order by (e ->> 'nogi')::numeric desc, e ->> 'name') as n
                        from jsonb_array_elements(v_all) e
                       where e ->> 'audience' = 'adult' and (e ->> 'nogi')::numeric > 0) q where n <= 3), '[]'::jsonb))
    into v_gi;
  if v_gi -> 'gi' = '[]'::jsonb and v_gi -> 'nogi' = '[]'::jsonb then
    v_gi := null;
  end if;

  -- 174: last month's places. Read from the frozen close (_month_title_rows) of
  -- the unit's Monthly race, whatever competition c is (an event such as the
  -- Christmas Cup included). Places 1-3 are prize_rank: staff are never placed
  -- and a tie shares its place (every tied row comes through). Shown from the
  -- Sydney day the month was published, for 7 days; before the close, nothing.
  -- 'rank' carries the place (the key tv.html reads); 'place' is the same value.
  v_pf := (date_trunc('month', p_today) - interval '1 month')::date;
  v_pt := (date_trunc('month', p_today) - interval '1 day')::date;
  select x.id into v_mc
    from public.competitions x
   where x.kind = 'monthly' and x.status = 'active'
     and exists (select 1 from public.competition_divisions d where d.competition_id = x.id and d.unit_id = v_unit)
   order by x.created_at desc
   limit 1;
  select (m.published_at at time zone 'Australia/Sydney')::date into v_mpub
    from public.competition_month_closes m
   where m.competition_id = v_mc and m.period_from = v_pf and m.period_to = v_pt;
  if v_mpub is not null and p_today between v_mpub and v_mpub + 6 then
    select case when count(*) = 0 then null else jsonb_build_object('month_start', v_pf,
             'adult', coalesce(jsonb_agg(q.o order by q.place, q.nm) filter (where q.audience = 'adult'), '[]'::jsonb),
             'kids',  coalesce(jsonb_agg(q.o order by q.place, q.nm) filter (where q.audience = 'kids'),  '[]'::jsonb)) end
      into v_last
      from (select t.audience, t.place, q0.nm,                                     -- 166: hidden = Anonymous
                   jsonb_build_object('rank', t.place, 'name', q0.nm, 'minor', t.minor,
                     'photo_path', case when t.minor or t.leaderboard_hidden then null else nullif(t.photo_url, '') end,
                     'belt', case when t.leaderboard_hidden then null else t.belt end,
                     'degree', case when t.leaderboard_hidden then 0 else coalesce(t.degree, 0) end, 'points', t.points,
                     'staff', false)                                               -- 174: staff are never placed
                   || case when t.leaderboard_hidden then jsonb_build_object('anonymous', true) else '{}'::jsonb end
                   || jsonb_build_object('place', t.place) as o
              from public._month_title_rows(v_mc, v_pf) t
             cross join lateral (select case when t.leaderboard_hidden then 'Anonymous' else t.display_name end as nm) q0
             where t.unit_id = v_unit) q;
  end if;

  -- The next class today at this unit (the one on now, until it ends) and who is
  -- going. uniform / level / class_exceptions live outside the repo's migrations:
  -- read defensively, and a failure here drops only next_class.
  begin
    v_cands := public._classes_on_day(v_unit, p_today);                         -- 164: one source
    -- 158: the class window. running: start <= now < start + duration.
    -- window: start - 30 min <= now < start + 15 min; the latest start wins (every
    -- class with that start). A window class is held while a DIFFERENT running
    -- class has the other audience (Kids vs Adults; All conflicts with nobody).
    v_nowm := extract(epoch from p_now) / 60;
    select coalesce(jsonb_agg(x order by (x ->> 't')::time desc, x ->> 'aud'), '[]'::jsonb) into v_run
      from jsonb_array_elements(v_cands) x
     where extract(epoch from (x ->> 't')::time) / 60 <= v_nowm
       and extract(epoch from (x ->> 't')::time) / 60 + (x ->> 'dur')::integer > v_nowm;
    select max((x ->> 't')::time) into v_wt                                    -- 164: one source
      from jsonb_array_elements(public._classes_in_window(v_unit, p_today, p_now)) x;
    select coalesce(jsonb_agg(w order by case lower(w ->> 'aud') when 'adults' then 1 when 'kids' then 2 else 3 end,
                                          w ->> 'class_id'), '[]'::jsonb) into v_win
      from jsonb_array_elements(v_cands) w
     where (w ->> 't')::time = v_wt
       and not exists (select 1 from jsonb_array_elements(v_run) r
                        where (r ->> 't')::time <> v_wt
                          and lower(r ->> 'aud') in ('kids', 'adults') and lower(w ->> 'aud') in ('kids', 'adults')
                          and lower(r ->> 'aud') <> lower(w ->> 'aud'));
    -- 158: focus. The running class's audience wins until it ends (Kids -> kids,
    -- Adults -> adult, All or more than one -> everything); else the window
    -- classes'; else everything.
    select case when count(distinct lower(x ->> 'aud')) = 1 and min(lower(x ->> 'aud')) = 'kids'   then 'kids'
                when count(distinct lower(x ->> 'aud')) = 1 and min(lower(x ->> 'aud')) = 'adults' then 'adult' end
      into v_focus
      from jsonb_array_elements(case when jsonb_array_length(v_run) > 0 then v_run else v_win end) x;

    -- 158: who is on a class's list ($1 = its class rows), as the going list
    -- reads them, and their status: 'here' (present; or going and present today
    -- here in a class still running or ended at most 15 minutes before this one
    -- starts), else 'on_the_way'. Here first (latest arrival first), then by name;
    -- 60 at most. The counts are for the whole list.
    v_psql := $q$
      with cls as (
        select (x ->> 'class_id')::uuid as class_id, (x ->> 't')::time as t from jsonb_array_elements($1) x
      ), att as (
        select distinct on (a.student_id)
               a.student_id, a.status::text as status, a.attended_at, c.t as ct,
               a.arrived_at,                                                   -- 164
               public._tv_display_name(s.first_name::text, s.last_name::text, s.full_name::text,
                                       public._competition_minor(s.prog::text)) as name,
               public._competition_minor(s.prog::text) as minor,
               nullif(s.photo_url::text, '') as photo, s.belt::text as belt, coalesce(s.degree::integer, 0) as degree
          from public.attendance a
          join cls c on ((c.class_id is not null and a.class_id = c.class_id)
                         or (c.class_id is null and a.class_id is null and a.unit_id = $3
                             and left(a.class_time::text, 5) = to_char(c.t, 'HH24:MI')))
          join public.students s on s.id = a.student_id
         where a.class_date = $2 and a.status in ('going', 'present') and s.leaderboard_hidden is not true
         order by a.student_id, (a.status = 'present') desc, a.attended_at desc
      ), ppl as (
        select t.*,
               case when t.status = 'present' or t.arrived_at is not null then 'here'   -- 164: arrived
                    when exists (
                      select 1
                        from public.attendance a2
                        left join public.classes k2 on k2.id = a2.class_id
                       where a2.student_id = t.student_id and a2.class_date = $2 and a2.status = 'present'
                         and a2.unit_id = $3 and a2.class_time::text ~ '^\d{1,2}:\d{2}'
                         and left(a2.class_time::text, 5)::time < t.ct
                         and (extract(epoch from left(a2.class_time::text, 5)::time) / 60
                              + coalesce(k2.duration_minutes,
                                         (select (x ->> 'dur')::integer from jsonb_array_elements($5) x
                                           where x ->> 'class_id' is null
                                             and to_char((x ->> 't')::time, 'HH24:MI') = to_char(left(a2.class_time::text, 5)::time, 'HH24:MI')
                                           limit 1),
                                         60))
                             > least(extract(epoch from $4) / 60, extract(epoch from t.ct) / 60 - 15) - 0.0001
                    ) then 'here'
                    else 'on_the_way' end as st
          from att t
      )
      select jsonb_build_object(
        'here', (select count(*) from ppl where st = 'here'),
        'on_the_way', (select count(*) from ppl where st <> 'here'),
        'people', coalesce((select jsonb_agg(z.o order by z.n) from (
            select jsonb_build_object('name', p.name, 'minor', p.minor,
                     'photo_path', case when p.minor then null else p.photo end,
                     'belt', p.belt, 'degree', p.degree, 'status', p.st) as o,
                   row_number() over (order by (p.st = 'here') desc,
                                               case when p.st = 'here' then coalesce(p.arrived_at, p.attended_at) end desc nulls last,  -- 164
                                               p.name, p.student_id) as n
              from ppl p) z where z.n <= 60), '[]'::jsonb))
    $q$;

    -- 158: Up next, one block per audience of the (unheld) window classes
    for v_g in
      select lower(w ->> 'aud') as k, min(w ->> 'aud') as aud, jsonb_agg(w) as cls,
             string_agg(distinct public._tv_class_label(w ->> 'uni', w ->> 'lvl', w ->> 'typ'), ' + ') as label
        from jsonb_array_elements(v_win) w
       group by lower(w ->> 'aud')
       order by case lower(w ->> 'aud') when 'adults' then 1 when 'kids' then 2 else 3 end
    loop
      execute v_psql into v_blk using v_g.cls, p_today, v_unit, p_now, v_cands;
      v_upnext := v_upnext || jsonb_build_array(jsonb_build_object(
        'time', to_char(v_wt, 'HH24:MI'), 'label', v_g.label, 'audience', v_g.aud,
        'starts_at', to_char(v_wt, 'HH24:MI'),
        'here', v_blk -> 'here', 'on_the_way', v_blk -> 'on_the_way', 'people', v_blk -> 'people',
        -- 177: the class challenge set ahead ({text, points}), one source; null when none
        'challenge', (select jsonb_build_object('text', ch.text, 'points', ch.points)
                        from jsonb_array_elements(v_g.cls) cw
                       cross join lateral public._class_challenge_for((cw ->> 'class_id')::uuid, p_today) ch
                       where cw ->> 'class_id' is not null
                       order by cw ->> 'class_id' limit 1)));
    end loop;

    -- 164: arrivals for the classes in the window (the TV welcome), newest first;
    -- hidden members never appear; a row marked absent is not an arrival
    select coalesce(jsonb_agg(jsonb_build_object(
             'sid', s.id,
             'name', public._tv_display_name(s.first_name::text, s.last_name::text, s.full_name::text,
                                             public._competition_minor(s.prog::text)),
             'minor', public._competition_minor(s.prog::text),
             'photo_path', case when public._competition_minor(s.prog::text) then null else nullif(s.photo_url::text, '') end,
             'belt', s.belt::text, 'degree', coalesce(s.degree::integer, 0),
             'audience', w ->> 'aud', 'class_time', to_char((w ->> 't')::time, 'HH24:MI'),
             'arrived_at', a.arrived_at)
           order by a.arrived_at desc, s.id), '[]'::jsonb)
      into v_arr
      from jsonb_array_elements(public._classes_in_window(v_unit, p_today, p_now)) w
      join public.attendance a
        on a.class_date = p_today
       and ((w ->> 'class_id' is not null and a.class_id = (w ->> 'class_id')::uuid)
            or (w ->> 'class_id' is null and a.class_id is null and a.unit_id = v_unit
                and left(a.class_time::text, 5) = to_char((w ->> 't')::time, 'HH24:MI')))
      join public.students s on s.id = a.student_id
     where a.arrived_at is not null and a.status in ('going', 'present')
       and s.leaderboard_hidden is not true;

    -- 158: the class next_class describes, and its state: 'window' (a window
    -- class), 'on' (a class running, no window class), 'far' (the next class
    -- today, outside its window); none left today: next_class null.
    v_nc := null;
    if jsonb_array_length(v_win) > 0 then
      v_state := 'window'; v_nc := v_win -> 0;
    elsif jsonb_array_length(v_run) > 0 then
      v_state := 'on'; v_nc := v_run -> 0;
    else
      select x into v_nc from jsonb_array_elements(v_cands) x
       where extract(epoch from (x ->> 't')::time) / 60 > v_nowm
       order by (x ->> 't')::time, x ->> 'aud'
       limit 1;
      v_state := 'far';
    end if;
    if v_nc is not null then
      v_ncid := (v_nc ->> 'class_id')::uuid;
      v_nct := (v_nc ->> 't')::time;
      execute v_psql into v_blk using jsonb_build_array(v_nc), p_today, v_unit, p_now, v_cands;
      -- going (the pre-158 key, read by tv.html before 158): only inside the
      -- window or while the class is on, never plans made from home hours ahead
      v_going := '[]'::jsonb;
      if v_state <> 'far' then
        select coalesce(jsonb_agg(jsonb_build_object(
                 'name', public._tv_display_name(s.first_name::text, s.last_name::text, s.full_name::text,
                                                 public._competition_minor(s.prog::text)),
                 'kid', public._competition_minor(s.prog::text),      -- 156: minor (tv.html before 156 reads 'kid')
                 'minor', public._competition_minor(s.prog::text),
                 'photo_path', case when public._competition_minor(s.prog::text) then null
                                    else nullif(s.photo_url::text, '') end,
                 'belt', s.belt::text, 'degree', coalesce(s.degree::integer, 0),
                 'here', a.status = 'present')
               order by a.attended_at desc, s.id), '[]'::jsonb)
          into v_going
          from public.attendance a
          join public.students s on s.id = a.student_id
         where a.class_date = p_today
           and a.status in ('going', 'present')
           and s.leaderboard_hidden is not true
           and ((v_ncid is not null and a.class_id = v_ncid)
                or (v_ncid is null and a.class_id is null and a.unit_id = v_unit
                    and left(a.class_time::text, 5) = to_char(v_nct, 'HH24:MI')));
      end if;
      v_next := jsonb_build_object(
        'time', to_char(v_nct, 'HH24:MI'), 'duration', (v_nc ->> 'dur')::integer,
        'label', public._tv_class_label(v_nc ->> 'uni', v_nc ->> 'lvl', v_nc ->> 'typ'),
        'uniform', coalesce(v_nc ->> 'uni', case when v_nc ->> 'typ' in ('gi', 'alev', 'beg', 'adv', 'jun', 'mini') then 'Gi'
                                                 else 'No-Gi' end),
        'audience', v_nc ->> 'aud',
        'going', v_going,
        'state', v_state,                                                        -- 158
        'opens_at', to_char(v_nct - interval '30 minutes', 'HH24:MI'),           -- 158
        'here', v_blk -> 'here', 'on_the_way', v_blk -> 'on_the_way');           -- 158
    end if;
  exception when others then
    raise warning '155 tv next_class skipped: % (%)', sqlerrm, sqlstate;
    v_next := null;
    v_focus := null;
    v_upnext := '[]'::jsonb;                                                     -- 158
    v_arr := '[]'::jsonb;                                                        -- 164
  end;

  -- 161: the Cup that ended here: provisional until an owner publishes it, then
  -- its champions until results_until (default the last day of the month after
  -- ends_on) or until another event starts here. Kids and adults apart.
  select x.* into v_cupc
    from public.competitions x
   where x.kind = 'event' and x.status <> 'draft' and x.ends_on < p_today
     and exists (select 1 from public.competition_divisions d where d.competition_id = x.id and d.unit_id = v_unit)
     and (x.published_at is null
          or p_today <= coalesce(x.results_until, (date_trunc('month', x.ends_on) + interval '2 months' - interval '1 day')::date))
     and not exists (select 1 from public.competitions y
                      where y.kind = 'event' and y.status <> 'draft' and y.id <> x.id
                        and y.starts_on > x.ends_on and y.starts_on <= p_today
                        and exists (select 1 from public.competition_divisions d2 where d2.competition_id = y.id and d2.unit_id = v_unit))
   order by x.ends_on desc, x.created_at desc
   limit 1;
  if v_cupc.id is not null then
    if v_cupc.published_at is not null then
      select jsonb_build_object(
               'name', v_cupc.name, 'phase', 'published', 'ends_on', v_cupc.ends_on,
               'results_until', coalesce(v_cupc.results_until, (date_trunc('month', v_cupc.ends_on) + interval '2 months' - interval '1 day')::date),
               'adult', jsonb_build_object('numbers', coalesce((array_agg(q.nums) filter (where q.aud = 'adult'))[1], '{}'::jsonb),
                                           'champions', coalesce((array_agg(q.champs) filter (where q.aud = 'adult'))[1], '[]'::jsonb)),
               'kids',  jsonb_build_object('numbers', coalesce((array_agg(q.nums) filter (where q.aud = 'kids'))[1], '{}'::jsonb),
                                           'champions', coalesce((array_agg(q.champs) filter (where q.aud = 'kids'))[1], '[]'::jsonb)))
        into v_cup
        from (select cr.payload ->> 'audience' as aud,
                     jsonb_build_object('classes', coalesce(sum((cr.payload ->> 'classes_count')::integer), 0),
                                        'members', count(*) filter (where cr.points > 0),
                                        'points', coalesce(sum(cr.points), 0),
                                        -- 163: check ins are bonus points too (0 in a snapshot made before 163)
                                        'bonus', coalesce(sum((cr.payload ->> 'award_points')::numeric + (cr.payload ->> 'referral_points')::numeric
                                                              + coalesce((cr.payload ->> 'checkin_points')::numeric, 0)), 0)) as nums,
                     coalesce(jsonb_agg(jsonb_build_object(
                       'place', cr.prize_rank,
                       'anonymous', coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false),
                       'name', case when coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false) then 'Anonymous' else cr.payload ->> 'display_name' end,
                       'minor', coalesce((cr.payload ->> 'minor')::boolean, false),
                       'photo_path', case when coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false)
                                            or coalesce((cr.payload ->> 'minor')::boolean, false)
                                            or cr.payload ->> 'audience' = 'kids' then null
                                          else nullif(cr.payload ->> 'photo_url', '') end,
                       'belt', case when coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false) then null else cr.payload ->> 'belt' end,
                       'degree', case when coalesce((cr.payload ->> 'leaderboard_hidden')::boolean, false) then null else (cr.payload ->> 'degree')::integer end,
                       'points', cr.points)
                       order by cr.prize_rank, cr.rank, cr.payload ->> 'display_name')
                       filter (where cr.points > 0 and cr.prize_rank is not null and cr.prize_rank <= coalesce((cr.payload ->> 'places')::integer, 0)), '[]'::jsonb) as champs
                from public.competition_results cr
               where cr.competition_id = v_cupc.id and cr.period_from = v_cupc.starts_on and cr.period_to = v_cupc.ends_on
                 and (cr.payload ->> 'unit_id')::uuid = v_unit
               group by cr.payload ->> 'audience') q;
    else
      select jsonb_build_object(
               'name', v_cupc.name, 'phase', 'provisional', 'ends_on', v_cupc.ends_on, 'results_until', null,
               'adult', jsonb_build_object('numbers', coalesce((array_agg(q.nums) filter (where q.aud = 'adult'))[1], '{}'::jsonb), 'champions', '[]'::jsonb),
               'kids',  jsonb_build_object('numbers', coalesce((array_agg(q.nums) filter (where q.aud = 'kids'))[1], '{}'::jsonb), 'champions', '[]'::jsonb))
        into v_cup
        from (select s.audience as aud,
                     jsonb_build_object('classes', coalesce(sum(s.classes_count), 0),
                                        'members', count(*) filter (where s.points > 0),
                                        'points', coalesce(sum(s.points), 0),
                                        'bonus', coalesce(sum(s.award_points + s.referral_points + s.checkin_points), 0)) as nums   -- 163
                from public._competition_scores(v_cupc.id, v_cupc.starts_on, v_cupc.ends_on) s
               where s.unit_id = v_unit
               group by s.audience) q;
    end if;
    -- its screens, one audience each, following the focus
    foreach v_aud in array array['adult', 'kids'] loop
      continue when (v_focus = 'kids' and v_aud <> 'kids') or (v_focus = 'adult' and v_aud <> 'adult');
      continue when coalesce((v_cup -> v_aud -> 'numbers' ->> 'members')::integer, 0) = 0;
      if v_cup ->> 'phase' = 'published' and jsonb_array_length(v_cup -> v_aud -> 'champions') > 0 then
        v_cupscr := v_cupscr || ('cup_champions_' || v_aud)::text; v_cupw := v_cupw || 1.2;
      end if;
      v_cupscr := v_cupscr || ('cup_over_' || v_aud)::text; v_cupw := v_cupw || 1.2;
    end loop;
  end if;

  -- 189: this week's curriculum. The unit's cycle week (_cycle_week, the app's
  -- cycleWeekForDate) -> its programme_weeks row by unit_id and week_index only
  -- (legacy rows with week_start set count too); ties: week_start nulls first,
  -- created_at, id. Topics are stand_up / ground items ({t, video} or plain
  -- text), blanks dropped. Audience from programs: Kids -> kids; Fundamentals,
  -- Mixed or Advanced -> adult; no tags -> both. Null for an audience when there
  -- is no anchor, no row, the week is not for it, or it has no theme and no topics.
  -- Never breaks the payload: on any error the block stays null.
  begin
    v_cw := public._cycle_week(v_unit, p_today);
    if v_cw is not null then
      select u.cycle_anchor_date as anchor, greatest(1, coalesce(nullif(u.cycle_length_weeks, 0), 18)) as len
        into v_cwu from public.units u where u.id = v_unit;
      select pw.theme, coalesce(pw.programs, '{}'::text[]) as programs,
             (select coalesce(jsonb_agg(q.t order by q.o), '[]'::jsonb)
                from (select btrim(coalesce(e.x ->> 't', e.x #>> '{}')) as t, e.o
                        from jsonb_array_elements(case when jsonb_typeof(pw.stand_up) = 'array' then pw.stand_up else '[]'::jsonb end)
                             with ordinality e(x, o)) q
               where coalesce(q.t, '') <> '') as stand_up,
             (select coalesce(jsonb_agg(q.t order by q.o), '[]'::jsonb)
                from (select btrim(coalesce(e.x ->> 't', e.x #>> '{}')) as t, e.o
                        from jsonb_array_elements(case when jsonb_typeof(pw.ground) = 'array' then pw.ground else '[]'::jsonb end)
                             with ordinality e(x, o)) q
               where coalesce(q.t, '') <> '') as ground
        into v_cwr
        from public.programme_weeks pw
       where pw.unit_id = v_unit and pw.week_index = v_cw
       order by pw.week_start nulls first, pw.created_at, pw.id
       limit 1;
      if found and (nullif(btrim(coalesce(v_cwr.theme, '')), '') is not null
                    or jsonb_array_length(v_cwr.stand_up) > 0 or jsonb_array_length(v_cwr.ground) > 0) then
        v_cws := v_cwu.anchor + 7 * floor((p_today - v_cwu.anchor) / 7.0)::integer;
        v_cwb := jsonb_build_object('week', v_cw, 'of', v_cwu.len,
                   'theme', nullif(btrim(coalesce(v_cwr.theme, '')), ''),
                   'stand_up', v_cwr.stand_up, 'ground', v_cwr.ground,
                   'starts_on', v_cws, 'ends_on', v_cws + 6);
        v_curr := jsonb_build_object(
          'adult', case when cardinality(v_cwr.programs) = 0
                          or v_cwr.programs && array['Fundamentals', 'Mixed', 'Advanced']::text[] then v_cwb end,
          'kids',  case when cardinality(v_cwr.programs) = 0 or 'Kids' = any (v_cwr.programs) then v_cwb end);
      end if;
    end if;
  exception when others then
    v_curr := jsonb_build_object('adult', null, 'kids', null);
    raise warning '189 tv curriculum skipped: % (%)', sqlerrm, sqlstate;
  end;

  -- Playlist: 90 seconds, by importance. The races always; then last month's
  -- winners, the chases, how to score (live only), latest points (if any in the
  -- last 7 days), the battle (both units on the board, someone trained), gi /
  -- no-gi (if any).
  -- 157: a Kids class on now shows only the kids screens (race, chase, how to
  -- score, the kids battle); an Adults class only the adult screens (race,
  -- chase, how to score, adult latest points, the adult battle, gi / no-gi). The
  -- battle only on a screen with show_battle. The seconds always sum to 90.
  -- 158: the battle only when both units have a base (members to divide by)
  v_bat_a := v_show_bat and jsonb_array_length(coalesce(v_battle -> 'adult', '[]'::jsonb)) >= 2
             and not exists (select 1 from jsonb_array_elements(v_battle -> 'adult') x where coalesce((x ->> 'base')::integer, 0) <= 0);
  v_bat_k := v_show_bat and jsonb_array_length(coalesce(v_battle -> 'kids', '[]'::jsonb)) >= 2
             and not exists (select 1 from jsonb_array_elements(v_battle -> 'kids') x where coalesce((x ->> 'base')::integer, 0) <= 0);
  if v_focus = 'kids' then
    v_screens := array['race_kids'];
    v_weights := array[1.5];
    if v_chase -> 'kids' <> 'null'::jsonb then v_screens := v_screens || 'chase_kids'::text; v_weights := v_weights || 1.0; end if;
    if v_curr -> 'kids' <> 'null'::jsonb then v_screens := v_screens || 'curriculum_week_kids'::text; v_weights := v_weights || 1.0; end if;   -- 189
    if v_phase = 'live' and jsonb_array_length(v_rules) > 0 then v_screens := v_screens || 'rules'::text; v_weights := v_weights || 1.0; end if;
    if v_bat_k then v_screens := v_screens || 'battle_kids'::text; v_weights := v_weights || 1.0; end if;
  elsif v_focus = 'adult' then
    v_screens := array['race_adults'];
    v_weights := array[1.5];
    if v_chase -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'chase_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_curr -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'curriculum_week_adults'::text; v_weights := v_weights || 1.0; end if; -- 189
    if v_phase = 'live' and jsonb_array_length(v_rules) > 0 then v_screens := v_screens || 'rules'::text; v_weights := v_weights || 1.0; end if;
    if v_feed7a > 0 then v_screens := v_screens || 'feed_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_bat_a then v_screens := v_screens || 'battle_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_gi is not null then v_screens := v_screens || 'gi_nogi'::text; v_weights := v_weights || 1.0; end if;
  else
    v_screens := array['race_adults', 'race_kids'];
    v_weights := array[1.5, 1.5];
    -- 160: one audience per screen (kids and adults never share one)
    if jsonb_array_length(coalesce(v_last -> 'adult', '[]'::jsonb)) > 0 then v_screens := v_screens || 'last_results_adult'::text; v_weights := v_weights || 1.2; end if;
    if jsonb_array_length(coalesce(v_last -> 'kids', '[]'::jsonb)) > 0 then v_screens := v_screens || 'last_results_kids'::text; v_weights := v_weights || 1.2; end if;
    if v_chase -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'chase_adults'::text; v_weights := v_weights || 1.0; end if;
    if v_curr -> 'adult' <> 'null'::jsonb then v_screens := v_screens || 'curriculum_week_adults'::text; v_weights := v_weights || 1.0; end if; -- 189
    if v_chase -> 'kids'  <> 'null'::jsonb then v_screens := v_screens || 'chase_kids'::text;   v_weights := v_weights || 1.0; end if;
    if v_curr -> 'kids' <> 'null'::jsonb then v_screens := v_screens || 'curriculum_week_kids'::text; v_weights := v_weights || 1.0; end if;   -- 189
    if v_phase = 'live' and jsonb_array_length(v_rules) > 0 then v_screens := v_screens || 'rules'::text; v_weights := v_weights || 1.0; end if;
    if v_feed7a > 0 then v_screens := v_screens || 'feed_adults'::text; v_weights := v_weights || 1.0; end if;      -- 160
    if v_feed7k > 0 then v_screens := v_screens || 'feed_kids'::text; v_weights := v_weights || 1.0; end if;        -- 160
    if v_bat_a then v_screens := v_screens || 'battle_adults'::text; v_weights := v_weights || 1.0; end if;         -- 160
    if v_bat_k then v_screens := v_screens || 'battle_kids'::text; v_weights := v_weights || 1.0; end if;           -- 160
    if v_gi is not null then v_screens := v_screens || 'gi_nogi'::text; v_weights := v_weights || 1.0; end if;
  end if;

  -- 161: the Cup's screens right after the races
  if array_length(v_cupscr, 1) > 0 then
    v_nr := (select count(*) from unnest(v_screens) x where x like 'race\_%');
    v_screens := v_screens[1:v_nr] || v_cupscr || v_screens[v_nr + 1:];
    v_weights := v_weights[1:v_nr] || v_cupw || v_weights[v_nr + 1:];
  end if;

  -- 199: Challenge Day screens right after the races and the Cup (focus: kids -> the
  -- kids card only, adult -> everything but it). None: nothing changes.
  v_chal := public._tv_challenge(v_unit, p_today);
  if v_chal is not null then
    v_chs := array(select x from jsonb_array_elements_text(v_chal -> 'screens') with ordinality t(x, o)
                    where not ((coalesce(v_focus, '') = 'kids' and x not like '%\_kids') or (coalesce(v_focus, '') = 'adult' and x like '%\_kids'))
                    order by o);
    if coalesce(array_length(v_chs, 1), 0) > 0 then
      v_nr := (select count(*) from unnest(v_screens) x where x like 'race\_%' or x like 'cup\_%');
      v_screens := v_screens[1:v_nr] || v_chs || v_screens[v_nr + 1:];
      v_weights := v_weights[1:v_nr] || array(select 1.2::numeric from unnest(v_chs)) || v_weights[v_nr + 1:];
    else
      v_chal := null;
    end if;
  end if;

  -- 158: Up next first, one screen per block (weight 1.2)
  if jsonb_array_length(v_upnext) > 0 then
    v_screens := array(select 'up_next_' || case lower(b ->> 'audience') when 'kids' then 'kids' when 'all' then 'all' else 'adult' end
                         from jsonb_array_elements(v_upnext) with ordinality u(b, o) order by o) || v_screens;
    v_weights := array(select 1.2::numeric from jsonb_array_elements(v_upnext)) || v_weights;
  end if;

  select sum(w) into v_sum from unnest(v_weights) w;
  v_secs := array(select floor(90 * w / v_sum)::integer from unnest(v_weights) w);
  v_left := 90 - (select sum(s) from unnest(v_secs) s);
  i := 1;
  while v_left > 0 loop
    v_secs[i] := v_secs[i] + 1;
    v_left := v_left - 1;
    i := i % array_length(v_secs, 1) + 1;
  end loop;
  select jsonb_agg(jsonb_build_object('screen', v_screens[n], 'seconds', v_secs[n]) order by n)
    into v_play from generate_subscripts(v_screens, 1) n;

  return jsonb_build_object(
    'generated_at', now(),
    'today', p_today,
    'unit', jsonb_build_object('name', v_unit_nm),
    'theme', nullif(c.theme ->> 'style', ''),
    'competition', jsonb_build_object('name', c.name, 'kind', c.kind, 'starts_on', c.starts_on,
                     'ends_on', c.ends_on, 'finale_on', c.finale_on, 'places', v_places,
                     'prizes', case when v_places > 0 then c.prizes else '[]'::jsonb end,
                     'phase', v_phase, 'period_from', v_from, 'period_to', v_to),
    'boards', v_boards,
    'chase', v_chase,
    'battle', v_battle,
    'rules', v_rules,
    'feed', v_feed,
    'gi_nogi', v_gi,
    'last_results', v_last,
    'next_class', v_next,
    'up_next', v_upnext,                                                         -- 158
    'cup', v_cup,                                                                -- 161
    'arrivals', v_arr,                                                           -- 164
    'curriculum', v_curr,                                                        -- 189
    'playlist', v_play)
    || case when v_chal is null then '{}'::jsonb else jsonb_build_object('challenge', v_chal) end;   -- 199
end;
$function$
;

-- ---------------------------------------------------------------------------
-- Postflight
-- ---------------------------------------------------------------------------
do $$
declare r record; v_md5 text;
begin
  v_md5 := md5((select prosrc from pg_proc where oid = to_regprocedure('public.toggle_oss(text, uuid)')));
  if v_md5 <> 'afea2ac878d4708979706753f078c7d2' then raise exception '199 postflight: toggle_oss md5 %', v_md5; end if;
  v_md5 := md5((select prosrc from pg_proc where oid = to_regprocedure('public._tv_payload(uuid, date, time)')));
  if v_md5 <> 'f4a69fba1572df9e378624d8d2fd6312' then raise exception '199 postflight: _tv_payload md5 %', v_md5; end if;
  for r in select a.oid, a.proowner, a.acl, a.prosecdef, a.provolatile, a.cfg,
                  p.proowner as o2, p.proacl::text as acl2, p.prosecdef as s2, p.provolatile as v2, p.proconfig::text as c2
             from acl199 a join pg_proc p on p.oid = a.oid loop
    if (r.proowner, r.acl, r.prosecdef, r.provolatile, r.cfg) is distinct from (r.o2, r.acl2, r.s2, r.v2, r.c2) then
      raise exception '199 postflight: owner / grants / attributes changed on %', r.oid::regprocedure;
    end if;
  end loop;
  if (select count(*) from acl199) <> 2 then raise exception '199 postflight: function oids changed'; end if;
  if has_function_privilege('anon', 'public.fight_record(uuid)', 'execute')
     or has_function_privilege('authenticated', 'public._tv_challenge(uuid, date)', 'execute')
     or has_table_privilege('authenticated', 'public.member_fights', 'select') then
    raise exception '199 postflight: grants wrong';
  end if;
end $$;

commit;
