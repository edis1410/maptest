import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:mapbox_maps_flutter/mapbox_maps_flutter.dart';
import 'package:powersync/powersync.dart' show SyncStatus;
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import 'create_course_page.dart';
import 'map/hole_markers.dart';
import 'powersync/config.dart' as ps_config;
import 'powersync/database.dart';
import 'score_round_page.dart';
import 'wind/wind_indicator.dart';
import 'wind/wind_service.dart';

const _mapboxAccessToken = String.fromEnvironment('ACCESS_TOKEN');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  if (_mapboxAccessToken.isNotEmpty) {
    MapboxOptions.setAccessToken(_mapboxAccessToken);
  }

  if (ps_config.isPowerSyncConfigured) {
    await Supabase.initialize(
      url: ps_config.supabaseUrl,
      anonKey: ps_config.supabaseAnonKey,
    );
  }

  await openAppDatabase();

  runApp(const MainApp());
}

Future<String> _activeMapboxAccessToken() async {
  if (_mapboxAccessToken.isNotEmpty) {
    return _mapboxAccessToken;
  }

  try {
    return (await MapboxOptions.getAccessToken()).trim();
  } catch (_) {
    return '';
  }
}

class MainApp extends StatelessWidget {
  const MainApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF186A8A)),
        useMaterial3: true,
      ),
      home: const MapPage(),
    );
  }
}

class MapPage extends StatefulWidget {
  const MapPage({super.key});

  @override
  State<MapPage> createState() => _MapPageState();
}

class _MapPageState extends State<MapPage> {
  static final Position _defaultCenter = Position(14.5060, 46.0500);

  static final List<MapMarker> _hardcodedMarkers = [
    MapMarker(
      id: 'tivoli',
      name: 'Disc Golf Tivoli',
      city: 'Ljubljana, Slovenia',
      distance: '100 ft. away',
      holes: 8,
      difficulty: 'Beginner friendly',
      layoutType: 'Open layout',
      position: Position(14.4926, 46.0586),
    ),
    MapMarker(
      id: 'roznik',
      name: 'Disc Golf Rožnik',
      city: 'Ljubljana, Slovenia',
      distance: '100 ft. away',
      holes: 8,
      difficulty: 'Mixed fairways',
      layoutType: 'Wooded course',
      position: Position(14.4810, 46.0540),
    ),
    MapMarker(
      id: 'golovec',
      name: 'Disc Golf Golovec',
      city: 'Ljubljana, Slovenia',
      distance: '100 ft. away',
      holes: 8,
      difficulty: 'Casual round',
      layoutType: 'Park layout',
      position: Position(14.5320, 46.0395),
    ),
  ];

  static final Set<String> _hardcodedCourseIds = _hardcodedMarkers
      .map((m) => m.id)
      .toSet();

  MapboxMap? _mapboxMap;
  PointAnnotationManager? _pointAnnotationManager;
  PointAnnotationManager? _holePointAnnotationManager;
  PolylineAnnotationManager? _holeLineAnnotationManager;
  PolygonAnnotationManager? _boundaryPolygonManager;
  PolylineAnnotationManager? _boundaryOutlineManager;
  Cancelable? _annotationTapEvents;
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final TextEditingController _worldSearchController = TextEditingController();
  final FocusNode _worldSearchFocusNode = FocusNode();
  Timer? _worldSearchDebounce;
  String? _selectedCourseId;
  String _searchQuery = '';
  String _worldSearchQuery = '';
  List<WorldPlaceResult> _worldPlaceResults = [];
  bool _isWorldSearchLoading = false;
  String? _worldSearchError;
  int _worldSearchRequestId = 0;
  bool _isHoleLayoutVisible = false;
  bool _isDrawerVisible = true;
  StreamSubscription<List<Map<String, Object?>>>? _userCoursesSubscription;
  List<MapMarker> _userCourses = const [];
  WindReading? _wind;
  Timer? _windRefreshTimer;
  Position? _lastKnownLocation;
  bool _hasFlownToUser = false;

  @override
  void initState() {
    super.initState();
    _userCoursesSubscription = db
        .watch(
          'SELECT id, name, hole_count, center_lng, center_lat '
          'FROM courses ORDER BY created_at DESC',
        )
        .listen((rows) {
          if (!mounted) return;
          setState(() {
            _userCourses = rows
                .map(_userCourseMarkerFromRow)
                .whereType<MapMarker>()
                .toList();
          });
          _renderCourseMarkers(
            hiddenCourseId: _isHoleLayoutVisible ? _selectedCourseId : null,
          );
        });

    _refreshWind();
    _windRefreshTimer = Timer.periodic(
      const Duration(minutes: 10),
      (_) => _refreshWind(),
    );
  }

  Future<void> _refreshWind() async {
    final position = await currentLocation();
    if (position == null) {
      return;
    }
    _lastKnownLocation = Position(position.longitude, position.latitude);
    _maybeFlyToUserLocation();

    final reading = await fetchWind(position.latitude, position.longitude);
    if (!mounted || reading == null) {
      return;
    }
    setState(() {
      _wind = reading;
    });
  }

  @override
  void dispose() {
    _userCoursesSubscription?.cancel();
    _windRefreshTimer?.cancel();
    _annotationTapEvents?.cancel();
    _pointAnnotationManager?.deleteAll();
    _holePointAnnotationManager?.deleteAll();
    _holeLineAnnotationManager?.deleteAll();
    _boundaryPolygonManager?.deleteAll();
    _boundaryOutlineManager?.deleteAll();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _worldSearchDebounce?.cancel();
    _worldSearchController.dispose();
    _worldSearchFocusNode.dispose();
    super.dispose();
  }

  static MapMarker? _userCourseMarkerFromRow(Map<String, Object?> row) {
    final id = row['id'];
    final name = row['name'];
    final lng = row['center_lng'];
    final lat = row['center_lat'];
    if (id is! String || name is! String || lng is! num || lat is! num) {
      return null;
    }
    final holeCount = row['hole_count'];
    return MapMarker(
      id: id,
      name: name,
      city: 'My course',
      distance: 'Custom course',
      holes: holeCount is int ? holeCount : (holeCount as num?)?.toInt() ?? 0,
      difficulty: 'Custom layout',
      layoutType: 'Custom layout',
      position: Position(lng.toDouble(), lat.toDouble()),
    );
  }

  List<MapMarker> get _allMarkers => [..._hardcodedMarkers, ..._userCourses];

  Future<void> _onMapCreated(MapboxMap mapboxMap) async {
    _mapboxMap = mapboxMap;
    _pointAnnotationManager = await mapboxMap.annotations
        .createPointAnnotationManager();

    await _renderCourseMarkers();
    _annotationTapEvents = _pointAnnotationManager?.tapEvents(
      onTap: _handleCourseMarkerTap,
    );

    try {
      await mapboxMap.location.updateSettings(
        LocationComponentSettings(
          enabled: true,
          pulsingEnabled: true,
          showAccuracyRing: true,
          puckBearingEnabled: true,
        ),
      );
    } catch (_) {
      // Location puck is best-effort; missing permission just hides it.
    }

    _maybeFlyToUserLocation();
  }

  Future<void> _maybeFlyToUserLocation() async {
    if (_hasFlownToUser) return;
    final mapboxMap = _mapboxMap;
    final position = _lastKnownLocation;
    if (mapboxMap == null || position == null) return;

    _hasFlownToUser = true;
    await mapboxMap.flyTo(
      CameraOptions(
        center: Point(coordinates: position),
        zoom: 13.4,
        bearing: 0,
        pitch: 0,
      ),
      MapAnimationOptions(duration: 800),
    );
  }

  Future<void> _renderCourseMarkers({String? hiddenCourseId}) async {
    await _pointAnnotationManager?.deleteAll();

    final markerImage = await createCourseMarkerImage();
    final annotations = _allMarkers
        .where((marker) => marker.id != hiddenCourseId)
        .map(
          (marker) => PointAnnotationOptions(
            geometry: Point(coordinates: marker.position),
            image: markerImage,
            iconAnchor: IconAnchor.BOTTOM,
            iconSize: 1.35,
            customData: {'courseId': marker.id},
          ),
        )
        .toList();

    await _pointAnnotationManager?.createMulti(annotations);
  }

  Future<void> _handleCourseMarkerTap(PointAnnotation annotation) async {
    final courseId = annotation.customData?['courseId'];
    if (courseId is! String) {
      return;
    }

    final course = _markerForId(courseId);
    if (course == null) {
      return;
    }

    await _clearHoleLayout();
    _selectedCourseId = course.id;
    if (mounted) {
      setState(() {
        _isDrawerVisible = true;
      });
    }

    await _showHoleLayout(course);
  }

  MapMarker? _markerForId(String id) {
    for (final marker in _allMarkers) {
      if (marker.id == id) {
        return marker;
      }
    }

    return null;
  }

  List<MapMarker> get _filteredMarkers {
    final query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) {
      return _allMarkers;
    }

    return _allMarkers.where((marker) {
      final searchableText = [
        marker.name,
        marker.city,
        marker.difficulty,
        marker.layoutType,
      ].join(' ').toLowerCase();

      return searchableText.contains(query);
    }).toList();
  }

  void _handleSearchChanged(String value) {
    setState(() {
      _searchQuery = value;
      _isDrawerVisible = true;
    });
  }

  void _clearSearch() {
    _searchController.clear();
    _handleSearchChanged('');
    _searchFocusNode.requestFocus();
  }

  void _handleSearchSubmitted(String value) {
    final matches = _filteredMarkers;
    if (matches.isEmpty) {
      return;
    }

    _navigateToMarker(matches.first);
  }

  Future<void> _navigateToMarker(MapMarker marker) async {
    _searchController.text = marker.name;
    _searchController.selection = TextSelection.collapsed(
      offset: marker.name.length,
    );
    _searchFocusNode.unfocus();

    await _clearHoleLayout();
    await _renderCourseMarkers();
    _selectedCourseId = null;

    if (mounted) {
      setState(() {
        _searchQuery = marker.name;
        _isDrawerVisible = true;
      });
    } else {
      _searchQuery = marker.name;
      _isDrawerVisible = true;
    }

    await _mapboxMap?.flyTo(
      CameraOptions(
        center: Point(coordinates: marker.position),
        padding: MbxEdgeInsets(top: 120, left: 0, bottom: 260, right: 0),
        zoom: 15.1,
        bearing: 0,
        pitch: 0,
      ),
      MapAnimationOptions(duration: 700),
    );
  }

  void _handleWorldSearchChanged(String value) {
    _worldSearchDebounce?.cancel();
    final query = value.trim();
    final requestId = ++_worldSearchRequestId;

    setState(() {
      _worldSearchQuery = value;
      _worldSearchError = null;

      if (query.length < 3) {
        _worldPlaceResults = [];
        _isWorldSearchLoading = false;
      } else {
        _isWorldSearchLoading = true;
      }
    });

    if (query.length < 3) {
      return;
    }

    _worldSearchDebounce = Timer(
      const Duration(milliseconds: 350),
      () => _searchWorldPlaces(query, requestId),
    );
  }

  void _handleWorldSearchSubmitted(String value) {
    if (_worldPlaceResults.isNotEmpty) {
      _navigateToWorldPlace(_worldPlaceResults.first);
      return;
    }

    final query = value.trim();
    if (query.length < 3) {
      return;
    }

    _worldSearchDebounce?.cancel();
    final requestId = ++_worldSearchRequestId;
    setState(() {
      _isWorldSearchLoading = true;
      _worldSearchError = null;
    });
    _searchWorldPlaces(query, requestId);
  }

  void _clearWorldSearch() {
    _worldSearchDebounce?.cancel();
    _worldSearchController.clear();
    ++_worldSearchRequestId;

    setState(() {
      _worldSearchQuery = '';
      _worldPlaceResults = [];
      _worldSearchError = null;
      _isWorldSearchLoading = false;
    });

    _worldSearchFocusNode.requestFocus();
  }

  Future<void> _searchWorldPlaces(String query, int requestId) async {
    final accessToken = await _activeMapboxAccessToken();
    if (accessToken.isEmpty) {
      if (!mounted || requestId != _worldSearchRequestId) {
        return;
      }

      setState(() {
        _worldPlaceResults = [];
        _isWorldSearchLoading = false;
        _worldSearchError = 'Mapbox token unavailable for search';
      });
      return;
    }

    try {
      final uri = Uri.https('api.mapbox.com', '/search/geocode/v6/forward', {
        'q': query,
        'access_token': accessToken,
        'autocomplete': 'true',
        'limit': '5',
      });
      final response = await http.get(uri).timeout(const Duration(seconds: 8));

      if (!mounted || requestId != _worldSearchRequestId) {
        return;
      }

      if (response.statusCode != 200) {
        setState(() {
          _worldPlaceResults = [];
          _isWorldSearchLoading = false;
          _worldSearchError = 'Place search failed';
        });
        return;
      }

      final body = jsonDecode(response.body);
      final features = body is Map<String, dynamic>
          ? body['features'] as List<dynamic>? ?? []
          : <dynamic>[];
      final places = features
          .whereType<Map<String, dynamic>>()
          .map(WorldPlaceResult.fromFeature)
          .whereType<WorldPlaceResult>()
          .toList();

      setState(() {
        _worldPlaceResults = places;
        _isWorldSearchLoading = false;
        _worldSearchError = null;
      });
    } catch (_) {
      if (!mounted || requestId != _worldSearchRequestId) {
        return;
      }

      setState(() {
        _worldPlaceResults = [];
        _isWorldSearchLoading = false;
        _worldSearchError = 'Could not search places';
      });
    }
  }

  Future<void> _navigateToWorldPlace(WorldPlaceResult place) async {
    _worldSearchDebounce?.cancel();
    _worldSearchController.text = place.name;
    _worldSearchController.selection = TextSelection.collapsed(
      offset: place.name.length,
    );
    _worldSearchFocusNode.unfocus();

    await _clearHoleLayout();
    await _renderCourseMarkers();
    _selectedCourseId = null;

    if (mounted) {
      setState(() {
        _worldSearchQuery = place.name;
        _worldPlaceResults = [];
        _worldSearchError = null;
        _isWorldSearchLoading = false;
        _isDrawerVisible = false;
      });
    } else {
      _worldSearchQuery = place.name;
      _worldPlaceResults = [];
      _worldSearchError = null;
      _isWorldSearchLoading = false;
      _isDrawerVisible = false;
    }

    await _mapboxMap?.flyTo(
      CameraOptions(
        center: Point(coordinates: place.position),
        padding: MbxEdgeInsets(top: 150, left: 0, bottom: 80, right: 0),
        zoom: 13.6,
        bearing: 0,
        pitch: 0,
      ),
      MapAnimationOptions(duration: 800),
    );
  }

  Future<void> _showHoleLayout(MapMarker course) async {
    final mapboxMap = _mapboxMap;
    if (mapboxMap == null) {
      return;
    }

    await _clearHoleLayout();
    await _renderCourseMarkers(hiddenCourseId: course.id);

    // Boundary polygons are created BEFORE the hole start/end pins so the
    // numbered start markers always paint on top of the polygon fill.
    final polygonManager =
        _boundaryPolygonManager ??= await mapboxMap.annotations
            .createPolygonAnnotationManager();
    final outlineManager =
        _boundaryOutlineManager ??= await mapboxMap.annotations
            .createPolylineAnnotationManager();
    final lineManager =
        _holeLineAnnotationManager ??= await mapboxMap.annotations
            .createPolylineAnnotationManager();
    final pointManager =
        _holePointAnnotationManager ??= await mapboxMap.annotations
            .createPointAnnotationManager();

    final holes = await _holesForCourse(course);
    final boundaries = _hardcodedCourseIds.contains(course.id)
        ? const <HoleBoundary>[]
        : await _boundariesForCourse(course.id);

    await renderHoleLayout(
      pointManager: pointManager,
      lineManager: lineManager,
      holes: holes,
    );

    await renderHoleBoundaries(
      polygonManager: polygonManager,
      outlineManager: outlineManager,
      vertexManager: null,
      boundaries: boundaries,
    );

    if (mounted) {
      setState(() {
        _isHoleLayoutVisible = true;
      });
    } else {
      _isHoleLayoutVisible = true;
    }

    await _fitCameraToHoles(holes);
  }

  Future<void> _clearHoleLayout() async {
    await clearHoleAnnotations(
      pointManager: _holePointAnnotationManager,
      lineManager: _holeLineAnnotationManager,
    );
    await clearBoundaryAnnotations(
      polygonManager: _boundaryPolygonManager,
      outlineManager: _boundaryOutlineManager,
      vertexManager: null,
    );
    _isHoleLayoutVisible = false;
  }

  Future<void> _returnToCourseView() async {
    if (!_isHoleLayoutVisible) {
      return;
    }

    await _clearHoleLayout();
    await _renderCourseMarkers();
    _selectedCourseId = null;

    if (mounted) {
      setState(() {
        _isDrawerVisible = true;
      });
    }

    await _mapboxMap?.flyTo(
      CameraOptions(
        center: Point(coordinates: _defaultCenter),
        padding: MbxEdgeInsets(top: 80, left: 0, bottom: 260, right: 0),
        zoom: 13.4,
        bearing: 0,
        pitch: 0,
      ),
      MapAnimationOptions(duration: 650),
    );
  }

  Future<List<HoleLayout>> _holesForCourse(MapMarker course) async {
    if (_hardcodedCourseIds.contains(course.id)) {
      return _holeSpecs
          .map(
            (spec) => HoleLayout(
              number: spec.number,
              start: Position(
                course.position.lng + spec.startLngOffset,
                course.position.lat + spec.startLatOffset,
              ),
              end: Position(
                course.position.lng + spec.endLngOffset,
                course.position.lat + spec.endLatOffset,
              ),
            ),
          )
          .toList();
    }

    final rows = await db.getAll(
      'SELECT hole_number, start_lng, start_lat, end_lng, end_lat '
      'FROM holes WHERE course_id = ? ORDER BY hole_number ASC',
      [course.id],
    );

    return rows
        .map((row) {
          final number = row['hole_number'];
          final startLng = row['start_lng'];
          final startLat = row['start_lat'];
          final endLng = row['end_lng'];
          final endLat = row['end_lat'];
          if (number is! int ||
              startLng is! num ||
              startLat is! num ||
              endLng is! num ||
              endLat is! num) {
            return null;
          }
          return HoleLayout(
            number: number,
            start: Position(startLng.toDouble(), startLat.toDouble()),
            end: Position(endLng.toDouble(), endLat.toDouble()),
          );
        })
        .whereType<HoleLayout>()
        .toList();
  }

  // Joins `hole_boundary_points` against `holes` so we can group vertices
  // by hole_number (for stable ordering with the rest of the layout) while
  // still using the hole_id-keyed boundary table.
  Future<List<HoleBoundary>> _boundariesForCourse(String courseId) async {
    final rows = await db.getAll(
      'SELECT h.hole_number AS hole_number, b.lng AS lng, b.lat AS lat '
      'FROM hole_boundary_points b '
      'JOIN holes h ON h.id = b.hole_id '
      'WHERE b.course_id = ? '
      'ORDER BY h.hole_number ASC, b.vertex_index ASC',
      [courseId],
    );

    final byHole = <int, List<Position>>{};
    for (final row in rows) {
      final number = row['hole_number'];
      final lng = row['lng'];
      final lat = row['lat'];
      if (number is! int || lng is! num || lat is! num) continue;
      byHole
          .putIfAbsent(number, () => <Position>[])
          .add(Position(lng.toDouble(), lat.toDouble()));
    }

    final entries = byHole.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return [
      for (final e in entries) HoleBoundary(number: e.key, vertices: e.value),
    ];
  }

  Future<void> _fitCameraToHoles(List<HoleLayout> holes) async {
    final mapboxMap = _mapboxMap;
    if (mapboxMap == null || holes.isEmpty) {
      return;
    }

    final positions = [
      for (final hole in holes) ...[hole.start, hole.end],
    ];

    final minLng = positions
        .map((position) => position.lng)
        .reduce((value, element) => value < element ? value : element);
    final maxLng = positions
        .map((position) => position.lng)
        .reduce((value, element) => value > element ? value : element);
    final minLat = positions
        .map((position) => position.lat)
        .reduce((value, element) => value < element ? value : element);
    final maxLat = positions
        .map((position) => position.lat)
        .reduce((value, element) => value > element ? value : element);

    await mapboxMap.flyTo(
      CameraOptions(
        center: Point(
          coordinates: Position(
            (minLng + maxLng) / 2,
            ((minLat + maxLat) / 2) - 0.00025,
          ),
        ),
        zoom: 15.5,
        bearing: 0,
        pitch: 0,
      ),
      MapAnimationOptions(duration: 850),
    );
  }

  void _closeDrawer() {
    setState(() {
      _isDrawerVisible = false;
    });
  }

  Future<void> _openCreateCoursePage() async {
    Position? initialCenter;
    final mapboxMap = _mapboxMap;
    if (mapboxMap != null) {
      try {
        final state = await mapboxMap.getCameraState();
        initialCenter = state.center.coordinates;
      } catch (_) {
        // Fall back to the default camera below.
      }
    }

    if (!mounted) return;

    final createdCourseId = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => CreateCoursePage(initialCenter: initialCenter),
      ),
    );

    if (!mounted || createdCourseId == null) return;

    // The db.watch subscription has already (or will) refresh _userCourses.
    // Look up the new marker so we can fly to it; fall back to retrying once
    // the stream catches up if it isn't visible yet.
    final marker = _markerForId(createdCourseId);
    if (marker != null) {
      await _navigateToMarker(marker);
    }
  }

  @override
  Widget build(BuildContext context) {
    final selectedCourse = _selectedCourseId == null
        ? null
        : _markerForId(_selectedCourseId!);

    return Scaffold(
      body: Stack(
        children: [
          MapWidget(
            key: const ValueKey('mapWidget'),
            styleUri: MapboxStyles.STANDARD,
            cameraOptions: CameraOptions(
              center: Point(coordinates: _defaultCenter),
              zoom: 13.4,
              bearing: 0,
              pitch: 0,
            ),
            onMapCreated: _onMapCreated,
          ),
          _MapHeader(
            onBack: _returnToCourseView,
            wind: _wind,
            onWindTap: _refreshWind,
          ),
          _WorldPlaceSearchOverlay(
            controller: _worldSearchController,
            focusNode: _worldSearchFocusNode,
            query: _worldSearchQuery,
            results: _worldPlaceResults,
            isLoading: _isWorldSearchLoading,
            errorMessage: _worldSearchError,
            onChanged: _handleWorldSearchChanged,
            onSubmitted: _handleWorldSearchSubmitted,
            onClear: _clearWorldSearch,
            onPlaceSelected: _navigateToWorldPlace,
          ),
          if (_isDrawerVisible)
            if (_isHoleLayoutVisible && selectedCourse != null)
              _CourseDetailBottomSheet(
                course: selectedCourse,
                onClose: _closeDrawer,
              )
            else
              _MarkerBottomSheet(
                markers: _filteredMarkers,
                searchController: _searchController,
                searchFocusNode: _searchFocusNode,
                searchQuery: _searchQuery,
                onSearchChanged: _handleSearchChanged,
                onSearchSubmitted: _handleSearchSubmitted,
                onClearSearch: _clearSearch,
                onMarkerSelected: _navigateToMarker,
                onClose: _closeDrawer,
                onCreateCourse: _openCreateCoursePage,
              ),
        ],
      ),
    );
  }
}

class MapMarker {
  const MapMarker({
    required this.id,
    required this.name,
    required this.city,
    required this.distance,
    required this.holes,
    required this.difficulty,
    required this.layoutType,
    required this.position,
  });

  final String id;
  final String name;
  final String city;
  final String distance;
  final int holes;
  final String difficulty;
  final String layoutType;
  final Position position;
}

class WorldPlaceResult {
  const WorldPlaceResult({
    required this.name,
    required this.address,
    required this.position,
  });

  final String name;
  final String address;
  final Position position;

  static WorldPlaceResult? fromFeature(Map<String, dynamic> feature) {
    final properties = feature['properties'] is Map<String, dynamic>
        ? feature['properties'] as Map<String, dynamic>
        : <String, dynamic>{};
    final geometry = feature['geometry'] is Map<String, dynamic>
        ? feature['geometry'] as Map<String, dynamic>
        : <String, dynamic>{};

    final propertyCoordinates = properties['coordinates'];
    double? lng;
    double? lat;
    if (propertyCoordinates is Map<String, dynamic>) {
      lng = _numberFromJson(propertyCoordinates['longitude']);
      lat = _numberFromJson(propertyCoordinates['latitude']);
    }

    final geometryCoordinates = geometry['coordinates'];
    if ((lng == null || lat == null) &&
        geometryCoordinates is List<dynamic> &&
        geometryCoordinates.length >= 2) {
      lng = _numberFromJson(geometryCoordinates[0]);
      lat = _numberFromJson(geometryCoordinates[1]);
    }

    if (lng == null || lat == null) {
      return null;
    }

    final name =
        _stringFromJson(properties['name']) ??
        _stringFromJson(feature['text']) ??
        'Unnamed place';
    final address =
        _stringFromJson(properties['full_address']) ??
        _stringFromJson(properties['place_formatted']) ??
        _stringFromJson(feature['place_name']) ??
        '';

    return WorldPlaceResult(
      name: name,
      address: address,
      position: Position(lng, lat),
    );
  }

  static double? _numberFromJson(Object? value) {
    if (value is num) {
      return value.toDouble();
    }

    if (value is String) {
      return double.tryParse(value);
    }

    return null;
  }

  static String? _stringFromJson(Object? value) {
    if (value is String && value.trim().isNotEmpty) {
      return value;
    }

    return null;
  }
}

class _HoleSpec {
  const _HoleSpec(
    this.number,
    this.startLngOffset,
    this.startLatOffset,
    this.endLngOffset,
    this.endLatOffset,
  );

  final int number;
  final double startLngOffset;
  final double startLatOffset;
  final double endLngOffset;
  final double endLatOffset;
}

const _holeSpecs = [
  _HoleSpec(1, -0.0001, -0.0012, -0.0011, -0.0016),
  _HoleSpec(2, -0.0014, -0.0002, -0.0019, 0.0004),
  _HoleSpec(3, -0.0007, 0.0008, 0.0003, 0.0013),
  _HoleSpec(4, -0.0002, 0.0022, -0.0014, 0.0019),
  _HoleSpec(5, 0.0005, 0.0021, 0.0009, 0.0008),
  _HoleSpec(6, 0.0017, -0.0003, 0.0022, -0.0001),
  _HoleSpec(7, -0.0011, -0.0007, -0.0019, -0.0015),
  _HoleSpec(8, 0.0008, -0.0017, 0.0023, -0.0010),
];

class _MapHeader extends StatelessWidget {
  const _MapHeader({
    required this.onBack,
    required this.wind,
    required this.onWindTap,
  });

  final VoidCallback onBack;
  final WindReading? wind;
  final VoidCallback onWindTap;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
        child: Row(
          children: [
            _RoundMapButton(icon: Icons.chevron_left, onPressed: onBack),
            const Spacer(),
            WindIndicator(reading: wind, onTap: onWindTap),
          ],
        ),
      ),
    );
  }
}

class _RoundMapButton extends StatelessWidget {
  const _RoundMapButton({required this.icon, required this.onPressed});

  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white,
      shape: const CircleBorder(),
      elevation: 4,
      shadowColor: Colors.black26,
      child: IconButton(
        icon: Icon(icon),
        color: const Color(0xFF222222),
        onPressed: onPressed,
      ),
    );
  }
}

class _WorldPlaceSearchOverlay extends StatelessWidget {
  const _WorldPlaceSearchOverlay({
    required this.controller,
    required this.focusNode,
    required this.query,
    required this.results,
    required this.isLoading,
    required this.errorMessage,
    required this.onChanged,
    required this.onSubmitted,
    required this.onClear,
    required this.onPlaceSelected,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String query;
  final List<WorldPlaceResult> results;
  final bool isLoading;
  final String? errorMessage;
  final ValueChanged<String> onChanged;
  final ValueChanged<String> onSubmitted;
  final VoidCallback onClear;
  final ValueChanged<WorldPlaceResult> onPlaceSelected;

  @override
  Widget build(BuildContext context) {
    final hasSearchText = query.trim().isNotEmpty;
    final hasSearchableQuery = query.trim().length >= 3;
    final shouldShowPanel =
        isLoading ||
        errorMessage != null ||
        results.isNotEmpty ||
        hasSearchableQuery;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 66, 20, 0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Material(
              color: Colors.white,
              elevation: 4,
              shadowColor: Colors.black26,
              borderRadius: BorderRadius.circular(18),
              child: TextField(
                controller: controller,
                focusNode: focusNode,
                onChanged: onChanged,
                onSubmitted: onSubmitted,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  border: InputBorder.none,
                  hintText: 'Search anywhere in the world',
                  hintStyle: const TextStyle(
                    color: Color(0xFF8B8B8B),
                    fontSize: 16,
                  ),
                  prefixIcon: const Icon(
                    Icons.travel_explore,
                    color: Color(0xFF222222),
                  ),
                  suffixIcon: hasSearchText
                      ? IconButton(
                          icon: const Icon(Icons.clear),
                          color: const Color(0xFF8B8B8B),
                          onPressed: onClear,
                        )
                      : null,
                  contentPadding: const EdgeInsets.symmetric(vertical: 17),
                ),
                style: const TextStyle(color: Color(0xFF222222), fontSize: 16),
              ),
            ),
            if (shouldShowPanel) ...[
              const SizedBox(height: 8),
              Material(
                color: Colors.white,
                elevation: 4,
                shadowColor: Colors.black26,
                borderRadius: BorderRadius.circular(18),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: _WorldPlaceSearchResults(
                      results: results,
                      isLoading: isLoading,
                      errorMessage: errorMessage,
                      onPlaceSelected: onPlaceSelected,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _WorldPlaceSearchResults extends StatelessWidget {
  const _WorldPlaceSearchResults({
    required this.results,
    required this.isLoading,
    required this.errorMessage,
    required this.onPlaceSelected,
  });

  final List<WorldPlaceResult> results;
  final bool isLoading;
  final String? errorMessage;
  final ValueChanged<WorldPlaceResult> onPlaceSelected;

  @override
  Widget build(BuildContext context) {
    if (isLoading) {
      return const Padding(
        padding: EdgeInsets.all(18),
        child: Row(
          children: [
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 12),
            Text('Searching places...'),
          ],
        ),
      );
    }

    if (errorMessage != null) {
      return Padding(
        padding: const EdgeInsets.all(18),
        child: Text(
          errorMessage!,
          style: const TextStyle(color: Color(0xFF8A8A8A), fontSize: 15),
        ),
      );
    }

    if (results.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(18),
        child: Text(
          'No places found',
          style: TextStyle(color: Color(0xFF8A8A8A), fontSize: 15),
        ),
      );
    }

    return ListView.separated(
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      itemCount: results.length,
      separatorBuilder: (context, index) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final place = results[index];
        return ListTile(
          leading: const Icon(Icons.place_outlined, color: Color(0xFF222222)),
          title: Text(
            place.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          subtitle: place.address.isEmpty
              ? null
              : Text(
                  place.address,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
          onTap: () => onPlaceSelected(place),
        );
      },
    );
  }
}

class _MarkerBottomSheet extends StatelessWidget {
  const _MarkerBottomSheet({
    required this.markers,
    required this.searchController,
    required this.searchFocusNode,
    required this.searchQuery,
    required this.onSearchChanged,
    required this.onSearchSubmitted,
    required this.onClearSearch,
    required this.onMarkerSelected,
    required this.onClose,
    required this.onCreateCourse,
  });

  final List<MapMarker> markers;
  final TextEditingController searchController;
  final FocusNode searchFocusNode;
  final String searchQuery;
  final ValueChanged<String> onSearchChanged;
  final ValueChanged<String> onSearchSubmitted;
  final VoidCallback onClearSearch;
  final ValueChanged<MapMarker> onMarkerSelected;
  final VoidCallback onClose;
  final VoidCallback onCreateCourse;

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
            children: [
              Container(
                width: 74,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFFE1E1E1),
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              const SizedBox(height: 26),
              _SearchBar(
                controller: searchController,
                focusNode: searchFocusNode,
                query: searchQuery,
                onChanged: onSearchChanged,
                onSubmitted: onSearchSubmitted,
                onClear: onClearSearch,
                onClose: onClose,
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.black,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                  onPressed: onCreateCourse,
                  icon: const Icon(Icons.add_location_alt_outlined, size: 20),
                  label: const Text(
                    'Create course',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              const SizedBox(height: 22),
              const Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'SUGGESTED',
                  style: TextStyle(
                    color: Color(0xFF7B7B7B),
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (markers.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Text(
                    'No places found',
                    style: TextStyle(color: Color(0xFF8A8A8A), fontSize: 15),
                  ),
                )
              else
                for (final marker in markers) ...[
                  _MarkerListTile(
                    marker: marker,
                    onTap: () => onMarkerSelected(marker),
                  ),
                  if (marker != markers.last) const Divider(height: 28),
                ],
            ],
          ),
        ),
      ),
    );
  }
}

class _CourseDetailBottomSheet extends StatelessWidget {
  const _CourseDetailBottomSheet({required this.course, required this.onClose});

  final MapMarker course;
  final VoidCallback onClose;

  void _openScoreRound(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ScoreRoundPage(course: course, holes: course.holes),
      ),
    );
  }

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
              Row(
                children: [
                  const SizedBox(width: 48),
                  Expanded(
                    child: Center(
                      child: Container(
                        width: 74,
                        height: 4,
                        decoration: BoxDecoration(
                          color: const Color(0xFFE1E1E1),
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ),
                  ),
                  Material(
                    color: const Color(0xFFF6F7F8),
                    shape: const CircleBorder(),
                    child: IconButton(
                      icon: const Icon(Icons.close),
                      color: const Color(0xFF222222),
                      onPressed: onClose,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Text(
                course.name,
                style: const TextStyle(
                  color: Color(0xFF222222),
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Text(
                    course.city,
                    style: const TextStyle(
                      color: Color(0xFF8A8A8A),
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Icon(
                    Icons.location_on_outlined,
                    size: 16,
                    color: Color(0xFF222222),
                  ),
                  Text(
                    course.distance,
                    style: const TextStyle(
                      color: Color(0xFF222222),
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              const _SyncStatusPill(),
              const SizedBox(height: 16),
              Row(
                children: [
                  _CourseStatChip(label: '${course.holes} holes'),
                  const SizedBox(width: 8),
                  _CourseStatChip(label: course.difficulty),
                  const SizedBox(width: 8),
                  _CourseStatChip(label: course.layoutType),
                ],
              ),
              const SizedBox(height: 22),
              const Text(
                'PREVIOUS ROUNDS',
                style: TextStyle(
                  color: Color(0xFF7B7B7B),
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.2,
                ),
              ),
              const SizedBox(height: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 180),
                child: _RoundsHistoryList(courseId: course.id),
              ),
              const SizedBox(height: 16),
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
                  onPressed: () => _openScoreRound(context),
                  child: const Text(
                    'Score a round',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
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

class _SyncStatusPill extends StatelessWidget {
  const _SyncStatusPill();

  @override
  Widget build(BuildContext context) {
    if (!ps_config.isPowerSyncConfigured) {
      return const _StatusBadge(
        color: Color(0xFFFEF3C7),
        textColor: Color(0xFF92400E),
        icon: Icons.cloud_off_outlined,
        label: 'PowerSync not configured · writes stay local',
      );
    }

    return StreamBuilder<SyncStatus>(
      stream: db.statusStream,
      initialData: db.currentStatus,
      builder: (context, snapshot) {
        final status = snapshot.data;
        final connected = status?.connected ?? false;
        final uploading = status?.uploading ?? false;
        final downloading = status?.downloading ?? false;
        final hasSynced = status?.hasSynced ?? false;
        final error = status?.lastSyncedAt == null
            ? status?.downloadError ?? status?.uploadError
            : null;

        if (error != null) {
          return _StatusBadge(
            color: const Color(0xFFFEE2E2),
            textColor: const Color(0xFFB91C1C),
            icon: Icons.error_outline,
            label: 'Sync error · will retry',
          );
        }

        if (!connected) {
          return const _StatusBadge(
            color: Color(0xFFFEF3C7),
            textColor: Color(0xFF92400E),
            icon: Icons.cloud_off_outlined,
            label: 'Offline · changes queued locally',
          );
        }

        if (uploading || downloading) {
          return _StatusBadge(
            color: const Color(0xFFDBEAFE),
            textColor: const Color(0xFF1D4ED8),
            icon: Icons.sync,
            label: uploading ? 'Uploading changes...' : 'Syncing...',
          );
        }

        return _StatusBadge(
          color: const Color(0xFFDCFCE7),
          textColor: const Color(0xFF166534),
          icon: Icons.cloud_done_outlined,
          label: hasSynced ? 'Synced with Supabase' : 'Connected',
        );
      },
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({
    required this.color,
    required this.textColor,
    required this.icon,
    required this.label,
  });

  final Color color;
  final Color textColor;
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: textColor),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              label,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: textColor,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RoundsHistoryList extends StatelessWidget {
  const _RoundsHistoryList({required this.courseId});

  final String courseId;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<Map<String, Object?>>>(
      stream: db
          .watch(
            'SELECT id, played_at, total_throws FROM rounds '
            'WHERE course_id = ? ORDER BY played_at DESC LIMIT 20',
            parameters: [courseId],
          )
          .map(
            (rs) => rs.map((row) => Map<String, Object?>.from(row)).toList(),
          ),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 18),
            child: Center(
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          );
        }

        final rows = snapshot.data ?? const [];
        if (rows.isEmpty) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 18),
            child: Text(
              'No rounds yet · tap "Score a round" to log one.',
              style: TextStyle(color: Color(0xFF8A8A8A), fontSize: 14),
            ),
          );
        }

        return ListView.separated(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          itemCount: rows.length,
          separatorBuilder: (context, index) => const Divider(height: 14),
          itemBuilder: (context, index) {
            final row = rows[index];
            final playedAt = DateTime.tryParse(
              (row['played_at'] as String?) ?? '',
            )?.toLocal();
            final label = playedAt == null
                ? 'Saved round'
                : _formatPlayedAt(playedAt);
            final totalThrows = row['total_throws'] as int? ?? 0;

            return Row(
              children: [
                const Icon(
                  Icons.flag_outlined,
                  size: 20,
                  color: Color(0xFF222222),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    label,
                    style: const TextStyle(
                      color: Color(0xFF222222),
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  '$totalThrows throws',
                  style: const TextStyle(
                    color: Color(0xFF222222),
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  static String _formatPlayedAt(DateTime when) {
    String twoDigit(int v) => v.toString().padLeft(2, '0');
    return '${when.year}-${twoDigit(when.month)}-${twoDigit(when.day)} '
        '${twoDigit(when.hour)}:${twoDigit(when.minute)}';
  }
}

class _CourseStatChip extends StatelessWidget {
  const _CourseStatChip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Flexible(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: const Color(0xFFF4F5F6),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          label,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Color(0xFF222222),
            fontSize: 12,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class _SearchBar extends StatelessWidget {
  const _SearchBar({
    required this.controller,
    required this.focusNode,
    required this.query,
    required this.onChanged,
    required this.onSubmitted,
    required this.onClear,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String query;
  final ValueChanged<String> onChanged;
  final ValueChanged<String> onSubmitted;
  final VoidCallback onClear;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Container(
            height: 54,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border.all(color: const Color(0xFFE9E9E9)),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              children: [
                const Icon(Icons.search, color: Color(0xFF8B8B8B)),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: controller,
                    focusNode: focusNode,
                    onChanged: onChanged,
                    onSubmitted: onSubmitted,
                    textInputAction: TextInputAction.search,
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      hintText: 'Search for Places',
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
                if (query.isNotEmpty)
                  IconButton(
                    icon: const Icon(Icons.clear),
                    color: const Color(0xFF8B8B8B),
                    onPressed: onClear,
                  )
                else
                  const Icon(
                    Icons.keyboard_arrow_down,
                    color: Color(0xFF8B8B8B),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 12),
        Material(
          color: const Color(0xFFF6F7F8),
          shape: const CircleBorder(),
          child: IconButton(
            icon: const Icon(Icons.close),
            color: const Color(0xFF222222),
            onPressed: onClose,
          ),
        ),
      ],
    );
  }
}

class _MarkerListTile extends StatelessWidget {
  const _MarkerListTile({required this.marker, required this.onTap});

  final MapMarker marker;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Row(
        children: [
          const Icon(Icons.sports_golf, size: 24, color: Color(0xFF222222)),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  marker.name,
                  style: const TextStyle(
                    color: Color(0xFF222222),
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Text(
                      marker.city,
                      style: const TextStyle(
                        color: Color(0xFF8A8A8A),
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Icon(
                      Icons.location_on_outlined,
                      size: 15,
                      color: Color(0xFF222222),
                    ),
                    Flexible(
                      child: Text(
                        marker.distance,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFF222222),
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const Icon(Icons.chevron_right, color: Color(0xFF222222)),
        ],
      ),
    );
  }
}
