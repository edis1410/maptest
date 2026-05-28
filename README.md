# maptest

Flutter disc-golf map demo with offline-first sync via PowerSync + Supabase.

## Setup

1. Copy `env.example.json` to `env.json` and fill in the five values
   (`ACCESS_TOKEN`, `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `POWERSYNC_URL`,
   `POWERSYNC_DEV_TOKEN`). `env.json` is gitignored.
2. `flutter pub get`

## Run

From the terminal:

```bash
flutter run --dart-define-from-file=env.json
```

From VS Code / Cursor: just press F5 — the launch config in
`.vscode/launch.json` already passes `--dart-define-from-file=env.json`.

From Android Studio / IntelliJ: edit your run configuration's
"Additional run args" and add `--dart-define-from-file=env.json`.

## Offline-first test

Tap any course pin -> "Score a round" -> save. The write goes into the local
PowerSync SQLite first and is mirrored to Supabase. Toggle airplane mode and
save more rounds; they queue locally. Re-enable network and the sync-status
pill flips to "Uploading..." then "Synced with Supabase".

## Create a course

The home bottom sheet has a "Create course" button. It opens a full-screen
map where each tap drops the next hole marker (tap once for the green
numbered start, tap again for the red end). "Add hole" advances to the next
hole number; "Undo" rolls back the most recent point. Save writes the course
plus its holes through PowerSync.

### Backend setup

The Supabase + PowerSync setup is fully scripted -- see
[`SETUP.md`](SETUP.md) for the runbook. The source-of-truth files live
under [`supabase/`](supabase/):

- [`supabase/schema.sql`](supabase/schema.sql) -- tables, RLS, the
  `powersync` publication, and a dedicated `powersync` Postgres role
- [`supabase/free_tier_hardening.sql`](supabase/free_tier_hardening.sql) --
  caps WAL retention so a stuck PowerSync slot can't fill a free-tier disk
- [`supabase/monitoring.sql`](supabase/monitoring.sql) -- pg_cron job that
  alerts on a stalled replication slot and auto-drops it if Postgres has
  marked it `lost`
- [`supabase/sync-rules.yaml`](supabase/sync-rules.yaml) -- PowerSync
  sync-streams config (paste into PowerSync Cloud)

Never edit tables through the dashboard UI -- the previous project died of
a misconfigured replication slot that retained 2 GB of WAL until Postgres
refused connections, and there was no source of truth to recover from.
