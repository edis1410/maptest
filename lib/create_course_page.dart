import 'package:flutter/material.dart';
import 'package:mapbox_maps_flutter/mapbox_maps_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'map/hole_markers.dart';
import 'powersync/database.dart';

const _uuid = Uuid();

/// Full-screen flow that lets the user build a course by tapping on a map.
///
/// Per hole the tap sequence is: green start -> red end -> N boundary
/// vertices forming the playable polygon. "Add hole" advances to the next
/// hole only when the active hole has start, end, and at least 3 boundary
/// points; "Undo" rolls back the last placed point (boundary vertex first,
/// then end, then start). Saving writes one `courses` row, N `holes` rows,
/// and one `hole_boundary_points` row per polygon vertex in a single
/// PowerSync transaction so the course shows up on the home map immediately
/// and syncs offline-first via the existing Supabase connector.
class CreateCoursePage extends StatefulWidget {
  const CreateCoursePage({super.key, this.initialCenter});

  /// Where to drop the camera when the page opens. Falls back to a sane
  /// default if the home map hasn't reported a camera position yet.
  final Position? initialCenter;

  @override
  State<CreateCoursePage> createState() => _CreateCoursePageState();
}

class _CreateCoursePageState extends State<CreateCoursePage> {
  static const int _minBoundaryVertices = 3;
  static final Position _fallbackCenter = Position(-87.8826, 42.0358);

  PointAnnotationManager? _pointManager;
  PolylineAnnotationManager? _lineManager;
  PolygonAnnotationManager? _boundaryPolygonManager;
  PolylineAnnotationManager? _boundaryOutlineManager;
  PointAnnotationManager? _boundaryVertexManager;
  final TextEditingController _nameController = TextEditingController();
  final FocusNode _nameFocusNode = FocusNode();
  final List<_DraftHole> _drafts = [_DraftHole(number: 1)];
  bool _saving = false;

  @override
  void dispose() {
    _pointManager?.deleteAll();
    _lineManager?.deleteAll();
    _boundaryPolygonManager?.deleteAll();
    _boundaryOutlineManager?.deleteAll();
    _boundaryVertexManager?.deleteAll();
    _nameController.dispose();
    _nameFocusNode.dispose();
    super.dispose();
  }

  // Always edit the active (last) draft. New holes only appear when the user
  // explicitly presses "Add hole", so a tap after start/end keeps appending
  // to the active hole's boundary polygon.
  int get _currentHoleNumber => _drafts.last.number;

  int get _completeHoleCount => _drafts.where(_isHoleComplete).length;

  static bool _isHoleComplete(_DraftHole d) =>
      d.start != null &&
      d.end != null &&
      d.boundary.length >= _minBoundaryVertices;

  bool get _canAddNewHole => _isHoleComplete(_drafts.last);

  bool get _canUndo {
    if (_drafts.length > 1) return true;
    final only = _drafts.first;
    return only.start != null ||
        only.end != null ||
        only.boundary.isNotEmpty;
  }

  bool get _canSave =>
      !_saving &&
      _nameController.text.trim().isNotEmpty &&
      _completeHoleCount >= 1;

  String get _stepLabel {
    final active = _drafts.last;
    if (active.start == null) {
      return 'Tap to place hole ${active.number} start';
    }
    if (active.end == null) {
      return 'Tap to place hole ${active.number} end';
    }
    final remaining = _minBoundaryVertices - active.boundary.length;
    if (remaining > 0) {
      return 'Tap to draw hole ${active.number} boundary - $remaining more '
          '${remaining == 1 ? 'point' : 'points'} needed';
    }
    return 'Tap to extend hole ${active.number} boundary - or Add hole';
  }

  Future<void> _onMapCreated(MapboxMap mapboxMap) async {
    _lineManager = await mapboxMap.annotations
        .createPolylineAnnotationManager();
    _pointManager = await mapboxMap.annotations.createPointAnnotationManager();
    // The boundary managers are created after the hole managers so the green
    // start / red end pins always render on top of the polygon fill.
    _boundaryPolygonManager = await mapboxMap.annotations
        .createPolygonAnnotationManager();
    _boundaryOutlineManager = await mapboxMap.annotations
        .createPolylineAnnotationManager();
    _boundaryVertexManager = await mapboxMap.annotations
        .createPointAnnotationManager();
    await _lineManager?.setLineDasharray([0.45, 0.9]);
  }

  void _handleMapTap(MapContentGestureContext context) {
    // Don't capture the tap that's just dismissing the keyboard.
    if (_nameFocusNode.hasFocus) {
      _nameFocusNode.unfocus();
      return;
    }

    final position = context.point.coordinates;

    setState(() {
      final active = _drafts.last;
      if (active.start == null) {
        active.start = position;
      } else if (active.end == null) {
        active.end = position;
      } else {
        // Both start/end placed -- subsequent taps build the boundary
        // polygon. The user advances to the next hole via "Add hole" once
        // the polygon has 3+ vertices.
        active.boundary.add(position);
      }
    });

    _redrawAnnotations();
  }

  Future<void> _redrawAnnotations() async {
    final pointManager = _pointManager;
    final lineManager = _lineManager;
    if (pointManager == null || lineManager == null) return;

    final holesWithStartAndEnd = _drafts
        .where((d) => d.start != null && d.end != null)
        .toList();

    final completeHoles = holesWithStartAndEnd
        .map(
          (d) => HoleLayout(
            number: d.number,
            start: d.start!,
            end: d.end!,
          ),
        )
        .toList();

    final active = _drafts.last;
    final pendingStart = (active.start != null && active.end == null)
        ? (number: active.number, position: active.start!)
        : null;

    await renderHoleLayout(
      pointManager: pointManager,
      lineManager: lineManager,
      holes: completeHoles,
      pendingStart: pendingStart,
    );

    final polygonManager = _boundaryPolygonManager;
    final outlineManager = _boundaryOutlineManager;
    if (polygonManager != null && outlineManager != null) {
      final boundaries = holesWithStartAndEnd
          .where((d) => d.boundary.isNotEmpty)
          .map(
            (d) => HoleBoundary(
              number: d.number,
              vertices: List<Position>.from(d.boundary),
            ),
          )
          .toList();
      await renderHoleBoundaries(
        polygonManager: polygonManager,
        outlineManager: outlineManager,
        vertexManager: _boundaryVertexManager,
        boundaries: boundaries,
      );
    }
  }

  void _addNewHole() {
    if (!_canAddNewHole) return;
    setState(() {
      _drafts.add(_DraftHole(number: _drafts.last.number + 1));
    });
    _redrawAnnotations();
  }

  void _undo() {
    if (!_canUndo) return;
    setState(() {
      final last = _drafts.last;
      if (last.boundary.isNotEmpty) {
        last.boundary.removeLast();
      } else if (last.end != null) {
        last.end = null;
      } else if (last.start != null) {
        last.start = null;
      } else if (_drafts.length > 1) {
        // Cancel a just-pressed "Add hole" by dropping the empty trailing draft.
        _drafts.removeLast();
      }
    });
    _redrawAnnotations();
  }

  Future<void> _save() async {
    if (!_canSave) return;

    final ownerId = Supabase.instance.client.auth.currentUser?.id;
    if (ownerId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Cannot save course: not signed in to Supabase yet.'),
        ),
      );
      return;
    }

    setState(() => _saving = true);

    final nowIso = DateTime.now().toUtc().toIso8601String();
    final courseId = _uuid.v4();
    final completeHoles = _drafts.where(_isHoleComplete).toList();

    final allPositions = [
      for (final h in completeHoles) ...[h.start!, h.end!],
    ];
    final centerLng =
        allPositions.map((p) => p.lng).reduce((a, b) => a + b) /
        allPositions.length;
    final centerLat =
        allPositions.map((p) => p.lat).reduce((a, b) => a + b) /
        allPositions.length;

    try {
      await db.writeTransaction((tx) async {
        await tx.execute(
          'INSERT INTO courses(id, owner_id, name, hole_count, center_lng, center_lat, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?)',
          [
            courseId,
            ownerId,
            _nameController.text.trim(),
            completeHoles.length,
            centerLng,
            centerLat,
            nowIso,
          ],
        );

        for (final hole in completeHoles) {
          final holeId = _uuid.v4();
          await tx.execute(
            'INSERT INTO holes(id, owner_id, course_id, hole_number, '
            'start_lng, start_lat, end_lng, end_lat, created_at) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
            [
              holeId,
              ownerId,
              courseId,
              hole.number,
              hole.start!.lng,
              hole.start!.lat,
              hole.end!.lng,
              hole.end!.lat,
              nowIso,
            ],
          );

          for (var i = 0; i < hole.boundary.length; i++) {
            final v = hole.boundary[i];
            await tx.execute(
              'INSERT INTO hole_boundary_points('
              'id, owner_id, course_id, hole_id, vertex_index, lng, lat, created_at) '
              'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
              [
                _uuid.v4(),
                ownerId,
                courseId,
                holeId,
                i,
                v.lng,
                v.lat,
                nowIso,
              ],
            );
          }
        }
      });

      if (!mounted) return;
      Navigator.of(context).pop(courseId);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to save course: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final initialCenter = widget.initialCenter ?? _fallbackCenter;

    return Scaffold(
      backgroundColor: const Color(0xFFF6F7F8),
      body: Stack(
        children: [
          MapWidget(
            key: const ValueKey('createCourseMap'),
            styleUri: MapboxStyles.STANDARD,
            cameraOptions: CameraOptions(
              center: Point(coordinates: initialCenter),
              zoom: 15.5,
              bearing: 0,
              pitch: 0,
            ),
            onMapCreated: _onMapCreated,
            onTapListener: _handleMapTap,
          ),
          _CreateCourseHeader(
            stepLabel: _stepLabel,
            onBack: () => Navigator.of(context).pop(),
          ),
          _CreateCourseBottomSheet(
            nameController: _nameController,
            nameFocusNode: _nameFocusNode,
            currentHole: _currentHoleNumber,
            completeHoleCount: _completeHoleCount,
            activeBoundaryVertexCount: _drafts.last.boundary.length,
            minBoundaryVertices: _minBoundaryVertices,
            canAddNewHole: _canAddNewHole,
            canUndo: _canUndo,
            canSave: _canSave,
            saving: _saving,
            onNameChanged: (_) => setState(() {}),
            onAddHole: _addNewHole,
            onUndo: _undo,
            onSave: _save,
          ),
        ],
      ),
    );
  }
}

class _DraftHole {
  _DraftHole({required this.number});

  final int number;
  Position? start;
  Position? end;
  // Polygon boundary vertices in tap order. Empty until the user has placed
  // both start and end. Stored open (no duplicated closing vertex).
  final List<Position> boundary = [];
}

class _CreateCourseHeader extends StatelessWidget {
  const _CreateCourseHeader({required this.stepLabel, required this.onBack});

  final String stepLabel;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
        child: Row(
          children: [
            Material(
              color: Colors.white,
              shape: const CircleBorder(),
              elevation: 4,
              shadowColor: Colors.black26,
              child: IconButton(
                icon: const Icon(Icons.chevron_left),
                color: const Color(0xFF222222),
                onPressed: onBack,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Material(
                color: Colors.white,
                elevation: 4,
                shadowColor: Colors.black26,
                borderRadius: BorderRadius.circular(999),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.touch_app_outlined,
                        size: 18,
                        color: Color(0xFF222222),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          stepLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFF222222),
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CreateCourseBottomSheet extends StatelessWidget {
  const _CreateCourseBottomSheet({
    required this.nameController,
    required this.nameFocusNode,
    required this.currentHole,
    required this.completeHoleCount,
    required this.activeBoundaryVertexCount,
    required this.minBoundaryVertices,
    required this.canAddNewHole,
    required this.canUndo,
    required this.canSave,
    required this.saving,
    required this.onNameChanged,
    required this.onAddHole,
    required this.onUndo,
    required this.onSave,
  });

  final TextEditingController nameController;
  final FocusNode nameFocusNode;
  final int currentHole;
  final int completeHoleCount;
  final int activeBoundaryVertexCount;
  final int minBoundaryVertices;
  final bool canAddNewHole;
  final bool canUndo;
  final bool canSave;
  final bool saving;
  final ValueChanged<String> onNameChanged;
  final VoidCallback onAddHole;
  final VoidCallback onUndo;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.bottomCenter,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 24),
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(34)),
          boxShadow: [
            BoxShadow(
              color: Color(0x1F000000),
              blurRadius: 24,
              offset: Offset(0, -8),
            ),
          ],
        ),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 74,
                  height: 4,
                  decoration: BoxDecoration(
                    color: const Color(0xFFE1E1E1),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              const Text(
                'New course',
                style: TextStyle(
                  color: Color(0xFF222222),
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 12),
              Container(
                height: 54,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  border: Border.all(color: const Color(0xFFE9E9E9)),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.edit_outlined, color: Color(0xFF8B8B8B)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: nameController,
                        focusNode: nameFocusNode,
                        onChanged: onNameChanged,
                        textInputAction: TextInputAction.done,
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          hintText: 'Course name',
                          hintStyle: TextStyle(
                            color: Color(0xFF8B8B8B),
                            fontSize: 16,
                          ),
                        ),
                        style: const TextStyle(
                          color: Color(0xFF222222),
                          fontSize: 16,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _StatusChip(
                    label:
                        '$completeHoleCount ${completeHoleCount == 1 ? 'hole' : 'holes'} placed',
                  ),
                  _StatusChip(label: 'Editing hole $currentHole'),
                  _StatusChip(
                    label:
                        'Boundary $activeBoundaryVertexCount/$minBoundaryVertices+ pts',
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF222222),
                        side: const BorderSide(color: Color(0xFFE0E0E0)),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      onPressed: canUndo ? onUndo : null,
                      icon: const Icon(Icons.undo, size: 18),
                      label: const Text(
                        'Undo',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF222222),
                        side: const BorderSide(color: Color(0xFFE0E0E0)),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      onPressed: canAddNewHole ? onAddHole : null,
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text(
                        'Add hole',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                height: 56,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.black,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                  onPressed: canSave ? onSave : null,
                  child: saving
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Text(
                          'Save course',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFFF4F5F6),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: const TextStyle(
          color: Color(0xFF222222),
          fontSize: 12,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
