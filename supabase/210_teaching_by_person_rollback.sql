-- 210_teaching_by_person_rollback.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/210_teaching_by_person_rollback.sql
-- Undoes 210: restores teaching_stats, teaching_recent and teaching_all exactly as their latest
-- migrations define them (bodies copied verbatim from 128_teaching_stats_who_taught.sql,
-- 115_teaching_recent.sql and 116_teaching_all.sql). Nothing else: create or replace keeps
-- 210's grants (authenticated only; anon and PUBLIC stay revoked), and no other object changes.
-- Note: the restored guard fails again for a person with more than one staff row.
-- One transaction.

begin;
set local search_path = public, pg_catalog;

do $$
begin
  if to_regprocedure('public.teaching_stats(uuid, date)') is null
     or to_regprocedure('public.teaching_recent(uuid, integer)') is null
     or to_regprocedure('public.teaching_all(uuid, date)') is null then
    raise exception '210 rollback: a teaching function is missing. Nothing changed.';
  end if;
end $$;

-- ---------------------------------------------------------------- 128 (verbatim)
create or replace function public.teaching_stats(p_staff_id uuid, p_since date)
 returns table(taught integer, gi integer, nogi integer, mixed integer,
               weeks numeric, weekly numeric)
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
begin
  if p_staff_id is null
     or p_staff_id <> (select s.id from public.staff s where s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these teaching stats' using errcode = '42501';
  end if;

  return query
  with aulas as (
    -- Scheduled to teach it, and nobody else covered that day.
    select distinct a.class_date, a.class_id, c.uniform
    from public.attendance a
    join public.classes c on c.id = a.class_id
    where c.instructor_id = p_staff_id
      and a.class_date >= p_since
      and not exists (
        select 1 from public.class_exceptions e
         where e.kind = 'instructor_override'
           and e.class_id = a.class_id
           and e.exception_date = a.class_date
           and e.substitute_instructor_id is distinct from p_staff_id)

    union

    -- Covered someone else's class. UNION, not UNION ALL: being both the
    -- template instructor and the recorded substitute on the same day is one
    -- class, not two.
    select distinct e.exception_date as class_date, e.class_id, c.uniform
    from public.class_exceptions e
    join public.classes c on c.id = e.class_id
    where e.kind = 'instructor_override'
      and e.substitute_instructor_id = p_staff_id
      and e.exception_date >= p_since
  ),
  agg as (
    select
      count(*)::int as taught,
      count(*) filter (where uniform='Gi')::int as gi,
      count(*) filter (where uniform='No-Gi')::int as nogi,
      count(*) filter (where uniform not in ('Gi','No-Gi') or uniform is null)::int as mixed,
      -- Divisor anchored on the first class inside the window (migration 127).
      greatest(
        (current_date - coalesce(min(class_date), p_since))::numeric / 7.0,
        1
      ) as weeks
    from aulas
  )
  select a.taught, a.gi, a.nogi, a.mixed, round(a.weeks,1), round(a.taught / a.weeks, 1)
  from agg a;
end;
$function$;

-- ---------------------------------------------------------------- 115 (verbatim)
create or replace function public.teaching_recent(p_staff_id uuid, p_limit int default 20)
returns table(class_date date, class_time text, uniform text)
language plpgsql stable security definer set search_path to 'public'
as $function$
begin
  if p_staff_id is null
     or p_staff_id <> (select s.id from public.staff s where s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these taught classes' using errcode = '42501';
  end if;
  return query
  select distinct a.class_date, a.class_time, c.uniform
  from public.attendance a
  join public.classes c on c.id = a.class_id
  where c.instructor_id = p_staff_id
  order by a.class_date desc, a.class_time desc
  limit greatest(p_limit, 1);
end;
$function$;

-- ---------------------------------------------------------------- 116 (verbatim)
create or replace function public.teaching_all(p_staff_id uuid, p_since date default null)
returns table(class_date date, class_time text, uniform text)
language plpgsql stable security definer set search_path to 'public'
as $function$
begin
  if p_staff_id is null
     or p_staff_id <> (select s.id from public.staff s where s.user_id = auth.uid()) then
    raise exception 'Not authorized to read these taught classes' using errcode = '42501';
  end if;
  return query
  select distinct a.class_date, a.class_time, c.uniform
  from public.attendance a
  join public.classes c on c.id = a.class_id
  where c.instructor_id = p_staff_id
    and (p_since is null or a.class_date >= p_since)
  order by a.class_date desc, a.class_time desc
  limit 500;
end;
$function$;

do $$
begin
  if pg_get_functiondef('public.teaching_stats(uuid, date)'::regprocedure) like '%_staff_persons%'
     or pg_get_functiondef('public.teaching_recent(uuid, integer)'::regprocedure) like '%_staff_persons%'
     or pg_get_functiondef('public.teaching_all(uuid, date)'::regprocedure) like '%_staff_persons%' then
    raise exception '210 rollback: a teaching function still counts by person';
  end if;
  raise notice '210 rolled back (115, 116, 128 definitions restored)';
end $$;

commit;
