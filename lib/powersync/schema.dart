import 'package:powersync/powersync.dart';

/// Local SQLite schema mirrored against the Supabase tables `rounds` and
/// `scores`. PowerSync automatically adds an `id TEXT PRIMARY KEY` column so we
/// only declare the additional columns here.
///
/// `owner_id` mirrors the Supabase `auth.users(id)` foreign key. It is stored
/// locally so `db.watch(...)` queries can filter by owner without going to the
/// network, and so the connector can assert it on outgoing writes.
const appSchema = Schema([
  Table('rounds', [
    Column.text('owner_id'),
    Column.text('course_id'),
    Column.text('course_name'),
    Column.text('played_at'),
    Column.integer('total_throws'),
    Column.text('created_at'),
  ], indexes: [
    Index('rounds_owner_idx', [IndexedColumn.ascending('owner_id')]),
    Index('rounds_course_idx', [IndexedColumn.ascending('course_id')]),
  ]),
  Table('scores', [
    Column.text('owner_id'),
    Column.text('round_id'),
    Column.integer('hole_number'),
    Column.integer('throws'),
    Column.text('created_at'),
  ], indexes: [
    Index('scores_round_idx', [IndexedColumn.ascending('round_id')]),
    Index('scores_owner_idx', [IndexedColumn.ascending('owner_id')]),
  ]),
  // User-authored courses placed by tapping start/end points on the map.
  // `center_lng`/`center_lat` is the centroid of all holes; we use it as the
  // pin position in the course list so it slots into the existing detail flow.
  Table('courses', [
    Column.text('owner_id'),
    Column.text('name'),
    Column.integer('hole_count'),
    Column.real('center_lng'),
    Column.real('center_lat'),
    Column.text('created_at'),
  ], indexes: [
    Index('courses_owner_idx', [IndexedColumn.ascending('owner_id')]),
  ]),
  Table('holes', [
    Column.text('owner_id'),
    Column.text('course_id'),
    Column.integer('hole_number'),
    Column.real('start_lng'),
    Column.real('start_lat'),
    Column.real('end_lng'),
    Column.real('end_lat'),
    Column.text('created_at'),
  ], indexes: [
    Index('holes_course_idx', [IndexedColumn.ascending('course_id')]),
    Index('holes_owner_idx', [IndexedColumn.ascending('owner_id')]),
  ]),
  // Ordered polygon vertices for each hole's boundary. Ordering is by
  // `vertex_index` ASC; the polygon is implicitly closed back to vertex 0
  // when rendered.
  Table('hole_boundary_points', [
    Column.text('owner_id'),
    Column.text('course_id'),
    Column.text('hole_id'),
    Column.integer('vertex_index'),
    Column.real('lng'),
    Column.real('lat'),
    Column.text('created_at'),
  ], indexes: [
    Index('hole_boundary_points_hole_idx', [
      IndexedColumn.ascending('hole_id'),
    ]),
    Index('hole_boundary_points_course_idx', [
      IndexedColumn.ascending('course_id'),
    ]),
    Index('hole_boundary_points_owner_idx', [
      IndexedColumn.ascending('owner_id'),
    ]),
  ]),
]);
