-- ============================================================================
-- 188 ROLLBACK — cleanup_orphan_going back to 64's exact body
-- ============================================================================
-- Restores the same-day 90-minute rule: md5(prosrc) = cd6bad1ad543802e795225c6c562da24
-- (64's text, which is the body that was live before 188).
-- Preflight: refuses unless the live body is the 188 text
--   (md5 4ed8c989bb0e404527f626812ebd639a), or is already 64's (then a no-op).
-- Owner, ACL, security, volatility, search_path and signature are unchanged
-- (create or replace, no grant / revoke) and checked after.
-- Rows already flipped to 'absent' are not touched in either direction.
-- ============================================================================

begin;

do $$
declare v text;
begin
  v := md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure('public.cleanup_orphan_going(uuid)')), ''));
  if v = 'cd6bad1ad543802e795225c6c562da24' then
    raise notice '188 rollback preflight: cleanup_orphan_going is already 64''s text; re-applying it changes nothing';
  elsif v <> '4ed8c989bb0e404527f626812ebd639a' then
    raise exception '188 rollback preflight: cleanup_orphan_going(uuid) body md5 is %, neither 188 (4ed8c989...) nor 64 (cd6bad1a...); stop and compare', v;
  end if;
end $$;

create temp table acl188r on commit drop as
  select p.proowner, p.proacl::text as acl, p.prosecdef, p.provolatile, p.proconfig::text as cfg,
         p.prolang, p.proisstrict, p.proleakproof, p.proparallel, p.proretset,
         pg_get_function_result(p.oid) as res, pg_get_function_identity_arguments(p.oid) as args
    from pg_proc p where p.oid = to_regprocedure('public.cleanup_orphan_going(uuid)');

create or replace function public.cleanup_orphan_going(p_user_id uuid)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count int;
  v_today date := (now() at time zone 'Australia/Sydney')::date;
  v_now_time time := (now() at time zone 'Australia/Sydney')::time;
begin
  with stu as (
    select id from public.students where user_id = p_user_id
  )
  update public.attendance a
  set status = 'absent'
  where a.status = 'going'
    and a.student_id in (select id from stu)
    and (
      a.class_date < v_today
      or (
        a.class_date = v_today
        and (a.class_time::time + interval '90 minutes') < v_now_time
      )
    );
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

do $$
declare v text;
begin
  v := md5((select prosrc from pg_proc where oid = to_regprocedure('public.cleanup_orphan_going(uuid)')));
  if v <> 'cd6bad1ad543802e795225c6c562da24' then
    raise exception '188 rollback: cleanup_orphan_going body md5 is %, not 64''s text', v;
  end if;
  if (select count(*) from acl188r) <> 1 or not exists (
      select 1 from pg_proc p, acl188r a
       where p.oid = to_regprocedure('public.cleanup_orphan_going(uuid)')
         and p.proowner = a.proowner and p.proacl::text is not distinct from a.acl
         and p.prosecdef = a.prosecdef and p.provolatile = a.provolatile
         and p.proconfig::text is not distinct from a.cfg
         and p.prolang = a.prolang and p.proisstrict = a.proisstrict
         and p.proleakproof = a.proleakproof and p.proparallel = a.proparallel
         and p.proretset = a.proretset
         and pg_get_function_result(p.oid) = a.res
         and pg_get_function_identity_arguments(p.oid) = a.args) then
    raise exception '188 rollback: owner, grants, security, volatility, search_path, language or signature of cleanup_orphan_going changed';
  end if;
  raise notice '188 rollback: cleanup_orphan_going body md5 now %; owner / ACL / security / volatility / search_path / signature unchanged', v;
end $$;

commit;
