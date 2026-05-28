import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:mapbox_maps_flutter/mapbox_maps_flutter.dart';

/// A single hole drawn on the map: a green numbered start marker, a red end
/// marker, and a dashed line connecting them.
class HoleLayout {
  const HoleLayout({
    required this.number,
    required this.start,
    required this.end,
  });

  final int number;
  final Position start;
  final Position end;
}

/// An ordered ring of polygon vertices forming the playable boundary of a
/// hole. Vertices are stored open (no duplicated closing vertex); the
/// renderer closes the ring back to vertex 0.
class HoleBoundary {
  const HoleBoundary({required this.number, required this.vertices});

  final int number;
  final List<Position> vertices;
}

// Rasterizing the marker PNGs through `picture.toImage()` + `toByteData()` is
// a few ms each and was rerun every time the create-course flow redrew. The
// pixels never change for a given hole number / end pin, so cache them.
final Map<int, Uint8List> _startImageCache = {};
Uint8List? _endImageCache;
Uint8List? _boundaryVertexImageCache;

/// Builds the white teardrop pin used for a course on the world map. Shared
/// between the home map and the create-course preview so user-authored
/// courses pick up the same visual treatment as hardcoded ones.
Future<Uint8List> createCourseMarkerImage() async {
  const size = 112.0;
  const center = Offset(size / 2, size / 2 - 10);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);

  final shadowPaint = Paint()
    ..color = Colors.black.withValues(alpha: 0.16)
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8);
  canvas.drawCircle(center.translate(0, 6), 35, shadowPaint);

  final markerPaint = Paint()..color = Colors.white;
  final markerPath = Path()
    ..addOval(Rect.fromCircle(center: center, radius: 33))
    ..moveTo(center.dx - 13, center.dy + 27)
    ..quadraticBezierTo(
      center.dx,
      center.dy + 52,
      center.dx + 13,
      center.dy + 27,
    )
    ..close();
  canvas.drawPath(markerPath, markerPaint);

  final ringPaint = Paint()
    ..color = const Color(0xFF222222)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 3;
  canvas.save();
  canvas.translate(center.dx, center.dy);
  canvas.rotate(-0.45);
  canvas.drawOval(
    Rect.fromCenter(center: Offset.zero, width: 37, height: 20),
    ringPaint,
  );
  canvas.drawOval(
    Rect.fromCenter(center: Offset.zero, width: 24, height: 10),
    ringPaint,
  );
  canvas.restore();

  final picture = recorder.endRecording();
  final image = await picture.toImage(size.toInt(), size.toInt());
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);

  return byteData!.buffer.asUint8List();
}

/// Builds the green numbered pin used for the start of a hole.
Future<Uint8List> createHoleStartImage(int number) async {
  final cached = _startImageCache[number];
  if (cached != null) return cached;

  const size = 132.0;
  const center = Offset(size / 2, size / 2 - 18);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);

  final shadowPaint = Paint()
    ..color = Colors.black.withValues(alpha: 0.15)
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5);
  canvas.drawCircle(center.translate(0, 6), 34, shadowPaint);

  final pinPaint = Paint()..color = Colors.white;
  final pinPath = Path()
    ..moveTo(center.dx - 14, center.dy + 18)
    ..quadraticBezierTo(center.dx, size - 2, center.dx + 14, center.dy + 18)
    ..close();
  canvas.drawPath(pinPath, pinPaint);

  final markerPaint = Paint()..color = const Color(0xFF20B26B);
  canvas.drawCircle(center, 31, markerPaint);

  final strokePaint = Paint()
    ..color = Colors.white
    ..style = PaintingStyle.stroke
    ..strokeWidth = 3.5;
  canvas.drawCircle(center, 31, strokePaint);

  final textPainter = TextPainter(
    text: TextSpan(
      text: number.toString(),
      style: const TextStyle(
        color: Colors.white,
        fontSize: 29,
        fontWeight: FontWeight.w800,
      ),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  textPainter.paint(
    canvas,
    Offset(
      center.dx - textPainter.width / 2,
      center.dy - textPainter.height / 2 - 1,
    ),
  );

  final picture = recorder.endRecording();
  final image = await picture.toImage(size.toInt(), size.toInt());
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);

  final bytes = byteData!.buffer.asUint8List();
  _startImageCache[number] = bytes;
  return bytes;
}

/// Builds the red pin used for the end of a hole.
Future<Uint8List> createHoleEndImage() async {
  final cached = _endImageCache;
  if (cached != null) return cached;

  const size = 126.0;
  const center = Offset(size / 2, size / 2 - 17);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);

  final shadowPaint = Paint()
    ..color = Colors.black.withValues(alpha: 0.16)
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5);
  canvas.drawCircle(center.translate(0, 6), 33, shadowPaint);

  final pinPaint = Paint()..color = Colors.white;
  final pinPath = Path()
    ..moveTo(center.dx - 14, center.dy + 17)
    ..quadraticBezierTo(center.dx, size - 2, center.dx + 14, center.dy + 17)
    ..close();
  canvas.drawPath(pinPath, pinPaint);

  final markerPaint = Paint()..color = const Color(0xFFE3242B);
  canvas.drawCircle(center, 30, markerPaint);

  final strokePaint = Paint()
    ..color = Colors.white
    ..style = PaintingStyle.stroke
    ..strokeWidth = 3.5;
  canvas.drawCircle(center, 30, strokePaint);

  final picture = recorder.endRecording();
  final image = await picture.toImage(size.toInt(), size.toInt());
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);

  return _endImageCache = byteData!.buffer.asUint8List();
}

/// Builds the small white-on-green dot used to mark a boundary vertex while
/// the user is still drawing a polygon. Centered, anchored, cached.
Future<Uint8List> createBoundaryVertexImage() async {
  final cached = _boundaryVertexImageCache;
  if (cached != null) return cached;

  const size = 36.0;
  const center = Offset(size / 2, size / 2);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);

  final shadowPaint = Paint()
    ..color = Colors.black.withValues(alpha: 0.18)
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2);
  canvas.drawCircle(center.translate(0, 1.5), 9, shadowPaint);

  final ringPaint = Paint()..color = Colors.white;
  canvas.drawCircle(center, 8.5, ringPaint);

  final dotPaint = Paint()..color = const Color(0xFF20B26B);
  canvas.drawCircle(center, 5.5, dotPaint);

  final picture = recorder.endRecording();
  final image = await picture.toImage(size.toInt(), size.toInt());
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);

  return _boundaryVertexImageCache = byteData!.buffer.asUint8List();
}

/// Wipes any holes currently rendered through the given managers so callers
/// can redraw without worrying about leftover annotations.
Future<void> clearHoleAnnotations({
  required PointAnnotationManager? pointManager,
  required PolylineAnnotationManager? lineManager,
}) async {
  await pointManager?.deleteAll();
  await lineManager?.deleteAll();
}

/// Wipes any boundary annotations rendered through the given managers.
Future<void> clearBoundaryAnnotations({
  required PolygonAnnotationManager? polygonManager,
  required PolylineAnnotationManager? outlineManager,
  required PointAnnotationManager? vertexManager,
}) async {
  await polygonManager?.deleteAll();
  await outlineManager?.deleteAll();
  await vertexManager?.deleteAll();
}

/// Renders the supplied [holes] using the same dashed-line + green/red marker
/// styling used on the home map, replacing any annotations the managers
/// previously held.
///
/// [pendingStart] is an optional in-progress green pin (a hole that has its
/// start placed but no end yet). Including it here keeps the entire redraw
/// to a single delete + createMulti pair so the visible blank window between
/// the two stays sub-frame.
Future<void> renderHoleLayout({
  required PointAnnotationManager pointManager,
  required PolylineAnnotationManager lineManager,
  required List<HoleLayout> holes,
  ({int number, Position position})? pendingStart,
}) async {
  // Build every annotation option first. Image lookups are cached after the
  // first hit, so this loop is effectively synchronous on subsequent redraws.
  final lineOptions = holes
      .map(
        (hole) => PolylineAnnotationOptions(
          geometry: LineString(coordinates: [hole.start, hole.end]),
          lineColor: Colors.white.withValues(alpha: 0.82).toARGB32(),
          lineWidth: 2.75,
          lineOpacity: 0.9,
        ),
      )
      .toList();

  final pointOptions = <PointAnnotationOptions>[];
  if (holes.isNotEmpty) {
    final endImage = await createHoleEndImage();
    for (final hole in holes) {
      final startImage = await createHoleStartImage(hole.number);
      pointOptions
        ..add(
          PointAnnotationOptions(
            geometry: Point(coordinates: hole.start),
            image: startImage,
            iconAnchor: IconAnchor.BOTTOM,
            iconOffset: [0, 10],
            iconSize: 1.25,
          ),
        )
        ..add(
          PointAnnotationOptions(
            geometry: Point(coordinates: hole.end),
            image: endImage,
            iconAnchor: IconAnchor.BOTTOM,
            iconOffset: [0, 10],
            iconSize: 1.25,
          ),
        );
    }
  }

  if (pendingStart != null) {
    final pendingImage = await createHoleStartImage(pendingStart.number);
    pointOptions.add(
      PointAnnotationOptions(
        geometry: Point(coordinates: pendingStart.position),
        image: pendingImage,
        iconAnchor: IconAnchor.BOTTOM,
        iconOffset: [0, 10],
        iconSize: 1.25,
      ),
    );
  }

  // Now wipe and refill back-to-back so the markers are only "missing" for
  // as long as the two pigeon round-trips take.
  await clearHoleAnnotations(
    pointManager: pointManager,
    lineManager: lineManager,
  );
  await lineManager.setLineDasharray([0.45, 0.9]);
  if (lineOptions.isNotEmpty) {
    await lineManager.createMulti(lineOptions);
  }
  if (pointOptions.isNotEmpty) {
    await pointManager.createMulti(pointOptions);
  }
}

/// Renders the supplied [boundaries] as translucent green polygons with a
/// solid outline plus small dot markers on each vertex. Caller manages a
/// dedicated [PolygonAnnotationManager], [PolylineAnnotationManager], and
/// (optionally) a [PointAnnotationManager] for the dots so we can clear and
/// repopulate without disturbing the hole start/end markers.
///
/// A boundary with fewer than 3 vertices is rendered as just the dots + an
/// open polyline; the closing edge and fill are added once 3+ vertices are
/// present, so the user can see the polygon take shape mid-tap.
Future<void> renderHoleBoundaries({
  required PolygonAnnotationManager polygonManager,
  required PolylineAnnotationManager outlineManager,
  required PointAnnotationManager? vertexManager,
  required List<HoleBoundary> boundaries,
}) async {
  const fillColor = 0xFF20B26B;
  const fillOpacity = 0.18;
  const outlineArgb = 0xFF20B26B;

  final polygonOptions = <PolygonAnnotationOptions>[];
  final outlineOptions = <PolylineAnnotationOptions>[];
  final vertexOptions = <PointAnnotationOptions>[];

  Uint8List? vertexImage;
  if (vertexManager != null) {
    for (final b in boundaries) {
      if (b.vertices.isNotEmpty) {
        vertexImage = await createBoundaryVertexImage();
        break;
      }
    }
  }

  for (final boundary in boundaries) {
    final vertices = boundary.vertices;
    if (vertices.isEmpty) continue;

    if (vertices.length >= 3) {
      polygonOptions.add(
        PolygonAnnotationOptions(
          geometry: Polygon(
            coordinates: [
              [...vertices, vertices.first],
            ],
          ),
          fillColor: fillColor,
          fillOpacity: fillOpacity,
          fillOutlineColor: outlineArgb,
        ),
      );
      outlineOptions.add(
        PolylineAnnotationOptions(
          geometry: LineString(
            coordinates: [...vertices, vertices.first],
          ),
          lineColor: outlineArgb,
          lineWidth: 2.5,
          lineOpacity: 0.95,
        ),
      );
    } else if (vertices.length == 2) {
      outlineOptions.add(
        PolylineAnnotationOptions(
          geometry: LineString(coordinates: vertices),
          lineColor: outlineArgb,
          lineWidth: 2.5,
          lineOpacity: 0.95,
        ),
      );
    }

    if (vertexImage != null) {
      for (final v in vertices) {
        vertexOptions.add(
          PointAnnotationOptions(
            geometry: Point(coordinates: v),
            image: vertexImage,
            iconAnchor: IconAnchor.CENTER,
            iconSize: 1.0,
          ),
        );
      }
    }
  }

  await clearBoundaryAnnotations(
    polygonManager: polygonManager,
    outlineManager: outlineManager,
    vertexManager: vertexManager,
  );

  if (polygonOptions.isNotEmpty) {
    await polygonManager.createMulti(polygonOptions);
  }
  if (outlineOptions.isNotEmpty) {
    await outlineManager.createMulti(outlineOptions);
  }
  if (vertexManager != null && vertexOptions.isNotEmpty) {
    await vertexManager.createMulti(vertexOptions);
  }
}
