-- 206_staff_belt_sync_preview.sql: READ ONLY. Run BEFORE 206:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/206_staff_belt_sync_preview.sql
-- 0a columns, 0b constraints + unique indexes, 0c live triggers on students/staff,
-- 1 staff with a linked students row side by side, 2 users with more than one students
-- (or staff) row, 3 same-email pairs not linked by user_id, 4 what the 206 backfill
-- would change (expected: no CHANGE rows; AMBIGUOUS rows are skipped by 206).

begin read only;

\echo '== 0a. columns'
select table_name, column_name, data_type, is_nullable, column_default
  from information_schema.columns
 where table_schema = 'public' and table_name in ('students','staff')
   and column_name in ('id','legacy_id','user_id','email','belt','degree','prog','active','role_title','unit_id')
 order by 1, 2;

\echo '== 0b. constraints and unique indexes'
select conrelid::regclass as tbl, conname, pg_get_constraintdef(oid) as def
  from pg_constraint
 where conrelid in ('public.students'::regclass, 'public.staff'::regclass) and contype in ('c','u')
 order by 1, 2;
select indrelid::regclass as tbl, pg_get_indexdef(indexrelid) as def
  from pg_index
 where indrelid in ('public.students'::regclass, 'public.staff'::regclass) and indisunique
 order by 1, 2;

\echo '== 0c. live triggers'
select c.relname as tbl, t.tgname, t.tgenabled, pg_get_triggerdef(t.oid) as def
  from pg_trigger t join pg_class c on c.oid = t.tgrelid
 where c.relnamespace = 'public'::regnamespace and c.relname in ('students','staff') and not t.tgisinternal
 order by 1, 2;

\echo '== 1. staff with a linked students row'
select st.full_name as staff, st.legacy_id as staff_legacy, st.role_title, st.active as staff_active,
       su.name as staff_gym, st.belt as staff_belt, st.degree as staff_deg,
       s.legacy_id as stu_legacy, s.prog, s.active as stu_active, uu.name as stu_gym,
       s.belt as stu_belt, s.degree as stu_deg,
       x.status,
       count(*) over (partition by st.user_id) as stu_rows_for_user
  from public.staff st
  join public.students s on s.user_id = st.user_id
  left join public.units su on su.id = st.unit_id
  left join public.units uu on uu.id = s.unit_id
 cross join lateral (select case
          when s.prog::text is distinct from 'adult' then 'not adult: never a source'
          when st.belt is not distinct from s.belt and coalesce(st.degree, 0) = coalesce(s.degree, 0) then 'ok'
          else 'DRIFT' end as status) x
 where st.user_id is not null
 order by (x.status = 'DRIFT') desc, st.full_name, s.legacy_id;

\echo '== 2. users with more than one students row (or staff row)'
select 'students' as tbl, s.user_id, count(*) as n,
       string_agg(format('%s [%s %s/%s %s %s]', s.full_name, s.prog, s.belt, s.degree,
                         case when s.active is false then 'inactive' else 'active' end, u.name), '; '
                  order by s.created_at) as rows
  from public.students s left join public.units u on u.id = s.unit_id
 where s.user_id is not null
 group by s.user_id having count(*) > 1
union all
select 'staff', st.user_id, count(*),
       string_agg(format('%s [%s/%s %s]', st.full_name, st.belt, st.degree, st.role_title), '; ' order by st.created_at)
  from public.staff st
 where st.user_id is not null
 group by st.user_id having count(*) > 1
 order by 1, 2;

\echo '== 3. same email, not linked by user_id (206 leaves these until sign-in)'
select st.full_name, st.email, st.user_id as staff_user, s.user_id as stu_user,
       st.belt as staff_belt, st.degree as staff_deg, s.belt as stu_belt, s.degree as stu_deg, s.prog
  from public.staff st
  join public.students s on lower(btrim(s.email)) = lower(btrim(st.email))
 where st.user_id is null or s.user_id is null or st.user_id <> s.user_id
 order by st.full_name;

\echo '== 4. backfill preview (the 206 source rule)'
with adult as (
  select s.user_id, s.belt::text as belt, coalesce(s.degree, 0) as degree, s.active
    from public.students s
   where s.user_id is not null and s.prog::text = 'adult'
     and s.belt in ('white','blue','purple','brown','black')
), cand as (
  select a.* from adult a
   where a.active is not false
      or not exists (select 1 from adult b where b.user_id = a.user_id and b.active is not false)
), pick as (
  select user_id, count(distinct belt || ':' || degree) as k, min(belt) as belt, min(degree) as degree
    from cand group by user_id
)
select st.full_name, st.role_title, st.belt as staff_belt, st.degree as staff_deg,
       case when p.k > 1 then null else p.belt end as new_belt,
       case when p.k > 1 then null else p.degree end as new_deg,
       case when p.k > 1 then 'AMBIGUOUS: skipped' else 'CHANGE' end as action
  from public.staff st join pick p on p.user_id = st.user_id
 where p.k > 1 or st.belt is distinct from p.belt or st.degree is distinct from p.degree
 order by action, st.full_name;

rollback;
