-- 198_events_staff_photos_rollback.sql
-- Undo 198. ORDER: first ship an app build without covers, galleries and staff event
-- writes (v664), then run this.
--   * events_write goes back to the exact 02_rls.sql text: is_admin() / is_admin().
--   * The storage policies, event_photos (its rows: photo RECORDS, not files),
--     events.cover_path and the cap trigger are dropped.
--   * The bucket event-photos is removed ONLY when it holds no file. Otherwise it is
--     kept (a NOTICE says how many files), the policies are still dropped, so only
--     service_role reaches those files until they are cleaned up in the dashboard.

begin;

drop policy events_write on public.events;
create policy events_write on public.events
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists event_photos_read   on storage.objects;
drop policy if exists event_photos_insert on storage.objects;
drop policy if exists event_photos_delete on storage.objects;

drop table if exists public.event_photos;
drop function if exists public._event_photos_cap();
alter table public.events drop column if exists cover_path;

do $$
declare v_n bigint;
begin
  select count(*) into v_n from storage.objects where bucket_id = 'event-photos';
  if v_n = 0 then
    delete from storage.buckets where id = 'event-photos';
    raise notice '198 rollback: bucket event-photos removed (it was empty)';
  else
    raise notice '198 rollback: bucket event-photos KEPT, it holds % file(s)', v_n;
  end if;
end $$;

commit;
