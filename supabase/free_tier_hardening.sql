-- ===========================================================================
-- maptest -- Free-tier hardening for Supabase + PowerSync
-- ===========================================================================
-- THIS FILE IS DOCUMENTATION + VERIFICATION QUERIES, NOT RUNNABLE AS-IS.
--
-- On Supabase free tier, regular `alter system set ...` is blocked:
--   ERROR: 42501: permission denied to set parameter ...
-- and you also can't run multiple `alter system` statements as a script:
--   ERROR: 25001: ALTER SYSTEM cannot run inside a transaction block
--
-- So we use TWO complementary defenses:
--
--   A) (preferred) Set the params via Supabase Dashboard if your project
--      exposes the option. This pushes the cap into Postgres itself.
--
--   B) (always-on backup) The `enforce_powersync_wal_cap()` function in
--      `monitoring.sql` runs every 5 minutes and drops any `powersync*`
--      slot retaining more than 150 MB. This is a software-level
--      replacement for `max_slot_wal_keep_size` that requires no
--      elevated privileges and works on free tier.
--
-- You should always run `monitoring.sql` (defense B). Trying defense A as
-- well is belt-and-suspenders.
-- ===========================================================================


-- ---------------------------------------------------------------------------
-- DEFENSE A: try the Supabase dashboard
-- ---------------------------------------------------------------------------
-- 1. Supabase Dashboard -> Project Settings -> Database -> Configuration
--    (sometimes labeled "Custom Postgres Config" or "Database Settings").
-- 2. Add these key/value pairs if the UI lets you:
--
--      max_slot_wal_keep_size = 200MB
--      wal_keep_size          = 64MB
--      log_min_messages       = warning
--
-- 3. Click Save. Reload happens automatically (no restart needed).
-- 4. Verify with the query at the bottom of this file. If
--    `max_slot_wal_keep_size` shows `-1` (the default) it didn't take and
--    you're relying on defense B. That's fine -- defense B is sufficient
--    on its own.
--
-- If your free-tier project doesn't expose Custom Postgres Config in the
-- dashboard, skip defense A entirely. Don't waste time on a Supabase
-- support ticket for free-tier config changes -- they typically only
-- apply to paid plans.


-- ---------------------------------------------------------------------------
-- VERIFICATION (safe to run any time)
-- ---------------------------------------------------------------------------
-- Run this select on its own (highlight only this statement in SQL
-- Editor and run). It tells you which defense is actually active.

select
  name,
  setting,
  unit,
  source,
  case
    when name = 'max_slot_wal_keep_size' and setting::int > 0
      then 'OK -- defense A active (Postgres-enforced cap)'
    when name = 'max_slot_wal_keep_size' and setting::int <= 0
      then 'NOT SET -- relying on defense B in monitoring.sql'
    else 'informational'
  end as status
from pg_settings
where name in (
  'max_slot_wal_keep_size',
  'wal_keep_size',
  'log_min_messages',
  'log_min_error_statement',
  'log_statement'
)
order by name;
