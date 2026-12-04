-- 206_staff_belt_sync.sql
-- Staff belt follows the member's own students row. A person who is staff AND trains has a
-- staff row and a students row with the same user_id; Promote writes only students.belt /
-- degree, so the staff row went stale (Jonathan Coeur purple 4 vs brown 0, Geordie Oakes
-- black 0 vs black 1). One-way: students -> staff. promotions.staff_id never moves a belt.
--
--   S. public._staff_belt_source(user) -> (belt, degree): the ONE rule for "this person's
--      belt". Their adult students rows (prog 'adult', an adult belt name; kids rows are
--      never a source); if any of those is active, only the active ones; used only when
--      they all agree on belt + degree. No row, or rows that disagree: null (no sync).
--   A. trg_staff_belt_from_student (staff, BEFORE INSERT / UPDATE OF user_id, belt, degree):
--      a linked staff row takes the source's belt. Covers claim_profile linking a staff
--      row (user_id set), edit_staff_admin and anything else writing staff.belt: on a
--      linked row their belt is silently replaced (the rest of the edit still saves). An
--      unlinked staff row, or one whose source is null, keeps its own belt.
--   B. trg_student_belt_to_staff / _ins / _del (students, AFTER): a change to belt,
--      degree, user_id, prog or active (WHEN: only when one of them really changed, so an
--      unchanged belt in the SET list does nothing), an insert with a user_id, or a delete
--      re-applies the source to that user's staff rows (A re-derives the same values).
--   C. trg_students_own_belt_guard (students, BEFORE UPDATE OF belt, degree, WHEN changed):
--      a signed-in non-owner cannot change the belt or degree of their OWN students row
--      (students.user_id = auth.uid()); otherwise B would turn a self-promotion into staff
--      powers (staff.belt = 'black': update_class_counts, transfer_student_unit). Owners
--      (is_admin()) and auth.uid() null (service role, SQL editor) are exempt.
--   D. trg_audit_staff: audit_row('belt','degree') on staff, the mechanism of
--      trg_audit_students (125).
--   E. One-time backfill (expected 0 rows after the manual fixes), counted in a NOTICE.
--
-- Nothing is replaced: four new functions, six new triggers. No RLS, no RPC, no column.
-- One transaction: a preflight (md5 of the functions 206 calls, the columns it reads, and
-- the four new functions absent or already 206's), a postflight of owner, SECURITY,
-- search_path, volatility, md5, grants and the triggers.
-- Re-runnable. Rollback: 206_staff_belt_sync_rollback.sql. Verify: 206_staff_belt_sync_verify.sql.
-- Preview (read-only, run first): 206_staff_belt_sync_preview.sql.

begin;

-- ---------------------------------------------------------------------------
-- 0. Preflight
-- ---------------------------------------------------------------------------
do $$
declare r record; v_md5 text; v_type text;
begin
  -- functions 206 relies on, as written against (audit_row 122, is_admin 32)
  for r in select * from (values
             ('public.audit_row()', '8c7d6245c7220a87214ade2d9d34285c'),
             ('public.is_admin()',  '25bbf8db154f2282255361745fb79392')) v(fn, md5) loop
    v_md5 := md5(coalesce((select prosrc from pg_proc where oid = to_regprocedure(r.fn)), ''));
    if v_md5 <> r.md5 then
      raise exception '206 preflight: % body md5 is %, expected %; stop and compare', r.fn, v_md5, r.md5;
    end if;
  end loop;
  -- the new functions: absent, or 206's own body (re-run)
  for r in select * from (values
             ('public._staff_belt_source(uuid)',              '2d57abe80123573878cfb32b40f04a40'),
             ('public.trg_staff_belt_from_student_fn()',      '894966d9320cc04f1648c81f917b0bc9'),
             ('public.trg_student_belt_to_staff_fn()',        'e267758673f50746787e4e1d4174be4d'),
             ('public.trg_students_own_belt_guard_fn()',      '4e62489a668dcfb4734a9cece767af82')) v(fn, md5) loop
    v_md5 := (select md5(prosrc) from pg_proc where oid = to_regprocedure(r.fn));
    if v_md5 is not null and v_md5 <> r.md5 then
      raise exception '206 preflight: % already exists with md5 %; stop and compare', r.fn, v_md5;
    end if;
  end loop;
  -- the columns read and written
  for r in select * from (values ('students','user_id','uuid'), ('students','belt','text'),
                                 ('students','degree','integer'), ('students','prog','text'),
                                 ('students','active','boolean'), ('staff','user_id','uuid'),
                                 ('staff','belt','text'), ('staff','degree','integer')) v(t, c, ty) loop
    select data_type into v_type from information_schema.columns
     where table_schema = 'public' and table_name = r.t and column_name = r.c;
    if v_type is distinct from r.ty then
      raise exception '206 preflight: %.% is %, expected %', r.t, r.c, coalesce(v_type, 'missing'), r.ty;
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- S. The source rule
-- ---------------------------------------------------------------------------
create or replace function public._staff_belt_source(p_user uuid)
returns table (belt text, degree integer)
language sql
stable
security definer
set search_path = public
as $$
  -- 206: the belt a staff row follows. Adult rows only (kids are never a source); the
  -- active ones when there are any; a value only when they all agree.
  with adult as (
    select s.belt::text as belt, coalesce(s.degree, 0)::integer as degree, s.active
      from public.students s
     where p_user is not null and s.user_id = p_user
       and s.prog = 'adult' and s.belt in ('white','blue','purple','brown','black')
  ), cand as (
    select a.belt, a.degree from adult a
     where a.active is not false
        or not exists (select 1 from adult b where b.active is not false)
  )
  select min(c.belt), min(c.degree) from cand c
  having count(*) > 0 and count(distinct c.belt || ':' || c.degree) = 1
$$;

-- ---------------------------------------------------------------------------
-- A. Staff pulls
-- ---------------------------------------------------------------------------
create or replace function public.trg_staff_belt_from_student_fn()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
-- 206: a linked staff row's belt is its member's (_staff_belt_source). Silent: an edit that
-- also sends a belt (edit_staff_admin) still saves everything else.
declare
  v_belt text;
  v_deg  integer;
begin
  if NEW.user_id is null then
    return NEW;
  end if;
  select x.belt, x.degree into v_belt, v_deg from public._staff_belt_source(NEW.user_id) x;
  if v_belt is null then
    return NEW;   -- no single adult source: the staff row keeps its own belt
  end if;
  NEW.belt := v_belt;
  NEW.degree := v_deg;
  return NEW;
end;
$$;

-- ---------------------------------------------------------------------------
-- B. Students push
-- ---------------------------------------------------------------------------
create or replace function public.trg_student_belt_to_staff_fn()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
-- 206: re-apply the source to the staff rows of every user this row change touches (the
-- new user_id, and the old one when it moved or the row was deleted). Only rows that
-- differ are written; trigger A on staff derives the same values.
declare
  v_user uuid;
begin
  for v_user in
    select distinct u from unnest(array[
             case when TG_OP <> 'DELETE' then NEW.user_id end,
             case when TG_OP <> 'INSERT' then OLD.user_id end]) u
     where u is not null loop
    update public.staff st
       set belt = x.belt, degree = x.degree
      from public._staff_belt_source(v_user) x
     where st.user_id = v_user and x.belt is not null
       and (st.belt is distinct from x.belt or st.degree is distinct from x.degree);
  end loop;
  return null;
end;
$$;

-- ---------------------------------------------------------------------------
-- C. Nobody but an owner changes their own belt
-- ---------------------------------------------------------------------------
create or replace function public.trg_students_own_belt_guard_fn()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
-- 206: the rule of 123 for promotions (a plain instructor cannot record their OWN
-- promotion) applied to the belt itself. Own = students.user_id = auth.uid(). Owners
-- (is_admin()) and auth.uid() null (service role, SQL editor, migrations) are exempt.
begin
  if auth.uid() is not null
     and (OLD.user_id = auth.uid() or NEW.user_id = auth.uid())
     and not coalesce(public.is_admin(), false) then
    raise exception 'not authorised: you cannot change your own belt or degree, ask an owner'
      using errcode = '42501';
  end if;
  return NEW;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges: owner as the sibling trigger functions (34), internal only
-- ---------------------------------------------------------------------------
alter function public._staff_belt_source(uuid)          owner to postgres;
alter function public.trg_staff_belt_from_student_fn()  owner to postgres;
alter function public.trg_student_belt_to_staff_fn()    owner to postgres;
alter function public.trg_students_own_belt_guard_fn()  owner to postgres;
revoke execute on function public._staff_belt_source(uuid)          from public, anon, authenticated;
revoke execute on function public.trg_staff_belt_from_student_fn()  from public, anon, authenticated;
revoke execute on function public.trg_student_belt_to_staff_fn()    from public, anon, authenticated;
revoke execute on function public.trg_students_own_belt_guard_fn()  from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------------
drop trigger if exists trg_staff_belt_from_student on public.staff;
create trigger trg_staff_belt_from_student
  before insert or update of user_id, belt, degree on public.staff
  for each row execute function public.trg_staff_belt_from_student_fn();

drop trigger if exists trg_audit_staff on public.staff;
create trigger trg_audit_staff
  after insert or update or delete on public.staff
  for each row execute function public.audit_row('belt', 'degree');

drop trigger if exists trg_students_own_belt_guard on public.students;
create trigger trg_students_own_belt_guard
  before update of belt, degree on public.students
  for each row
  when (OLD.belt is distinct from NEW.belt or OLD.degree is distinct from NEW.degree)
  execute function public.trg_students_own_belt_guard_fn();

drop trigger if exists trg_student_belt_to_staff on public.students;
create trigger trg_student_belt_to_staff
  after update of belt, degree, user_id, prog, active on public.students
  for each row
  when (OLD.belt is distinct from NEW.belt or OLD.degree is distinct from NEW.degree
     or OLD.user_id is distinct from NEW.user_id or OLD.prog is distinct from NEW.prog
     or OLD.active is distinct from NEW.active)
  execute function public.trg_student_belt_to_staff_fn();

drop trigger if exists trg_student_belt_to_staff_ins on public.students;
create trigger trg_student_belt_to_staff_ins
  after insert on public.students
  for each row when (NEW.user_id is not null)
  execute function public.trg_student_belt_to_staff_fn();

drop trigger if exists trg_student_belt_to_staff_del on public.students;
create trigger trg_student_belt_to_staff_del
  after delete on public.students
  for each row when (OLD.user_id is not null)
  execute function public.trg_student_belt_to_staff_fn();

-- ---------------------------------------------------------------------------
-- E. One-time backfill (expected 0; each change is in audit_log via D)
-- ---------------------------------------------------------------------------
do $$
declare v_n integer;
begin
  update public.staff st
     set belt = x.belt, degree = x.degree
    from (select u.user_id, s.belt, s.degree
            from (select distinct user_id from public.staff where user_id is not null) u
           cross join lateral public._staff_belt_source(u.user_id) s) x
   where st.user_id = x.user_id and x.belt is not null
     and (st.belt is distinct from x.belt or st.degree is distinct from x.degree);
  get diagnostics v_n = row_count;
  raise notice '206 backfill: % staff row(s) changed', v_n;
end $$;

-- ---------------------------------------------------------------------------
-- Postflight
-- ---------------------------------------------------------------------------
do $$
declare r record; p record; v_role text;
begin
  for r in select * from (values
             ('public._staff_belt_source(uuid)',             '2d57abe80123573878cfb32b40f04a40', 's'),
             ('public.trg_staff_belt_from_student_fn()',     '894966d9320cc04f1648c81f917b0bc9', 'v'),
             ('public.trg_student_belt_to_staff_fn()',       'e267758673f50746787e4e1d4174be4d', 'v'),
             ('public.trg_students_own_belt_guard_fn()',     '4e62489a668dcfb4734a9cece767af82', 'v')) v(fn, md5, vol) loop
    select * into p from pg_proc where oid = to_regprocedure(r.fn);
    if p.oid is null then raise exception '206 postflight: % missing', r.fn; end if;
    if p.proowner <> 'postgres'::regrole then raise exception '206 postflight: owner of % is %', r.fn, p.proowner::regrole; end if;
    if not p.prosecdef then raise exception '206 postflight: % is not SECURITY DEFINER', r.fn; end if;
    if p.proconfig is distinct from array['search_path=public'] then raise exception '206 postflight: search_path of % is %', r.fn, p.proconfig; end if;
    if p.provolatile <> r.vol then raise exception '206 postflight: volatility of % is %', r.fn, p.provolatile; end if;
    if md5(p.prosrc) <> r.md5 then raise exception '206 postflight: % md5 %', r.fn, md5(p.prosrc); end if;
    foreach v_role in array array['public', 'anon', 'authenticated'] loop
      if exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                  where a.privilege_type = 'EXECUTE'
                    and a.grantee = case when v_role = 'public' then 0 else v_role::regrole::oid end) then
        raise exception '206 postflight: % still executable by %', r.fn, v_role;
      end if;
    end loop;
  end loop;
  for r in select * from (values
             ('staff',    'trg_staff_belt_from_student',   'public.trg_staff_belt_from_student_fn()'),
             ('staff',    'trg_audit_staff',               'public.audit_row()'),
             ('students', 'trg_students_own_belt_guard',   'public.trg_students_own_belt_guard_fn()'),
             ('students', 'trg_student_belt_to_staff',     'public.trg_student_belt_to_staff_fn()'),
             ('students', 'trg_student_belt_to_staff_ins', 'public.trg_student_belt_to_staff_fn()'),
             ('students', 'trg_student_belt_to_staff_del', 'public.trg_student_belt_to_staff_fn()')) v(t, tg, fn) loop
    if not exists (select 1 from pg_trigger t
                    where t.tgrelid = ('public.' || r.t)::regclass and t.tgname = r.tg
                      and t.tgfoid = to_regprocedure(r.fn) and t.tgenabled = 'O') then
      raise exception '206 postflight: trigger % on % missing or not enabled', r.tg, r.t;
    end if;
  end loop;
  raise notice '206 applied';
end $$;

commit;
