# PowerSync + Supabase — Implementation Guide

A reference for how I wired PowerSync into a Supabase-backed Flutter app, what
the moving parts actually do, and the operational footguns I've already stepped on. 
Written so anyone can bring up a working offline-first sync layer without re-deriving the lessons.

If you only have 5 minutes: read **"Mental model"** and **"Adding a new synced table — checklist"**. 
Everything else is depth/troubleshooting.

---

## Why PowerSync

PowerSync is a sync engine that gives every device a **local SQLite mirror**
of the rows it's allowed to see, plus a durable **upload queue** for local writes. 
The app reads and writes SQLite. The network is an implementation detail.

You use it when:

- The app must keep working offline for non-trivial periods.
- You want near-real-time updates pushed to clients without polling.
- You want the same query language (SQL) on device and server.
- Your data is naturally partitioned per user / per tenant.

You probably don't need it when:

- Writes are rare and reads can tolerate network latency (a plain REST cache
  is simpler).
- Data is global / shared by everyone with no per-user scoping (PowerSync
  works, but sync rules add ceremony you don't need).
- You need strict server-side validation on every write (PowerSync uses
  last-write-wins by default; you have to layer your own logic).

---

## Mental model

```
                          downstream (replication)
   ┌──────────────┐    ──────────────────────────►    ┌─────────────────┐    ────────►    ┌───────────────┐
   │  Supabase    │                                   │  PowerSync Cloud│                 │  Device       │
   │  (Postgres)  │                                   │  (broker)       │                 │  Local SQLite │
   │              │    ◄──────────────────────────    │                 │    ◄────────    │  + CRUD queue │
   └──────────────┘    upstream (PostgREST upsert)    └─────────────────┘                 └───────────────┘
```

Two independent paths:

- **Downstream (read)** uses **Postgres logical replication**. PowerSync
  Cloud subscribes to a Postgres publication and consumes the change stream
  once. It then fans changes out per device according to your **sync rules**,
  materializing each device's slice into SQLite.

- **Upstream (write)** uses **regular PostgREST**. Local writes land in
  SQLite immediately and append to a persistent CRUD queue. A connector you
  write drains the queue by calling `supabase.from(table).upsert(...)` etc.,
  re-authenticated with the user's JWT, and RLS policies validate the write
  server-side. The change then flows back down through the replication path
  to every device that has the row in scope, including the originator.

The replication mechanism is what most people mean when they say "PowerSync
replication" — it's the *download* half. Uploads are just HTTP.

---

## Required Postgres setup

PowerSync's replication consumer needs three things on the Postgres side.
Forgetting any one breaks sync silently (often with a slow WAL growth that
eventually fills the disk — see "Operational gotchas").

### 1. `REPLICA IDENTITY FULL` on every synced table

```sql
alter table public.<table> replica identity full;
```

Postgres's default is to emit only the primary key on UPDATE/DELETE. PowerSync
needs every column on the **old** row so it can decide which users' SQLite
mirrors are affected (typically by reading the `owner_id`/tenant column of
the old row). Without `REPLICA IDENTITY FULL`, deletes and partition-key
updates silently fail to propagate.

### 2. A dedicated publication

```sql
drop publication if exists powersync;
create publication powersync for table
  public.t1,
  public.t2,
  public.t3;
```

A publication is "the set of tables whose changes Postgres emits on its
replication slot." Always list tables explicitly. **Do not** use
`FOR ALL TABLES` — that pulls in `storage.objects`, `auth.*`, future
unrelated tables, etc., and is the most common cause of mysterious sync
errors.

When you add a new synced table later you can `alter publication powersync
add table public.<table>` rather than recreating it.

### 3. A dedicated `powersync` Postgres role with `REPLICATION` privilege

```sql
create role powersync with login replication password '<strong>';
grant usage on schema public to powersync;
grant select on public.t1, public.t2, public.t3 to powersync;
alter role powersync bypassrls;
```

Three rules that look optional but aren't:

- **Connect PowerSync to Postgres as this role, not as `postgres`.**
  `postgres` is unconstrained — if sync corrupts the replication slot, it
  can fill WAL until the database is unrecoverable. The `powersync` role
  only has `SELECT` + `REPLICATION`, so the blast radius of any bug or
  misconfiguration is much smaller, and you can drop/recreate the role
  without affecting your application user.
- **`BYPASSRLS` is required.** The role consumes replication on behalf of
  every end user. It has no `auth.uid()`, so without `BYPASSRLS` your
  owner-scoped RLS policies would filter its reads to zero rows and clients
  would receive nothing. Safe because the role only has `SELECT` on the
  named tables — there's no path from a client to this identity.
- **Grant on specific tables, not `ALL TABLES`.** This pairs with the
  explicit publication: a new table can't accidentally start syncing.

---

## Sync rules — the download filter

Logical replication delivers every change for every user to PowerSync Cloud.
That's far too much for a phone. **Sync rules** are SQL queries PowerSync
runs server-side, per device, using the user's JWT, to materialize the
slice of data each device should hold.

`sync-rules.yaml` (deployed via PowerSync Cloud's dashboard):

```yaml
config:
  edition: 3

streams:
  my_records:
    auto_subscribe: true
    queries:
      - SELECT id, owner_id, col_a, col_b, created_at
        FROM records
        WHERE owner_id = auth.user_id()
```

Conventions we've found pay off:

- **One stream per table.** Easier to debug, easier to grant/revoke.
- **Always scope by `owner_id = auth.user_id()`** (or your tenant column).
  This is what makes sync per-user.
- **Column list must match exactly across three places**: the Postgres
  table, the local Dart schema, and the stream's `SELECT`. A mismatch is
  the second most common sync-error class after publication misconfigs.
- **`auto_subscribe: true`** is what makes the stream pulled implicitly when
  a device connects with a valid JWT. Set to `false` only if you want a
  device to opt in manually.

---

## RLS — the upload validator

Sync rules govern the *download* path. The *upload* path goes through
PostgREST as the end-user's JWT, so the same scoping must be enforced
server-side via RLS:

```sql
alter table public.records enable row level security;

create policy records_owner_select on public.records
  for select using (owner_id = auth.uid());
create policy records_owner_insert on public.records
  for insert with check (owner_id = auth.uid());
create policy records_owner_update on public.records
  for update using (owner_id = auth.uid())
            with check (owner_id = auth.uid());
create policy records_owner_delete on public.records
  for delete using (owner_id = auth.uid());
```

Two reasons RLS is non-negotiable:

1. Without `select` policies, the upload connector's `upsert(... returning)`
   call gets an empty result back and the device can't reconcile the write
   locally.
2. Without `insert/update/with check`, a buggy or malicious client could
   write rows that the sync stream's `WHERE owner_id = auth.user_id()` would
   then refuse to deliver back — the device sees its own write disappear.

Keep the RLS predicate and the sync-rule `WHERE` clause structurally
identical. Drift between them produces "I wrote it, it saved, then it
vanished from my list."

---

## The local schema (Dart side)

`lib/powersync/schema.dart` mirrors the Postgres tables column-for-column.
PowerSync injects `id TEXT PRIMARY KEY` automatically, so you only declare
the rest:

```dart
const appSchema = Schema([
  Table('records', [
    Column.text('owner_id'),
    Column.text('col_a'),
    Column.integer('col_b'),
    Column.text('created_at'),
  ], indexes: [
    Index('records_owner_idx', [IndexedColumn.ascending('owner_id')]),
  ]),
]);
```

Rules:

- Columns must be a **subset** of what the sync-rules stream selects. If
  the stream emits a column that's not in the Dart table, PowerSync drops
  it silently. If the Dart table declares a column the stream doesn't emit,
  it just stays null forever. Both compile but cause confusing bugs.
- Indexes here are advisory for the local SQLite. Add them for any column
  you regularly filter on with `db.watch(...)`.
- All IDs (`id`, foreign keys) are TEXT/UUIDs — PowerSync doesn't model
  integer auto-IDs.

---

## Authentication

PowerSync's "Use Supabase Auth" mode validates each device's JWT against the
Supabase JWT secret. The connector's job is to keep a fresh JWT in hand.

A working pattern:

```dart
@override
Future<PowerSyncCredentials?> fetchCredentials() async {
  var session = supabase.auth.currentSession;
  if (session == null || session.isExpired) {
    try {
      await supabase.auth.refreshSession();
    } catch (_) {
      // Anonymous user revoked server-side, etc. Fall back rather than
      // blocking sync indefinitely.
      final res = await supabase.auth.signInAnonymously();
      session = res.session;
    }
    session ??= supabase.auth.currentSession;
  }
  if (session == null) return null;

  return PowerSyncCredentials(
    endpoint: powerSyncUrl,
    token: session.accessToken,
    userId: session.user.id,
    expiresAt: session.expiresAt == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(session.expiresAt! * 1000),
  );
}
```

Re-bind to auth lifecycle so sign-in/out reflows sync state:

```dart
auth.onAuthStateChange.listen((event) async {
  switch (event.event) {
    case AuthChangeEvent.signedOut:
      // CAUTION: see "disconnectAndClear" gotcha below.
      await db.disconnectAndClear();
      break;
    case AuthChangeEvent.signedIn:
    case AuthChangeEvent.tokenRefreshed:
      if (event.session != null && !db.connected) {
        await db.connect(connector: SupabaseConnector());
      }
      break;
    default: break;
  }
});
```

### Anonymous vs real users

Anonymous Supabase users are convenient for first-launch and demos, but:

- The server can reap unused anonymous users on a schedule, which leaves a
  device holding a JWT for a user that no longer exists. Refresh fails, and
  if you fall through to `signInAnonymously()` you've silently changed
  identity. Any rows the user already created locally now have an
  `owner_id` that doesn't match the new session.
- Anonymous users can't recover their data on a new device.

For real apps, require online sign-up + login on first launch. After
that, supabase_flutter persists the session to secure storage and the user
can stay offline for as long as the refresh-token TTL allows (default
~30 days inactivity, configurable in the Supabase dashboard).

---

## The upload connector

`SupabaseConnector.uploadData()` is called by PowerSync whenever there's
queued local work to flush:

```dart
@override
Future<void> uploadData(PowerSyncDatabase database) async {
  final transaction = await database.getNextCrudTransaction();
  if (transaction == null) return;

  final ownerId = supabase.auth.currentUser?.id;
  try {
    for (final op in transaction.crud) {
      final table = supabase.from(op.table);
      switch (op.op) {
        case UpdateType.put:
          await table.upsert({
            ...?op.opData,
            'id': op.id,
            'owner_id': ?ownerId,  // re-stamp defensively
          });
          break;
        case UpdateType.patch:
          await table.update(op.opData!).eq('id', op.id);
          break;
        case UpdateType.delete:
          await table.delete().eq('id', op.id);
          break;
      }
    }
    await transaction.complete();
  } catch (e) {
    // Rethrow → PowerSync retries after backoff. Never swallow.
    print('upload failed: $e');
    rethrow;
  }
}
```

Three rules:

- **Process the transaction as a unit.** Either all ops complete or you
  rethrow — partial completion will desync the queue.
- **Always rethrow on failure.** Swallowing makes PowerSync think the work
  is done and skip to the next transaction, permanently losing the failed
  one.
- **Re-stamp `owner_id` at upload time** as a defense in depth against UI
  code that forgets to set it. RLS will reject any mismatch anyway, but
  re-stamping makes the failure mode "write blocked" instead of "write
  silently mis-attributed."

---

## Adding a new synced table — checklist

Every new table requires edits in **four places**. Forgetting any one
produces a different flavor of broken. Land them as one commit.

1. **Postgres table + indexes** (`supabase/schema.sql`):
   - `create table ... (id uuid primary key, owner_id uuid not null references auth.users(id) on delete cascade, ...)`
   - Indexes for any column the device will filter on.

2. **RLS policies** (`supabase/schema.sql`):
   - `alter table ... enable row level security;`
   - Four owner-scoped policies (select / insert / update / delete) keyed on
     `owner_id = auth.uid()`. We do this in a `do $$ ... end $$` loop so
     every synced table picks up the same shape.

3. **Replication wiring** (`supabase/schema.sql`):
   - `alter table public.<new> replica identity full;`
   - Add to the `create publication powersync for table ...` list (or
     `alter publication powersync add table public.<new>` in a migration).
   - `grant select on public.<new> to powersync;`

4. **Sync stream** (`supabase/sync-rules.yaml`):
   - One stream block selecting every column you want on the device,
     scoped by `owner_id = auth.user_id()`.

5. **Local schema** (`lib/powersync/schema.dart`):
   - `Table('<new>', [Column.text('owner_id'), ...], indexes: [...])` —
     columns must match the sync-stream `SELECT` list exactly.

6. **Deployment**:
   - Run the SQL in Supabase SQL editor (or via migrations).
   - Paste the new `sync-rules.yaml` into PowerSync Cloud and deploy.
   - Hot-restart the app so it picks up the new local table.

Common mistakes:

- Forgetting step 3.1 → updates and deletes don't propagate, only inserts.
- Forgetting step 3.2 → table isn't in the publication, PowerSync logs
  `PSYNC_S1145` and the table never syncs.
- Forgetting step 3.3 → publication exists but the role can't read it,
  same symptom.
- Forgetting step 4 → table is in the publication, role can read it, but
  no stream means no device ever subscribes.
- Mismatched columns between 4 and 5 → columns are silently dropped or
  stay null forever.

---

## Operational gotchas

The ones that have actually bitten us or are guaranteed to bite eventually.

### 1. WAL growth on broken sync

If logical replication starts but PowerSync can't make progress (bad
publication, mismatched schema, deleted role), 
Postgres **retains every WAL segment from the slot position forward**. 
On a busy database this fills disk within hours. 
Supabase will eventually email you, but the only fix is to drop the 
replication slot or fix the underlying error and let PowerSync
catch up. This is why we run as a dedicated role and use an explicit
publication — both contain the blast radius.

Monitor: `pg_replication_slots.confirmed_flush_lsn` should track the head
within seconds. If it stalls, sync is broken.

### 2. `disconnectAndClear()` wipes the CRUD queue

In our `signedOut` handler:

```dart
case AuthChangeEvent.signedOut:
  await db.disconnectAndClear();
```

This deletes local SQLite **including queued-but-unsynced writes**. The
sign-out triggers are more numerous than they look:

- User taps a "Log out" button.
- Refresh token expires (default ~30 days inactivity).
- Admin deletes / disables the user.
- Anonymous user is reaped server-side.

If any of these fire while the queue is non-empty, the data is gone. The
mitigation is to check the queue first:

```dart
case AuthChangeEvent.signedOut:
  final pending = await db.getNextCrudTransaction();
  if (pending != null) {
    await db.disconnect(); // keep local data, stop syncing
    // surface a banner: "Sign in again to upload N pending changes"
  } else {
    await db.disconnectAndClear();
  }
```

### 3. First-launch-offline lockout

If the very first app launch happens with no network, anonymous sign-in
fails, `currentUser` is null, and every save path that gates on a user id
refuses to write. The local SQLite is fine and would accept the row — it's
the app code blocking it.

Two ways out:

- **Require online for sign-up/login** (cleanest). After that, the session
  is persisted and offline launches work fine.
- If you want offline-first from launch, allow saves with a sentinel
  `owner_id` and re-stamp at upload time — but then you have to deal with
  the rows showing up in scoped queries before the user has an identity.

### 4. In-memory state isn't durable until it hits SQLite

Anything held only in widget state (in-progress forms, draft records, a
multi-step flow's intermediate values) is **not** protected by PowerSync.
The OS will reclaim backgrounded Flutter activities, the device will run
out of battery mid-session, the user will accidentally back-gesture out of
a screen. Persist in-progress state to SQLite incrementally (and let
PowerSync sync it) if the session can plausibly last more than a few
minutes.

### 5. Column drift across the four sources of truth

Postgres table, RLS policies, publication, sync-rules `SELECT`, Dart
`Table(...)`. Any drift produces silent breakage. Code-review checklist:
when reviewing a schema PR, eyeball the column list in all five places
side-by-side.

### 6. No real conflict resolution

PowerSync uses **last-write-wins** by primary key. If two devices both
edit the same row offline, the later upload overwrites the earlier one.
For independent records (one user's score sheet, etc.) this is fine. For
collaboratively-edited documents you have to model concurrency yourself —
e.g. event-sourced append-only tables, vector clocks, CRDTs in JSONB. Plan
for this **before** picking PowerSync if your data model demands it.

### 7. Logical replication is single-master

PowerSync replicates *from* one Postgres. You can't have two Postgres
primaries feeding the same sync stream. Multi-region read replicas of
Supabase work fine for reads, but writes must converge on one primary.

---

## Offline-first design guidelines

- **Treat the network as latency, not a gate.** Every user-facing save
  should land in SQLite first, sync second. Spinners on save buttons are an
  anti-pattern; you've already saved.
- **Persist drafts.** Any multi-step flow ≥ ~30s should write progressive
  state to SQLite, not hold it in widget state.
- **Surface sync status, not save status.** Users care about "is my data
  uploaded?", not "did the form submit?" A small chip showing
  `Synced / Pending N changes / Offline / Sync error · will retry` is the
  right primitive.
- **Don't block on the upload queue.** `db.writeTransaction` returns as
  soon as the local write commits. Trust the queue to drain.
- **Be conservative with `disconnectAndClear`.** It's the only call that
  loses data without user intent. Audit every code path that can reach it.

---

## Bring-up checklist (new project)

1. Create Supabase project. Note URL + anon key.
2. Create PowerSync Cloud instance. Connect it to Supabase using the
   **`powersync` role** (set the password in `schema.sql` first). Note the
   PowerSync URL.
3. Paste `supabase/schema.sql` into Supabase SQL Editor and run.
4. Paste `supabase/sync-rules.yaml` into PowerSync Cloud → Sync Rules.
   Deploy.
5. Drop in the four Dart files above, edit `env.json`, run the app.
6. Verify: `_SyncStatusPill` (or equivalent) shows "Synced." Insert a row
   on device, check it appears in Supabase Table Editor. Insert a row in
   Supabase, check it appears on device.

If step 6 fails, in this order:

- PowerSync Cloud → **Diagnostics** tab. `PSYNC_S1145` = publication
  membership missing. `PSYNC_S2102` = column drift. Anything else: read
  the message.
- `pg_replication_slots` in Supabase SQL Editor — slot should exist and
  advance.
- Tail device logs for `PowerSync upload failed on ...` — that's your
  upload-path error.

---

## Further reading

- PowerSync docs: <https://docs.powersync.com/>
- Supabase + PowerSync integration: <https://docs.powersync.com/integration-guides/supabase>
- Sync rules reference: <https://docs.powersync.com/usage/sync-rules>
