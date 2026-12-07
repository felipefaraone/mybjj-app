-- 207_public_curriculum_sydney_date.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/207_public_curriculum_sydney_date.sql
--
-- Bug: public.public_curriculum (78:31-38) worked out the cycle week from CURRENT_DATE, which
-- is the UTC date on Supabase. From Monday 00:00 to 11:00 Sydney (10:00 in winter), UTC is still
-- Sunday, so the WordPress embed (is_current_week=eq.true) showed the PREVIOUS week while the app
-- (cycleWeekForDate, index.html, local date) showed the right one.
--
-- Fix: the view uses the Sydney calendar date, (now() at time zone 'Australia/Sydney')::date,
-- and the week math moves into public._cycle_week_for_date(anchor, len, day), an immutable
-- function the verify can call with fixed dates. The math is the app's (and 189's
-- _cycle_week): whole weeks since the anchor, floored, modulo the length, 1-based; length
-- 0 or null -> 18, below 1 -> 1; no anchor -> null.
--
-- The view keeps the SAME 14 columns in the SAME order with the same types (CREATE OR REPLACE
-- VIEW cannot reorder or retype, 42P16), and its grants are not touched (CREATE OR REPLACE keeps
-- them; checked before/after). The function runs with the caller's rights (a view's functions
-- are checked against the role reading the view), so EXECUTE goes to exactly the roles that can
-- SELECT the view today (anon, plus whatever else the live ACL shows), and to nobody else.
--
-- Not touched: public_timetable, every other object, the embed, the app.
-- Numbering: 205 and 206 are taken by local, not yet applied migrations; this one does not
-- depend on them and can be applied before or after them.
-- One transaction. Re-runnable (a second run changes nothing).

begin;
set local search_path = public, pg_catalog;

-- ---------------------------------------------------------------- preflight
create temp table pre207 on commit drop as
  select c.relacl::text as acl, c.relowner,
         md5(pg_get_viewdef(c.oid)) as def_md5,
         md5(regexp_replace(lower(pg_get_viewdef(c.oid)), '[\s()]', '', 'g')) as def_norm_md5
    from pg_class c
   where c.oid = to_regclass('public.public_curriculum') and c.relkind = 'v';

do $$
declare
  r      pre207;
  v_cols text;
  v_fn   text;
begin
  select * into r from pre207;
  if not found then
    raise exception '207 preflight: public.public_curriculum is missing or not a view';
  end if;

  -- The live definition must be 78's (or 207's, on a re-run). pg_get_viewdef's exact text
  -- (parentheses, spacing) can differ between Postgres versions, so a match on the text with
  -- whitespace and parentheses removed is accepted too.
  if r.def_md5 not in ('48eeaedfc5c35bfe6b21c585e286c6c5',   -- 78, CURRENT_DATE
                       '6a17b0053ada998de13a675ffbc0d16e')    -- 207
     and r.def_norm_md5 not in ('95865025da38c0124fd2cf90edfb3e5d', -- 78, normalised
                                '38d0dcd22453354e9b8c157d5e16ea61') -- 207, normalised
  then
    raise exception '207 preflight: public_curriculum is not the 78 definition (md5 %, normalised %). Nothing changed. Send me: select pg_get_viewdef(''public.public_curriculum''::regclass);',
      r.def_md5, r.def_norm_md5;
  end if;

  -- Columns, order and types exactly as 78 left them.
  select string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' order by a.attnum)
    into v_cols
    from pg_attribute a
   where a.attrelid = 'public.public_curriculum'::regclass and a.attnum > 0 and not a.attisdropped;
  if v_cols is distinct from
     'unit_id uuid, unit_name text, week_index integer, week_start date, theme text, programs text[], '
     || 'fundamentals jsonb, mixed jsonb, advanced jsonb, kids jsonb, stand_up jsonb, ground jsonb, '
     || 'cycle_week integer, is_current_week boolean'
  then
    raise exception '207 preflight: public_curriculum columns are not as expected: %', v_cols;
  end if;

  -- The columns the view reads.
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'units'
         and ((column_name = 'cycle_anchor_date' and data_type = 'date')
           or (column_name = 'cycle_length_weeks' and data_type = 'integer'))) <> 2 then
    raise exception '207 preflight: units.cycle_anchor_date date / cycle_length_weeks integer not found';
  end if;

  -- The helper is new: absent, or 207's body on a re-run.
  select md5(prosrc) into v_fn from pg_proc
   where oid = to_regprocedure('public._cycle_week_for_date(date, integer, date)');
  if v_fn is not null and v_fn <> 'cdf9e9b8854c7fca3c92f0340e659240' then
    raise exception '207 preflight: public._cycle_week_for_date exists with a different body (md5 %)', v_fn;
  end if;
  if exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace
               and proname = '_cycle_week_for_date'
               and oid <> coalesce(to_regprocedure('public._cycle_week_for_date(date, integer, date)'), 0)) then
    raise exception '207 preflight: another public._cycle_week_for_date overload exists';
  end if;
end $$;

-- ---------------------------------------------------------------- helper
create or replace function public._cycle_week_for_date(p_anchor date, p_len integer, p_day date)
returns integer
language sql
immutable
parallel safe
set search_path = ''
as $$
  -- The app's cycleWeekForDate (index.html) and 189's _cycle_week, exactly: whole weeks
  -- from the anchor to p_day, floored (days before the anchor map too), modulo the length,
  -- 1-based. Length 0 or null -> 18, below 1 -> 1. No anchor or no day -> null.
  -- p_day is a calendar date: callers pass the Sydney date.
  select case when p_anchor is null or p_day is null then null::integer
              else ((floor((p_day - p_anchor) / 7.0)::integer % l.n) + l.n) % l.n + 1 end
    from (select greatest(1, coalesce(nullif(p_len, 0), 18)) as n) l
$$;

alter function public._cycle_week_for_date(date, integer, date) owner to postgres;
revoke all on function public._cycle_week_for_date(date, integer, date) from public;
do $$
declare g text;
begin
  -- Supabase's default privileges hand EXECUTE on new functions to anon, authenticated and
  -- service_role: take those back, then give it to exactly the roles that can read the view.
  for g in select r.rolname from pg_roles r
            where r.rolname in ('anon', 'authenticated', 'service_role') loop
    execute format('revoke all on function public._cycle_week_for_date(date, integer, date) from %I', g);
  end loop;
  for g in select distinct r.rolname
             from pg_class c, aclexplode(c.relacl) x join pg_roles r on r.oid = x.grantee
            where c.oid = 'public.public_curriculum'::regclass
              and x.privilege_type = 'SELECT' and x.grantee <> c.relowner loop
    execute format('grant execute on function public._cycle_week_for_date(date, integer, date) to %I', g);
  end loop;
end $$;

-- ---------------------------------------------------------------- view
-- Same columns, same order, same types. Only the date (Sydney, not UTC) and the length rule for
-- a 0 length (18, as the app and the TV do; was 1) change.
create or replace view public.public_curriculum as
 SELECT pw.unit_id,
    u.name AS unit_name,
    pw.week_index,
    pw.week_start,
    pw.theme,
    pw.programs,
    pw.fundamentals,
    pw.mixed,
    pw.advanced,
    pw.kids,
    pw.stand_up,
    pw.ground,
    public._cycle_week_for_date(u.cycle_anchor_date, u.cycle_length_weeks,
                                (now() AT TIME ZONE 'Australia/Sydney')::date) AS cycle_week,
        CASE
            WHEN u.cycle_anchor_date IS NULL THEN false
            ELSE pw.week_index = public._cycle_week_for_date(u.cycle_anchor_date, u.cycle_length_weeks,
                                                             (now() AT TIME ZONE 'Australia/Sydney')::date)
        END AS is_current_week
   FROM programme_weeks pw
     JOIN units u ON u.id = pw.unit_id
  ORDER BY pw.week_index;

-- ---------------------------------------------------------------- postflight
do $$
declare
  r      pre207;
  v_def  text;
  v_bad  text;
begin
  select * into r from pre207;
  if (select c.relacl::text from pg_class c where c.oid = 'public.public_curriculum'::regclass) is distinct from r.acl
     or (select c.relowner from pg_class c where c.oid = 'public.public_curriculum'::regclass) <> r.relowner then
    raise exception '207 postflight: public_curriculum grants or owner changed';
  end if;

  v_def := pg_get_viewdef('public.public_curriculum'::regclass);
  if v_def ~* 'current_date' or v_def !~ 'Australia/Sydney' or v_def !~ '_cycle_week_for_date' then
    raise exception '207 postflight: public_curriculum definition is not the 207 one';
  end if;

  if not exists (select 1 from pg_proc p
                  where p.oid = to_regprocedure('public._cycle_week_for_date(date, integer, date)')
                    and p.proowner = 'postgres'::regrole and not p.prosecdef and p.provolatile = 'i'
                    and p.proconfig = array['search_path=""']
                    and pg_get_function_result(p.oid) = 'integer'
                    and md5(p.prosrc) = 'cdf9e9b8854c7fca3c92f0340e659240') then
    raise exception '207 postflight: _cycle_week_for_date owner/security/volatility/search_path/body not as expected';
  end if;

  -- EXECUTE: exactly the roles that can SELECT the view (besides the owner); PUBLIC never.
  select string_agg(coalesce(nullif(x.grantee, 0)::regrole::text, 'PUBLIC'), ',') into v_bad
    from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
   where p.oid = 'public._cycle_week_for_date(date, integer, date)'::regprocedure
     and x.privilege_type = 'EXECUTE' and x.grantee <> p.proowner
     and x.grantee not in (select y.grantee from pg_class c, aclexplode(c.relacl) y
                            where c.oid = 'public.public_curriculum'::regclass and y.privilege_type = 'SELECT');
  if v_bad is not null then
    raise exception '207 postflight: EXECUTE on _cycle_week_for_date held by roles that cannot read the view: %', v_bad;
  end if;
  if exists (select 1 from pg_class c, aclexplode(c.relacl) y
              where c.oid = 'public.public_curriculum'::regclass and y.privilege_type = 'SELECT'
                and y.grantee <> c.relowner
                and not has_function_privilege(y.grantee, 'public._cycle_week_for_date(date, integer, date)', 'EXECUTE')) then
    raise exception '207 postflight: a role that can read the view cannot execute _cycle_week_for_date';
  end if;

  raise notice '207 applied (Sydney date %, UTC date %)',
    (now() at time zone 'Australia/Sydney')::date, (now() at time zone 'UTC')::date;
end $$;

commit;
