-- ===========================================================================
-- maptest -- Supabase schema for PowerSync
-- ===========================================================================
-- Idempotent. Paste the whole file into the Supabase SQL Editor of a fresh
-- project, or run it via `supabase db execute`. Re-running is safe.
--
-- Sets up:
--   * Four sync tables (rounds, scores, courses, holes) matching
--     lib/powersync/schema.dart
--   * Owner-scoped RLS that mirrors the sync-stream `WHERE owner_id =
--     auth.user_id()` filter so the upload path can't write rows the read
--     path would reject
--   * `REPLICA IDENTITY FULL` + a `powersync` publication so PowerSync's
--     logical-replication slot can stream every column on every change
--   * A dedicated `powersync` Postgres role with the minimum grants required
--     by PowerSync. Connect PowerSync to the project as THIS role -- never
--     as `postgres`. Connecting as `postgres` is what made the previous
--     project unrecoverable when WAL filled up.
-- ===========================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------------

create table if not exists public.courses (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null references auth.users(id) on delete cascade,
  name        text not null,
  hole_count  integer not null check (hole_count > 0),
  center_lng  double precision not null,
  center_lat  double precision not null,
  created_at  timestamptz not null default now()
);

create table if not exists public.holes (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null references auth.users(id) on delete cascade,
  course_id   uuid not null references public.courses(id) on delete cascade,
  hole_number integer not null check (hole_number > 0),
  start_lng   double precision not null,
  start_lat   double precision not null,
  end_lng     double precision not null,
  end_lat     double precision not null,
  created_at  timestamptz not null default now(),
  unique (course_id, hole_number)
);

create table if not exists public.rounds (
  id            uuid primary key default gen_random_uuid(),
  owner_id      uuid not null references auth.users(id) on delete cascade,
  course_id     uuid references public.courses(id) on delete set null,
  course_name   text,
  played_at     timestamptz,
  total_throws  integer,
  created_at    timestamptz not null default now()
);

create table if not exists public.scores (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null references auth.users(id) on delete cascade,
  round_id    uuid not null references public.rounds(id) on delete cascade,
  hole_number integer not null check (hole_number > 0),
  throws      integer not null check (throws >= 0),
  created_at  timestamptz not null default now(),
  unique (round_id, hole_number)
);

-- One row per polygon vertex of a hole's boundary. We keep the geometry as
-- ordered (lng, lat) rows rather than a single PostGIS polygon so PowerSync
-- can stream incremental updates the same way it does for `holes` and
-- `scores`. `vertex_index` is the 0-based ordering of the polygon ring.
create table if not exists public.hole_boundary_points (
  id           uuid primary key default gen_random_uuid(),
  owner_id     uuid not null references auth.users(id) on delete cascade,
  course_id    uuid not null references public.courses(id) on delete cascade,
  hole_id      uuid not null references public.holes(id)   on delete cascade,
  vertex_index integer not null check (vertex_index >= 0),
  lng          double precision not null,
  lat          double precision not null,
  created_at   timestamptz not null default now(),
  unique (hole_id, vertex_index)
);

-- Indexes that match lib/powersync/schema.dart so server-side filters are as
-- cheap as the local SQLite ones.
create index if not exists courses_owner_idx on public.courses(owner_id);
create index if not exists holes_course_idx  on public.holes(course_id);
create index if not exists holes_owner_idx   on public.holes(owner_id);
create index if not exists rounds_owner_idx  on public.rounds(owner_id);
create index if not exists rounds_course_idx on public.rounds(course_id);
create index if not exists scores_round_idx  on public.scores(round_id);
create index if not exists scores_owner_idx  on public.scores(owner_id);
create index if not exists hole_boundary_points_hole_idx   on public.hole_boundary_points(hole_id);
create index if not exists hole_boundary_points_course_idx on public.hole_boundary_points(course_id);
create index if not exists hole_boundary_points_owner_idx  on public.hole_boundary_points(owner_id);

-- ---------------------------------------------------------------------------
-- 2. Row Level Security
-- ---------------------------------------------------------------------------
-- The PostgREST upload path runs as the end-user's JWT, so policies enforce
-- the same scoping as the PowerSync sync-stream queries. Without RLS the
-- anon/authenticated role would be able to read everything; without the
-- `owner_id = auth.uid()` check a buggy client could insert rows that the
-- read stream then refuses to deliver back.

alter table public.courses              enable row level security;
alter table public.holes                enable row level security;
alter table public.rounds               enable row level security;
alter table public.scores               enable row level security;
alter table public.hole_boundary_points enable row level security;

do $$
declare
  t text;
begin
  foreach t in array array['courses','holes','rounds','scores','hole_boundary_points'] loop
    execute format('drop policy if exists %I_owner_select on public.%I', t, t);
    execute format('drop policy if exists %I_owner_insert on public.%I', t, t);
    execute format('drop policy if exists %I_owner_update on public.%I', t, t);
    execute format('drop policy if exists %I_owner_delete on public.%I', t, t);

    execute format($f$
      create policy %I_owner_select on public.%I
        for select using (owner_id = auth.uid())
    $f$, t, t);

    execute format($f$
      create policy %I_owner_insert on public.%I
        for insert with check (owner_id = auth.uid())
    $f$, t, t);

    execute format($f$
      create policy %I_owner_update on public.%I
        for update using (owner_id = auth.uid())
                  with check (owner_id = auth.uid())
    $f$, t, t);

    execute format($f$
      create policy %I_owner_delete on public.%I
        for delete using (owner_id = auth.uid())
    $f$, t, t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- 3. Replica identity + publication for PowerSync
-- ---------------------------------------------------------------------------
-- PowerSync needs the OLD row on every UPDATE/DELETE (not just the PK) so it
-- can route changes to the right per-user bucket. REPLICA IDENTITY FULL is
-- non-negotiable here.

alter table public.courses              replica identity full;
alter table public.holes                replica identity full;
alter table public.rounds               replica identity full;
alter table public.scores               replica identity full;
alter table public.hole_boundary_points replica identity full;

-- Recreate the publication so it always exactly matches the table list above.
-- DO NOT use `FOR ALL TABLES` -- that opt-in style is what causes mysterious
-- replication errors when unrelated tables (storage.objects, etc.) end up in
-- the slot.
drop publication if exists powersync;
create publication powersync for table
  public.courses,
  public.holes,
  public.rounds,
  public.scores,
  public.hole_boundary_points;

-- ---------------------------------------------------------------------------
-- 4. Dedicated `powersync` role
-- ---------------------------------------------------------------------------
-- Connect PowerSync Cloud to Supabase using THIS role, not `postgres`.
-- Reasons:
--   * Principle of least privilege: it only has SELECT + REPLICATION.
--   * Easier to revoke/rotate in an incident without locking yourself out
--     of the SQL Editor.
--   * If the slot ever gets into a bad state again, you can drop & recreate
--     this role without affecting your application user.
--
-- Set a strong password BEFORE running this in production. The placeholder
-- below intentionally fails so you don't ship the default.

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'powersync') then
    -- Generate a strong password OUTSIDE this script and replace
    -- 'CHANGE_ME_TO_A_STRONG_PASSWORD' before running. Then store it in
    -- your password manager and paste it into PowerSync Cloud's
    -- "Edit Database Connection" panel.
    if current_setting('powersync.role_password', true) is null then
      raise exception
        'Set powersync role password first: SET powersync.role_password = ''<strong-random-password>''; then re-run this file.';
    end if;

    execute format(
      'create role powersync with login replication password %L',
      current_setting('powersync.role_password')
    );
  end if;
end $$;

grant usage on schema public to powersync;
grant select on public.courses, public.holes, public.rounds, public.scores, public.hole_boundary_points to powersync;

-- BYPASSRLS is REQUIRED.
--
-- The `powersync` role consumes logical replication on behalf of every end
-- user. It is not itself a user, so `auth.uid()` is null when its queries
-- evaluate RLS -- without BYPASSRLS, every owner-scoped policy filters its
-- reads to zero rows and clients get nothing.
--
-- This is safe because:
--   * The role only has SELECT (no insert/update/delete) on the four sync
--     tables. There is no path from a client to this role.
--   * Per-user scoping for the sync path is enforced server-side by the
--     PowerSync sync-stream queries (`WHERE owner_id = auth.user_id()` in
--     sync-rules.yaml), which run BEFORE data leaves PowerSync Cloud.
--   * The user-facing write path still goes through PostgREST as the
--     `authenticated` role and is fully governed by the RLS policies
--     above (which DO use auth.uid()).
--
-- Without this line PowerSync logs PSYNC_S1145 warnings on every table
-- and sync stays empty.
alter role powersync bypassrls;

-- Future tables added to the `powersync` publication will need their own
-- explicit grant. We deliberately don't grant on ALL TABLES so a new
-- unrelated table can't accidentally start streaming.
