-- 198_events_staff_photos
-- Events lot 1 (database part).
--   A. Events written by any staff (product decision, 2 Dec 2026: all staff create and
--      edit any event, as the 30 Nov Challenge Day decision). The ONLY owner gate on
--      events writes is the policy events_write (02_rls.sql:221; no trigger or RPC
--      writes events for staff: set_event_participation is the member RPC and is not
--      touched). It is widened from is_admin() to is_staff() or is_admin().
--      events_select is NOT changed. events_challenge_deadlines_chk and
--      trg_events_challenge_competing_lock (191) are NOT changed.
--   B. Event photos: events.cover_path, public.event_photos (60 per event), and the
--      private storage bucket event-photos with its storage.objects policies (the
--      avatars pattern from 11_phase5.sql / 20_phase8_photo_rls.sql: one policy per
--      command, to authenticated, bucket_id first).
--
-- Additive except the events_write replacement. Nothing is deleted.
-- Run as ONE transaction. Re-runnable: the preflight accepts 02's events_write or 198's.
-- Verify: 198_events_staff_photos_verify.sql. Undo: 198_events_staff_photos_rollback.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight
-- ---------------------------------------------------------------------------
do $$
declare
  r record;
  v_n int;
begin
  if to_regprocedure('public.challenge_announce(uuid)') is null then
    raise exception '198 preflight: apply 197 first';
  end if;
  if to_regprocedure('public.is_staff()') is null or to_regprocedure('public.is_admin()') is null
     or to_regprocedure('public.current_status()') is null then
    raise exception '198 preflight: is_staff / is_admin / current_status missing';
  end if;
  if to_regclass('storage.buckets') is null or to_regclass('storage.objects') is null then
    raise exception '198 preflight: storage schema missing';
  end if;

  -- events: exactly two policies, events_select and events_write
  select count(*) into v_n from pg_policy where polrelid = 'public.events'::regclass;
  if v_n <> 2 or not exists (select 1 from pg_policy where polrelid = 'public.events'::regclass and polname = 'events_select') then
    raise exception '198 preflight: public.events policies are not {events_select, events_write} (found %)', v_n;
  end if;

  -- the live events_write text (02_rls.sql:221), or 198's on a re-run
  select p.polcmd::text as cmd,
         pg_get_expr(p.polqual, p.polrelid) as qual,
         pg_get_expr(p.polwithcheck, p.polrelid) as chk,
         array(select rolname::text from pg_roles where oid = any(p.polroles) order by 1) as roles,
         p.polpermissive as perm
    into r
    from pg_policy p where p.polrelid = 'public.events'::regclass and p.polname = 'events_write';
  if r.cmd is null then raise exception '198 preflight: events_write not found'; end if;
  if not (r.cmd = '*' and r.roles = array['authenticated'] and r.perm
          and ((r.qual = 'is_admin()' and r.chk = 'is_admin()')
               or (r.qual = '(is_staff() OR is_admin())' and r.chk = '(is_staff() OR is_admin())'))) then
    raise exception '198 preflight: events_write is % / % / % / % (expected ALL to authenticated, is_admin() / is_admin())',
      r.cmd, r.roles, r.qual, r.chk;
  end if;

  -- the events Challenge Day guards are there (and stay as they are)
  if not exists (select 1 from pg_constraint where conrelid = 'public.events'::regclass and conname = 'events_challenge_deadlines_chk')
     or not exists (select 1 from pg_trigger where tgrelid = 'public.events'::regclass and tgname = 'trg_events_challenge_competing_lock') then
    raise exception '198 preflight: the 191 Challenge Day guards on events are missing';
  end if;

  -- bucket: absent, or exactly 198's
  if exists (select 1 from storage.buckets where id = 'event-photos'
              and not (public = false and file_size_limit = 1048576
                       and allowed_mime_types = array['image/jpeg','image/webp']::text[])) then
    raise exception '198 preflight: a bucket event-photos exists with other settings';
  end if;
  -- no foreign storage policy names in the way
  if exists (select 1 from pg_policy where polrelid = 'storage.objects'::regclass
              and polname in ('event_photos_read','event_photos_insert','event_photos_delete')
              and position('event-photos' in coalesce(pg_get_expr(polqual, polrelid), '') || coalesce(pg_get_expr(polwithcheck, polrelid), '')) = 0) then
    raise exception '198 preflight: storage.objects has event_photos_* policies for another bucket';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1. events: any staff writes (SELECT unchanged)
-- ---------------------------------------------------------------------------
drop policy events_write on public.events;
create policy events_write on public.events
  for all to authenticated
  using (public.is_staff() or public.is_admin())
  with check (public.is_staff() or public.is_admin());

-- ---------------------------------------------------------------------------
-- 2. events.cover_path
-- ---------------------------------------------------------------------------
alter table public.events add column if not exists cover_path text;
comment on column public.events.cover_path is
  'Cover image: path in the private bucket event-photos (<event_id>/cover/<uuid>.webp). Null = no cover (198).';

-- ---------------------------------------------------------------------------
-- 3. event_photos
-- ---------------------------------------------------------------------------
create table if not exists public.event_photos (
  id          uuid primary key default gen_random_uuid(),
  event_id    uuid not null references public.events(id) on delete cascade,
  path        text not null,
  thumb_path  text not null,
  width       integer,
  height      integer,
  created_by  uuid default auth.uid(),
  created_at  timestamptz not null default now(),
  constraint event_photos_path_chk check (
    path like event_id::text || '/%' and thumb_path like event_id::text || '/thumb/%')
);
create index if not exists event_photos_event_idx on public.event_photos (event_id, created_at);

alter table public.event_photos enable row level security;
drop policy if exists event_photos_select on public.event_photos;
create policy event_photos_select on public.event_photos
  for select to authenticated using ((select public.current_status()) = 'approved');
drop policy if exists event_photos_insert on public.event_photos;
create policy event_photos_insert on public.event_photos
  for insert to authenticated with check (public.is_staff() or public.is_admin());
drop policy if exists event_photos_delete on public.event_photos;
create policy event_photos_delete on public.event_photos
  for delete to authenticated using (public.is_staff() or public.is_admin());

revoke all on public.event_photos from public, anon, authenticated;
grant select, insert, delete on public.event_photos to authenticated;
grant all on public.event_photos to service_role;

-- 60 per event. Serialised per event, like the 191 challenge guards.
create or replace function public._event_photos_cap()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtext('event_photos:' || new.event_id::text));
  if (select count(*) from public.event_photos where event_id = new.event_id) >= 60 then
    raise exception 'An event can have up to 60 photos' using errcode = 'check_violation';
  end if;
  return new;
end $$;
revoke execute on function public._event_photos_cap() from public, anon, authenticated;

drop trigger if exists trg_event_photos_cap on public.event_photos;
create trigger trg_event_photos_cap
  before insert on public.event_photos
  for each row execute function public._event_photos_cap();

-- ---------------------------------------------------------------------------
-- 4. Storage: private bucket event-photos, 1 MB, JPEG / WebP
-- ---------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('event-photos', 'event-photos', false, 1048576, array['image/jpeg','image/webp'])
on conflict (id) do nothing;

drop policy if exists event_photos_read on storage.objects;
create policy event_photos_read on storage.objects
  for select to authenticated
  using (bucket_id = 'event-photos' and (select public.current_status()) = 'approved');
drop policy if exists event_photos_insert on storage.objects;
create policy event_photos_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'event-photos' and (public.is_staff() or public.is_admin()));
drop policy if exists event_photos_delete on storage.objects;
create policy event_photos_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'event-photos' and (public.is_staff() or public.is_admin()));

-- ---------------------------------------------------------------------------
-- 5. Postflight
-- ---------------------------------------------------------------------------
do $$
begin
  if (select pg_get_expr(polqual, polrelid) || ' | ' || pg_get_expr(polwithcheck, polrelid)
        from pg_policy where polrelid = 'public.events'::regclass and polname = 'events_write')
     is distinct from '(is_staff() OR is_admin()) | (is_staff() OR is_admin())' then
    raise exception '198 postflight: events_write not widened';
  end if;
  if (select pg_get_expr(polqual, polrelid) from pg_policy where polrelid = 'public.events'::regclass and polname = 'events_select')
     is distinct from '(is_admin() OR (current_unit() = ANY (unit_ids)))' then
    raise exception '198 postflight: events_select changed';
  end if;
  if has_table_privilege('anon', 'public.event_photos', 'select')
     or has_table_privilege('authenticated', 'public.event_photos', 'update')
     or not has_table_privilege('authenticated', 'public.event_photos', 'insert') then
    raise exception '198 postflight: event_photos grants wrong';
  end if;
  if (select count(*) from pg_policy where polrelid = 'storage.objects'::regclass
        and polname in ('event_photos_read','event_photos_insert','event_photos_delete')) <> 3 then
    raise exception '198 postflight: storage policies missing';
  end if;
  if not exists (select 1 from storage.buckets where id = 'event-photos' and public = false) then
    raise exception '198 postflight: bucket missing';
  end if;
end $$;

commit;
