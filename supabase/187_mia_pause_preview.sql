-- 187_mia_pause_preview.sql
--
-- READ-ONLY. Run as the owner in the SQL editor after 187 is applied.
-- 1. The pause as stored, and whether a run right now is inside it.
-- 2. What the NEXT mia-emails run would send if it ran right now: one row per
--    email row public.mia_email_candidates(now()) returns (147's rules plus 187's
--    pause). Between 1 Dec 2026 and 6 Feb 2027 this is empty by design.
-- 3. The first two weeks after the pause: how many rows the function would
--    return at 15:30 Sydney on each day from pause_until, by code, with
--    today's data (attendance entered later changes it). 7 Feb should be 0.
--
-- Note: the Edge Function then groups rows by (recipient, code, kids/adults) into
-- one email, applies the one-email-per-address-per-Sydney-day limit (144), the
-- daily cap and the 60-per-run limit, so a run may send FEWER emails than rows
-- here; it never sends a row that is not here.

-- 1. the pause
select s.pause_from,
       s.pause_until,
       (now() at time zone 'Australia/Sydney')::date                as sydney_today,
       coalesce((now() at time zone 'Australia/Sydney')::date >= s.pause_from
                and (now() at time zone 'Australia/Sydney')::date < s.pause_until, false) as paused_now
  from public.mia_settings s
 where s.id;

-- 2. the next run (same columns as 147_mia_next_run_preview.sql)
with c as (
  select * from public.mia_email_candidates(now())
)
select s.full_name                                         as student,
       s.prog,
       c.unit_name                                         as unit,
       c.code,
       c.recipient,
       c.last_class_date                                   as last_class,
       split_part(c.period_key, ':', 2)::date               as anchor_date,
       ((now() at time zone 'Australia/Sydney')::date
         - split_part(c.period_key, ':', 2)::date)         as days_since_anchor,
       s.mia_resume_at,
       s.converted_at,
       (select string_agg(split_part(es.period_key, ':', 3) || ' ' || es.status
                          || coalesce(' (' || to_char(es.sent_at at time zone 'Australia/Sydney', 'YYYY-MM-DD HH24:MI') || ')', '')
                          || ' -> ' || es.recipient_email::text,
                          '; ' order by es.sent_at nulls last, es.period_key)
          from public.email_sends es
         where es.kind = 'mia'
           and es.period_key like c.student_id::text || ':' || split_part(c.period_key, ':', 2) || ':%')
                                                           as already_this_episode,
       c.due_at at time zone 'Australia/Sydney'            as due_sydney,
       c.attempt_status
  from c
  join public.students s on s.id = c.student_id
 order by c.unit_name nulls last, c.code, s.full_name, c.recipient;

-- 3. the first two weeks after the pause (rows per day and code, today's data)
select d::date                                              as sydney_day,
       count(c.code)                                        as rows,
       count(*) filter (where c.code = 'M1')                as m1,
       count(*) filter (where c.code in ('M2', 'M3', 'M4')) as m2_m4,
       count(*) filter (where c.code = 'T4')                as t4,
       count(*) filter (where c.code = 'R')                 as r
  from public.mia_settings s
 cross join generate_series(s.pause_until::timestamp, (s.pause_until + 13)::timestamp, interval '1 day') d
  left join lateral public.mia_email_candidates((d::date + time '15:30') at time zone 'Australia/Sydney') c on true
 where s.id and s.pause_until is not null
 group by d
 order by d;
