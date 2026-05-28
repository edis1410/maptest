-- ===========================================================================
-- maptest -- PowerSync slot monitoring + free-tier safety net
-- ===========================================================================
-- The previous Supabase project was killed by an inactive `powersync`
-- replication slot retaining ~2 GB of WAL until the disk filled up and
-- Postgres refused new connections.
--
-- This file installs three layers of defense, all in pure SQL with no
-- elevated privileges required (works on Supabase free tier where
-- `alter system` is blocked):
--
--   1. Visibility:
--        * `_powersync_slot_status` view -- ad-hoc inspection
--        * `_powersync_alerts` table   -- append-only log
--   2. Detection:
--        * `check_powersync_slot_health()` -- writes alerts when WAL
--          retention crosses 50 MB warning / 150 MB critical, or when the
--          slot is inactive, or when wal_status = 'lost'.
--   3. Auto-recovery (THE actual free-tier safety net):
--        * `enforce_powersync_wal_cap()` -- HARD CAP. If the slot has
--          retained more than 150 MB of WAL, this function terminates the
--          replication connection (if any) and drops the slot. Postgres
--          then frees the WAL and the database is safe. PowerSync will
--          reconnect, fail to find its slot, and need a manual
--          "Reset Sync Bucket Storage" before sync resumes.
--        * `recover_powersync_slot_if_lost()` -- in case Postgres ever
--          DOES enforce its own cap (when defense A in
--          free_tier_hardening.sql is active), drop the carcass.
--
-- All three jobs run every 5 minutes via pg_cron.
--
-- pg_cron must be enabled first:
--   Supabase Dashboard -> Database -> Extensions -> pg_cron -> Enable.
-- ===========================================================================

create extension if not exists pg_cron;

-- ---------------------------------------------------------------------------
-- View: at-a-glance slot status
-- ---------------------------------------------------------------------------
create or replace view public._powersync_slot_status as
select
  slot_name,
  active,
  active_pid,
  wal_status,
  pg_size_pretty(
    pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)
  ) as retained_wal_pretty,
  pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) as retained_wal_bytes,
  confirmed_flush_lsn,
  restart_lsn
from pg_replication_slots
where slot_name like 'powersync%';

comment on view public._powersync_slot_status is
  'Run `select * from _powersync_slot_status;` to inspect the PowerSync replication slot. active=true and a small retained_wal_bytes means healthy.';

-- ---------------------------------------------------------------------------
-- Alert log
-- ---------------------------------------------------------------------------
create table if not exists public._powersync_alerts (
  id                  bigserial primary key,
  alerted_at          timestamptz not null default now(),
  slot_name           text not null,
  active              boolean not null,
  wal_status          text,
  retained_wal_bytes  bigint not null,
  notes               text
);

create index if not exists _powersync_alerts_alerted_at_idx
  on public._powersync_alerts (alerted_at desc);

revoke all on public._powersync_alerts from anon, authenticated;
revoke all on public._powersync_slot_status from anon, authenticated;

-- ---------------------------------------------------------------------------
-- Health check (visibility only -- never modifies anything)
-- ---------------------------------------------------------------------------
create or replace function public.check_powersync_slot_health()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  rec record;
  warn_threshold_bytes bigint :=  50 * 1024 * 1024;
  crit_threshold_bytes bigint := 150 * 1024 * 1024;
  reason text;
begin
  for rec in
    select
      slot_name,
      active,
      wal_status,
      pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) as retained_bytes
    from pg_replication_slots
    where slot_name like 'powersync%'
  loop
    reason := null;

    if rec.wal_status = 'lost' then
      reason := 'wal_status=lost (slot is dead; will be cleaned up by recover_powersync_slot_if_lost)';
    elsif rec.retained_bytes > crit_threshold_bytes then
      reason := format('CRITICAL retained WAL %s (>%s) -- enforce_powersync_wal_cap will drop this slot',
        pg_size_pretty(rec.retained_bytes),
        pg_size_pretty(crit_threshold_bytes));
    elsif not rec.active then
      reason := 'slot inactive (PowerSync not consuming) -- WAL will accumulate';
    elsif rec.retained_bytes > warn_threshold_bytes then
      reason := format('warning: retained WAL %s exceeds %s',
        pg_size_pretty(rec.retained_bytes),
        pg_size_pretty(warn_threshold_bytes));
    end if;

    if reason is not null then
      insert into public._powersync_alerts
        (slot_name, active, wal_status, retained_wal_bytes, notes)
      values
        (rec.slot_name, rec.active, rec.wal_status, rec.retained_bytes, reason);

      raise warning
        'PowerSync slot % unhealthy: %', rec.slot_name, reason;
    end if;
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- Auto-drop: slot Postgres has already given up on
-- ---------------------------------------------------------------------------
-- Only fires on `wal_status = 'lost'`. The slot is unusable at that point,
-- so dropping it is safe -- nothing useful is being lost.

create or replace function public.recover_powersync_slot_if_lost()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  rec record;
begin
  for rec in
    select slot_name
    from pg_replication_slots
    where slot_name like 'powersync%'
      and wal_status = 'lost'
  loop
    perform pg_drop_replication_slot(rec.slot_name);

    insert into public._powersync_alerts
      (slot_name, active, wal_status, retained_wal_bytes, notes)
    values
      (rec.slot_name, false, 'lost', 0,
       'AUTO-RECOVERED: dropped lost slot. PowerSync needs Reset Sync Bucket Storage before it will resume.');

    raise warning
      'AUTO-RECOVERED PowerSync slot % (was wal_status=lost). PowerSync needs a manual reset.', rec.slot_name;
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- Auto-cap: SOFTWARE replacement for max_slot_wal_keep_size
-- ---------------------------------------------------------------------------
-- This is the actual safety net on free tier. If the slot has retained
-- more than 150 MB:
--   1. Terminate the replication backend (if any) so we can drop the slot.
--      Without termination, pg_drop_replication_slot returns an error for
--      active slots.
--   2. Drop the slot. The retained WAL is no longer pinned and will be
--      reclaimed at the next checkpoint (which Postgres triggers
--      automatically every few minutes; there's no SQL-level way to
--      force it without superuser).
--   3. Log to _powersync_alerts so you know to reset PowerSync.
--
-- Why drop instead of just terminating: terminating only makes PowerSync
-- reconnect, and on reconnect it would pick up the same slot and still
-- not be able to drain it. Dropping is the only thing that frees disk
-- space.
--
-- Why 150 MB and not 50 MB: we want the warning threshold (50 MB) to
-- give you a chance to fix the underlying error in PowerSync before the
-- nuclear option fires. 100 MB of margin between warning and drop is
-- enough on a 1 GB disk while still leaving 5-10 minutes of breathing
-- room at the top end.

create or replace function public.enforce_powersync_wal_cap()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  rec record;
  hard_cap_bytes bigint := 150 * 1024 * 1024;
  terminated boolean;
begin
  for rec in
    select
      slot_name,
      active,
      active_pid,
      wal_status,
      pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) as retained_bytes
    from pg_replication_slots
    where slot_name like 'powersync%'
      and pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) > hard_cap_bytes
  loop
    terminated := false;
    if rec.active and rec.active_pid is not null then
      begin
        perform pg_terminate_backend(rec.active_pid);
        terminated := true;
      exception when others then
        -- If we can't terminate (permission denied, backend already gone)
        -- fall through and let pg_drop_replication_slot complain. Logged
        -- below.
        null;
      end;
    end if;

    begin
      perform pg_drop_replication_slot(rec.slot_name);

      insert into public._powersync_alerts
        (slot_name, active, wal_status, retained_wal_bytes, notes)
      values
        (rec.slot_name, rec.active, rec.wal_status, rec.retained_bytes,
         format('AUTO-DROPPED by software cap: retained %s > %s%s. PowerSync needs Reset Sync Bucket Storage.',
                pg_size_pretty(rec.retained_bytes),
                pg_size_pretty(hard_cap_bytes),
                case when terminated then ' (active connection terminated first)' else '' end));

      raise warning
        'AUTO-DROPPED PowerSync slot % at %s retained WAL. PowerSync needs a manual reset.',
        rec.slot_name, pg_size_pretty(rec.retained_bytes);

    exception when others then
      insert into public._powersync_alerts
        (slot_name, active, wal_status, retained_wal_bytes, notes)
      values
        (rec.slot_name, rec.active, rec.wal_status, rec.retained_bytes,
         format('AUTO-DROP FAILED at %s retained: %s. Will retry next run; intervene manually if disk pressure is critical.',
                pg_size_pretty(rec.retained_bytes), SQLERRM));

      raise warning
        'AUTO-DROP FAILED for PowerSync slot %: %', rec.slot_name, SQLERRM;
    end;
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- Schedule: every 5 minutes
-- ---------------------------------------------------------------------------
do $$
begin
  perform cron.unschedule('powersync-slot-health')
    from cron.job where jobname = 'powersync-slot-health';
  perform cron.unschedule('powersync-slot-recover')
    from cron.job where jobname = 'powersync-slot-recover';
  perform cron.unschedule('powersync-slot-enforce-cap')
    from cron.job where jobname = 'powersync-slot-enforce-cap';
exception when undefined_function or undefined_table then
  null;
end $$;

select cron.schedule(
  'powersync-slot-health',
  '*/5 * * * *',
  $$select public.check_powersync_slot_health()$$
);

select cron.schedule(
  'powersync-slot-recover',
  '*/5 * * * *',
  $$select public.recover_powersync_slot_if_lost()$$
);

select cron.schedule(
  'powersync-slot-enforce-cap',
  '*/5 * * * *',
  $$select public.enforce_powersync_wal_cap()$$
);

-- ---------------------------------------------------------------------------
-- Verify install
-- ---------------------------------------------------------------------------
-- Should show three active rows.
select jobname, schedule, active
from cron.job
where jobname like 'powersync-%'
order by jobname;

-- ---------------------------------------------------------------------------
-- How to react when an alert fires
-- ---------------------------------------------------------------------------
-- 1. Recent alerts:
--      select * from _powersync_alerts order by alerted_at desc limit 20;
-- 2. Slot details right now:
--      select * from _powersync_slot_status;
-- 3. Open PowerSync Cloud -> Diagnostics -> Errors. Fix the underlying
--    sync-stream error, otherwise the slot will just refill and get
--    auto-dropped again.
-- 4. If the latest alert says AUTO-DROPPED or AUTO-RECOVERED, the safety
--    net fired and Postgres saved itself. PowerSync now needs:
--      a. PowerSync Cloud -> Pause Instance
--      b. PowerSync Cloud -> Reset Sync Bucket Storage
--      c. PowerSync Cloud -> Resume Instance
--    Until you do this, no data syncs from Supabase to clients.
-- ===========================================================================
