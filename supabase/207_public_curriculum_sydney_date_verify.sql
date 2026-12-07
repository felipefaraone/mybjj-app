-- 207_public_curriculum_sydney_date_verify.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/207_public_curriculum_sydney_date_verify.sql
-- Run AFTER 207. One transaction, writes nothing, ends in ROLLBACK.
--   NOTICE:  V207 PASS (n)          every check held (psql exits 0)
--   ERROR:   V207 FAIL <check>: ... the first check that did not (psql exits 3)
-- The view reads now(), which cannot be frozen, so the fixed instants are checked through the
-- same expression the view uses: _cycle_week_for_date(anchor, len,
-- (<instant> at time zone 'Australia/Sydney')::date), with Neutral Bay's live anchor and length.

begin;

do $$
declare
  n        int := 0;
  nb       record;
  v_cnt    int;
  v_cols   text;
  v_bad    text;
  t        text;
  t_mon    timestamptz := '2026-12-06 23:45:00+00';  -- Mon 7 Dec 10:45 AEDT
  t_sun    timestamptz := '2026-12-06 12:00:00+00';  -- Sun 6 Dec 23:00 AEDT
  d_today  date := (now() at time zone 'Australia/Sydney')::date;
  a        date := '2026-08-10';                     -- a Monday, for the fixed math cases
  w        date := '2026-07-29';                     -- a Wednesday
begin
  -- S1. The Sydney date of the two instants (and what CURRENT_DATE on a UTC server gave).
  if (t_mon at time zone 'Australia/Sydney')::date <> '2026-12-07'
     or (t_mon at time zone 'UTC')::date <> '2026-12-06'
     or (t_sun at time zone 'Australia/Sydney')::date <> '2026-12-06' then
    raise exception 'V207 FAIL S1: Sydney date of the fixed instants is wrong';
  end if;
  n := n + 1;

  -- NB. Neutral Bay, live anchor and length: week 18 on Monday 10:45, week 17 on Sunday 23:00,
  --     and the old UTC rule gave 17 on Monday 10:45 (the bug John saw).
  select u.id, u.name, u.cycle_anchor_date as anchor, u.cycle_length_weeks as len into nb
    from public.units u where u.name ilike 'neutral bay%' and u.cycle_anchor_date is not null;
  get diagnostics v_cnt = row_count;
  if v_cnt <> 1 then
    raise exception 'V207 FAIL NB setup: expected one Neutral Bay unit with a cycle anchor, found %', v_cnt;
  end if;
  if public._cycle_week_for_date(nb.anchor, nb.len, (t_mon at time zone 'Australia/Sydney')::date) is distinct from 18 then
    raise exception 'V207 FAIL NB1: Mon 7 Dec 10:45 Sydney gives week %, expected 18 (anchor %, len %)',
      public._cycle_week_for_date(nb.anchor, nb.len, (t_mon at time zone 'Australia/Sydney')::date), nb.anchor, nb.len;
  end if;
  n := n + 1;
  if public._cycle_week_for_date(nb.anchor, nb.len, (t_sun at time zone 'Australia/Sydney')::date) is distinct from 17 then
    raise exception 'V207 FAIL NB2: Sun 6 Dec 23:00 Sydney gives week %, expected 17',
      public._cycle_week_for_date(nb.anchor, nb.len, (t_sun at time zone 'Australia/Sydney')::date);
  end if;
  n := n + 1;
  if public._cycle_week_for_date(nb.anchor, nb.len, (t_mon at time zone 'UTC')::date) is distinct from 17 then
    raise exception 'V207 FAIL NB3: the old UTC date should give 17 at that instant';
  end if;
  n := n + 1;

  -- M1. The app's cycleWeekForDate on fixed cases: counted from the anchor DAY (not its Monday),
  --     floored before the anchor, wraps at the length; length 0/null -> 18, below 1 -> 1.
  if public._cycle_week_for_date(a, 18, a)       <> 1  or public._cycle_week_for_date(a, 18, a + 6)   <> 1
  or public._cycle_week_for_date(a, 18, a + 7)   <> 2  or public._cycle_week_for_date(a, 18, a + 125) <> 18
  or public._cycle_week_for_date(a, 18, a + 126) <> 1  or public._cycle_week_for_date(a, 18, a - 1)   <> 18
  or public._cycle_week_for_date(a, 18, a - 7)   <> 18 or public._cycle_week_for_date(a, 18, a - 8)   <> 17
  or public._cycle_week_for_date(w, 5, '2026-08-04') <> 1 or public._cycle_week_for_date(w, 5, '2026-08-05') <> 2
  or public._cycle_week_for_date(a, 0, a + 7*17) <> 18 or public._cycle_week_for_date(a, null, a + 7*17) <> 18
  or public._cycle_week_for_date(a, -3, a + 7*5) <> 1  or public._cycle_week_for_date(a, 1, a + 7*5)    <> 1
  or public._cycle_week_for_date(null, 18, a) is not null or public._cycle_week_for_date(a, 18, null) is not null then
    raise exception 'V207 FAIL M1: a fixed cycle-week case is wrong';
  end if;
  n := n + 1;

  -- M2. For every length 1..20, anchor on each weekday, and every day +-400 around it, the helper
  --     equals 78's expression with CURRENT_DATE replaced by that day (only the date source changed).
  select count(*) into v_cnt
    from generate_series(1, 20) len,
         generate_series(date '2026-08-10', date '2026-08-16', interval '1 day') an,
         generate_series(-400, 400) k,
         lateral (select an::date as anc, an::date + k as d) x
   where public._cycle_week_for_date(x.anc, len, x.d) is distinct from
         (floor((x.d - x.anc)::numeric / 7.0)::integer % greatest(coalesce(len, 18), 1)
           + greatest(coalesce(len, 18), 1)) % greatest(coalesce(len, 18), 1) + 1;
  if v_cnt <> 0 then
    raise exception 'V207 FAIL M2: % case(s) differ from the 78 expression', v_cnt;
  end if;
  n := n + 1;

  -- V1. Same columns, same order, same types as 78.
  select string_agg(a2.attname || ' ' || format_type(a2.atttypid, a2.atttypmod), ', ' order by a2.attnum) into v_cols
    from pg_attribute a2 where a2.attrelid = 'public.public_curriculum'::regclass and a2.attnum > 0 and not a2.attisdropped;
  if v_cols is distinct from
     'unit_id uuid, unit_name text, week_index integer, week_start date, theme text, programs text[], '
     || 'fundamentals jsonb, mixed jsonb, advanced jsonb, kids jsonb, stand_up jsonb, ground jsonb, '
     || 'cycle_week integer, is_current_week boolean' then
    raise exception 'V207 FAIL V1: columns changed: %', v_cols;
  end if;
  n := n + 1;

  -- V2. Every row of the live view: cycle_week and is_current_week follow the Sydney date today.
  select count(*) into v_cnt
    from public.public_curriculum pc join public.units u on u.id = pc.unit_id
   where pc.cycle_week is distinct from public._cycle_week_for_date(u.cycle_anchor_date, u.cycle_length_weeks, d_today)
      or pc.is_current_week is distinct from
         (case when u.cycle_anchor_date is null then false
               else pc.week_index = public._cycle_week_for_date(u.cycle_anchor_date, u.cycle_length_weeks, d_today) end);
  if v_cnt <> 0 then
    raise exception 'V207 FAIL V2: % view row(s) do not follow the Sydney date %', v_cnt, d_today;
  end if;
  n := n + 1;

  -- V3. A gym whose cycle rows 1..len are all there has exactly one current week in the view.
  select string_agg(u.name, ', ') into v_bad
    from public.units u
   where u.cycle_anchor_date is not null
     and (select count(distinct pw.week_index) from public.programme_weeks pw
           where pw.unit_id = u.id and pw.week_index between 1 and greatest(1, coalesce(nullif(u.cycle_length_weeks, 0), 18)))
         = greatest(1, coalesce(nullif(u.cycle_length_weeks, 0), 18))
     and (select count(*) from public.public_curriculum pc where pc.unit_id = u.id and pc.is_current_week) <> 1;
  if v_bad is not null then
    raise exception 'V207 FAIL V3: not exactly one current week for: %', v_bad;
  end if;
  n := n + 1;

  -- V4. No UTC date left in the view.
  if pg_get_viewdef('public.public_curriculum'::regclass) ~* 'current_date'
     or pg_get_viewdef('public.public_curriculum'::regclass) !~ 'Australia/Sydney' then
    raise exception 'V207 FAIL V4: the view still uses CURRENT_DATE or has no Sydney date';
  end if;
  n := n + 1;

  -- G1. anon holds SELECT only on the view (78's hardening), and reads 0 rows from the base
  --     tables: Supabase's default grant may give anon SELECT on them, but RLS hides every row.
  --     A permission error counts as 0 rows too.
  select string_agg(x.privilege_type, ',' order by x.privilege_type) into v_bad
    from pg_class c, aclexplode(c.relacl) x
   where c.oid = 'public.public_curriculum'::regclass and x.grantee = 'anon'::regrole;
  if v_bad is distinct from 'SELECT' then
    raise exception 'V207 FAIL G1: anon privileges on the view are % (want SELECT only)', v_bad;
  end if;
  for t in select unnest(array['units', 'programme_weeks', 'classes']) loop
    begin
      execute 'set local role anon';
      execute format('select count(*) from public.%I', t) into v_cnt;
      execute 'reset role';
    exception when insufficient_privilege then
      execute 'reset role';
      v_cnt := 0;
    end;
    if v_cnt <> 0 then
      raise exception 'V207 FAIL G1: as anon, public.% returns % row(s), expected 0', t, v_cnt;
    end if;
  end loop;
  n := n + 1;

  -- G2. The helper: immutable, not SECURITY DEFINER, PUBLIC has no EXECUTE, and every role
  --     holding EXECUTE (besides the owner) can read the view.
  if not exists (select 1 from pg_proc p where p.oid = 'public._cycle_week_for_date(date, integer, date)'::regprocedure
                    and p.provolatile = 'i' and not p.prosecdef)
     or exists (select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
                 where p.oid = 'public._cycle_week_for_date(date, integer, date)'::regprocedure
                   and x.privilege_type = 'EXECUTE' and x.grantee <> p.proowner
                   and (x.grantee = 0 or not has_table_privilege(x.grantee, 'public.public_curriculum', 'SELECT'))) then
    raise exception 'V207 FAIL G2: _cycle_week_for_date volatility/security/EXECUTE grants not as expected';
  end if;
  n := n + 1;

  -- G3. As anon (the embed): the view reads, Neutral Bay has one current week, and it is the
  --     Sydney week.
  execute 'set local role anon';
  select count(*) into v_cnt from public.public_curriculum where unit_id = nb.id and is_current_week;
  if v_cnt <> 1 then
    execute 'reset role';
    raise exception 'V207 FAIL G3: as anon, Neutral Bay has % current week(s)', v_cnt;
  end if;
  select count(*) into v_cnt from public.public_curriculum
   where unit_id = nb.id and is_current_week
     and week_index = public._cycle_week_for_date(nb.anchor, nb.len, d_today);
  execute 'reset role';
  if v_cnt <> 1 then
    raise exception 'V207 FAIL G3: as anon, the current week is not the Sydney week';
  end if;
  n := n + 1;

  raise notice 'V207 PASS (%)', n;
end $$;

rollback;
