# Supabase + PowerSync setup runbook (free tier)

Follow this top-to-bottom when standing up a fresh Supabase project for
maptest. The previous project died because the `powersync` replication slot
went inactive and quietly retained ~2 GB of WAL until the disk filled up
and Postgres refused all connections. Every step below exists to either
prevent that failure mode or make Postgres self-heal from it.

> All SQL lives in `supabase/`. Treat it as the source of truth -- never
> hand-edit tables in the dashboard, or the next person (you, in three
> months) won't know what state the project is in.

## How free-tier safety works (read this first)

Free-tier Supabase blocks `alter system`, so we can't ask Postgres itself
to enforce `max_slot_wal_keep_size`. Instead a pg_cron job acts as a
software-level replacement:

```
slot stalls
  -> WAL grows
  -> pg_cron sees retained WAL > 150 MB
  -> enforce_powersync_wal_cap() terminates the connection + drops the slot
  -> WAL is freed at next checkpoint
  -> next PowerSync connect creates a fresh slot + re-snapshots
```

End result: the database **never** runs out of disk because of PowerSync.
Worst case is "PowerSync needs a manual reset (Reset Sync Bucket Storage)
and re-snapshot", which for this app's data volume takes seconds.

---

## 1. Create the Supabase project

- Region: closest to you and to your PowerSync Cloud region.
- Plan: free. Default disk (1 GB) is fine because of the safety net below.
- Save the database password in a password manager.

## 2. Apply the schema

Open **SQL Editor -> New query**.

1. Pick a strong password for the dedicated `powersync` Postgres role and
   set it as a session variable:

   ```sql
   set powersync.role_password = '<paste-strong-random-password-here>'; powersync
   ```

2. Paste the entire contents of [`supabase/schema.sql`](supabase/schema.sql)
   into the **same** query window (so the `set` above is still in scope)
   and run it. Idempotent -- safe to re-run.

3. Verify:

   ```sql
   select relname,
          case relreplident when 'f' then 'full' else relreplident::text end
       as replica_identity
     from pg_class
    where relname in ('rounds','scores','courses','holes');

   select * from pg_publication_tables where pubname = 'powersync';

   select rolname, rolreplication, rolcanlogin, rolbypassrls
     from pg_roles where rolname = 'powersync';
   ```

   All four tables must show `full`, all four must appear in the
   publication, and the `powersync` role row must show `rolreplication = t`
   AND `rolbypassrls = t`.

   `BYPASSRLS` is required because the `powersync` role consumes
   replication on behalf of all users at once -- without it, every
   owner-scoped RLS policy filters its reads to zero and clients get
   nothing. PowerSync logs `PSYNC_S1145` warnings if you forget it. See
   the comment block in `schema.sql` for why this is safe.

## 3. Install monitoring + safety net (REQUIRED on free tier)

This is the step that prevents recurrence.

In the dashboard: **Database -> Extensions** -> enable `pg_cron`.

Then in **SQL Editor**, run [`supabase/monitoring.sql`](supabase/monitoring.sql).
It installs:

- `_powersync_slot_status` view
- `_powersync_alerts` append-only log
- `check_powersync_slot_health()` -- writes alerts (every 5 min)
- `recover_powersync_slot_if_lost()` -- drops slots Postgres has marked
  `wal_status = 'lost'` (every 5 min)
- **`enforce_powersync_wal_cap()`** -- the actual safety net: drops any
  slot retaining more than 150 MB of WAL (every 5 min)

The bottom of `monitoring.sql` ends with a verification query. You should
see **three active rows**:

| jobname                    | schedule    | active |
|----------------------------|-------------|--------|
| powersync-slot-enforce-cap | `*/5 * * * *` | t      |
| powersync-slot-health      | `*/5 * * * *` | t      |
| powersync-slot-recover     | `*/5 * * * *` | t      |

If you don't see all three, pg_cron probably wasn't enabled before the
script ran. Enable it and re-run the file.

## 4. Optional: belt-and-suspenders Postgres-level cap

[`supabase/free_tier_hardening.sql`](supabase/free_tier_hardening.sql) is
documentation-only -- it explains how to optionally also set
`max_slot_wal_keep_size` via Supabase Dashboard -> Project Settings ->
Database -> Configuration. If your free-tier project exposes that panel,
adding `max_slot_wal_keep_size = 200MB` there gives you a second layer of
defense at the Postgres level.

If your dashboard doesn't expose it, skip this step entirely. The
software cap from step 3 is sufficient on its own.

## 5. Connect PowerSync Cloud

1. **Edit Database Connection** -- enter the Supabase URI but change the
   user from `postgres` to `powersync` and use the password you set in
   step 2.1. SSL Mode: `verify-full`. **Do not connect as `postgres`.**

2. **Sync Rules** -- paste [`supabase/sync-rules.yaml`](supabase/sync-rules.yaml)
   and deploy. The version card must say **Active**, not **Error**. If it
   says Error, open the Diagnostics tab and paste the message somewhere
   you can refer back to it -- a sync-rules error is exactly what stalls
   the slot, so don't let the project sit in this state.

3. **Auth** -- "Use Supabase Auth" + paste your project's legacy JWT
   secret (Supabase Dashboard -> Project Settings -> API -> JWT Secret).

## 5b. Enable anonymous sign-ins in Supabase Auth

The maptest identity model is "every device gets its own anonymous
Supabase user" -- see `lib/powersync/database.dart` and
`lib/powersync/supabase_connector.dart`. New Supabase projects ship with
anonymous sign-ins **disabled by default**, so without this the app
fails on first launch with:

```
Anonymous sign-in failed; PowerSync will stay disconnected:
AuthApiException(message: Anonymous sign-ins are disabled,
statusCode: 422, code: anonymous_provider_disabled)
```

To fix: Supabase Dashboard -> **Authentication -> Sign In / Providers**
-> find **Anonymous Sign-Ins** -> toggle on -> Save.

## 6. (Optional) Manual disk-usage check

Current Supabase no longer exposes a configurable disk-usage alert in the
dashboard. The pg_cron monitor from step 3 is your primary safety net and
does not depend on any Supabase UI feature.

If you want a manual eyeball check now and then:

- **Dashboard -> click your org name (top-left) -> Usage** -- shows
  "Disk Size" across all projects in the org.
- Free-tier Supabase also sends automatic emails to the account email
  address when disk approaches the limit (~75% / 90%). These aren't
  configurable -- they just happen.

For a real third-tripwire, Supabase exposes a Prometheus-compatible
[Metrics API](https://supabase.com/docs/guides/monitoring-troubleshooting/metrics)
that you can plumb into Grafana / Datadog. Skip this on free tier --
you'd be paying for the monitoring stack to monitor a free database.

## 6b. Sanity-check Service Status (don't get spooked)

On the project home page Supabase shows a Service Status card listing
every service it provisions for you, regardless of whether you use it.
For maptest, only THREE matter:

| Service     | Used? | What it does for us                              |
|-------------|-------|--------------------------------------------------|
| Database    | yes   | Postgres -- everything                           |
| Auth        | yes   | Anonymous sign-in for the per-device user        |
| REST / API  | yes   | Where PowerSync uploads land (PostgREST)         |
| Realtime    | no    | PowerSync uses its own realtime channel          |
| Storage     | no    | We don't upload files                            |
| Functions   | no    |                                                  |

Storage in particular often shows "Unhealthy" on fresh free-tier projects
even when its `/health` endpoint is returning 200 to every probe -- it's
a known cosmetic glitch in the dashboard. Since we don't use Storage, it
cannot affect this app. Only investigate if Database, Auth, or REST go
unhealthy.

## 7. Update the Flutter env

In `env.json` (gitignored -- see `env.example.json`), update:

- `SUPABASE_URL`
- `SUPABASE_ANON_KEY`
- `POWERSYNC_URL`

Run: `flutter run --dart-define-from-file=env.json`. Sign in, save a
round, confirm "Synced".

---

## Operational checks

**Daily-ish (free tier deserves more attention than paid):**

- `select * from _powersync_slot_status;` -- `active=true` and tiny
  `retained_wal_pretty` means healthy
- `select * from _powersync_alerts where alerted_at > now() - interval '1 day' order by alerted_at desc;` -- empty is good

**If the latest alert says `AUTO-DROPPED` or `AUTO-RECOVERED`:**

The safety net fired and the database saved itself. PowerSync's slot is
gone and it can't sync until you reset it:

1. PowerSync Cloud -> Pause Instance
2. PowerSync Cloud -> Reset Sync Bucket Storage
3. PowerSync Cloud -> Resume Instance
4. Watch Diagnostics for the underlying error and fix it -- the slot will
   just refill and get dropped again otherwise.

**If alerts are firing regularly without auto-recovery (i.e. early warnings):**

Don't ignore them on free tier -- you have minutes-to-hours of headroom,
not days. Open PowerSync Cloud -> Diagnostics, find the failing sync
stream, fix the schema mismatch (or whatever it is), and the slot will
drain on its own.

## What's actively defended against

| Failure mode                                 | Defense                                             |
|----------------------------------------------|-----------------------------------------------------|
| Sync rules drift from table schema           | Both checked in next to each other in `supabase/`   |
| Connecting as `postgres` (no clean recovery) | Dedicated `powersync` role with min grants          |
| Slot retention fills disk                    | `enforce_powersync_wal_cap()` drops slot at 150 MB  |
| Postgres marks slot `lost`                   | `recover_powersync_slot_if_lost()` drops the carcass|
| Silent stall going unnoticed                 | pg_cron alerter every 5 min + Supabase auto-emails  |
| Forgetting how the project is configured     | This file + everything as SQL in the repo           |
