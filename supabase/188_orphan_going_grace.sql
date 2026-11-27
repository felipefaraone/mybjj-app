-- ============================================================================
-- 188 — cleanup_orphan_going: keep 'going' for 4 full days after the class
-- ============================================================================
--
-- WHY (John, head instructor, Nov 2026)
-- public.cleanup_orphan_going(p_user_id) (64) runs on every login / hydrate
-- (index.html, fire-and-forget) and flipped the caller's own 'going' rows to
-- 'absent' 90 minutes after the class started. Attendance is transcribed from
-- the paper cards later: the next morning in Neutral Bay, up to 3 days later in
-- Camperdown. A member who trained and opened the app that evening was already
-- 'absent'; "All present" only marks 'going' rows, so they stayed absent, and
-- since 186 members cannot undo it. Real cases this week (John, Spiro, several
-- on Monday).
--
-- WHAT (the ONLY change to the body is the date condition)
--   before: a.class_date < v_today
--           or (a.class_date = v_today and (a.class_time::time + interval '90 minutes') < v_now_time)
--   after:  a.class_date < v_today - 4
--   v_today is the Sydney date, as before. A 'going' row stays 'going' on the
--   class day and the 4 full days after it; it flips on the 5th day. The
--   same-day time branch is gone, and v_now_time with it (nothing else used it).
--   Signature, return type, language, SECURITY DEFINER, volatility, search_path,
--   owner and ACL unchanged (create or replace keeps owner and grants; the
--   post-check below proves it). No grant / revoke here.
--   64's one-shot cleanup UPDATE is not repeated. No other object is touched.
--
-- Preflight: refuses to run unless the live body is 64's text,
--   md5(prosrc) = cd6bad1ad543802e795225c6c562da24,
--   or is already this 188 text (re-running it is then a no-op).
-- After: body md5 = 4ed8c989bb0e404527f626812ebd639a, everything else unchanged.
--
-- Rollback: 188_orphan_going_grace_rollback.sql (re-applies 64's exact body).
-- Checks:   188_orphan_going_grace_verify.sql.
--
-- Stale after this: the comment in index.html near the cleanup_orphan_going
-- call ("past their class end time"). Not edited here.
-- ============================================================================

begin;

do $$
declare v text;
begin
  v := md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure('public.cleanup_orphan_going(uuid)')), ''));
  if v = '4ed8c989bb0e404527f626812ebd639a' then
    raise notice '188 preflight: cleanup_orphan_going is already the 188 text; re-applying it changes nothing';
  elsif v <> 'cd6bad1ad543802e795225c6c562da24' then
    raise exception '188 preflight: cleanup_orphan_going(uuid) body md5 is %, not 64''s cd6bad1ad543802e795225c6c562da24; stop and compare', v;
  end if;
end $$;

create temp table acl188 on commit drop as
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
begin
  with stu as (
    select id from public.students where user_id = p_user_id
  )
  update public.attendance a
  set status = 'absent'
  where a.status = 'going'
    and a.student_id in (select id from stu)
    and a.class_date < v_today - 4;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

do $$
declare v text;
begin
  v := md5((select prosrc from pg_proc where oid = to_regprocedure('public.cleanup_orphan_going(uuid)')));
  if v <> '4ed8c989bb0e404527f626812ebd639a' then
    raise exception '188: cleanup_orphan_going body md5 is %, not the expected 188 text', v;
  end if;
  if (select count(*) from acl188) <> 1 or not exists (
      select 1 from pg_proc p, acl188 a
       where p.oid = to_regprocedure('public.cleanup_orphan_going(uuid)')
         and p.proowner = a.proowner and p.proacl::text is not distinct from a.acl
         and p.prosecdef = a.prosecdef and p.provolatile = a.provolatile
         and p.proconfig::text is not distinct from a.cfg
         and p.prolang = a.prolang and p.proisstrict = a.proisstrict
         and p.proleakproof = a.proleakproof and p.proparallel = a.proparallel
         and p.proretset = a.proretset
         and pg_get_function_result(p.oid) = a.res
         and pg_get_function_identity_arguments(p.oid) = a.args) then
    raise exception '188: owner, grants, security, volatility, search_path, language or signature of cleanup_orphan_going changed';
  end if;
  raise notice '188: cleanup_orphan_going body md5 now %; owner / ACL / security / volatility / search_path / signature unchanged', v;
end $$;

commit;
