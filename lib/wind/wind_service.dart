import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;

class WindReading {
  WindReading({
    required this.speedKmh,
    required this.directionDeg,
    required this.fetchedAt,
  });

  /// Wind speed in km/h.
  final double speedKmh;

  /// Meteorological wind direction in degrees: the compass bearing the wind is
  /// blowing **from** (0° = from north, 90° = from east).
  final double directionDeg;

  final DateTime fetchedAt;

  static const _compassPoints = <String>[
    'N',
    'NE',
    'E',
    'SE',
    'S',
    'SW',
    'W',
    'NW',
  ];

  /// Cardinal label for the direction the wind is coming **from**.
  String get compass {
    final normalized = (directionDeg % 360 + 360) % 360;
    final index = ((normalized + 22.5) ~/ 45) % 8;
    return _compassPoints[index];
  }

  /// Rotation (in radians) for an upward-pointing arrow icon so it points in
  /// the direction the wind is blowing **to** (i.e. flipped 180° from the
  /// meteorological "from" direction).
  double get arrowRotationRad =>
      ((directionDeg + 180) % 360) * math.pi / 180.0;
}

/// Asks for permission and resolves the device's current coarse location.
/// Returns `null` (never throws) when location services are off, the user
/// denied permission, or the lookup times out.
Future<Position?> currentLocation() async {
  try {
    final servicesEnabled = await Geolocator.isLocationServiceEnabled();
    if (!servicesEnabled) {
      return null;
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      return null;
    }

    return await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.low,
        timeLimit: Duration(seconds: 10),
      ),
    );
  } catch (_) {
    return null;
  }
}

/// Fetches the current wind speed (km/h) and direction (degrees) for the given
/// coordinates from Open-Meteo. Returns `null` on any network/parse error so
/// callers can simply leave the previous reading in place.
Future<WindReading?> fetchWind(double lat, double lng) async {
  try {
    final uri = Uri.https('api.open-meteo.com', '/v1/forecast', {
      'latitude': lat.toStringAsFixed(4),
      'longitude': lng.toStringAsFixed(4),
      'current': 'wind_speed_10m,wind_direction_10m',
      'wind_speed_unit': 'kmh',
    });

    final response = await http.get(uri).timeout(const Duration(seconds: 8));
    if (response.statusCode != 200) {
      return null;
    }

    final body = jsonDecode(response.body);
    if (body is! Map<String, dynamic>) {
      return null;
    }
    final current = body['current'];
    if (current is! Map<String, dynamic>) {
      return null;
    }

    final speed = _numberFromJson(current['wind_speed_10m']);
    final direction = _numberFromJson(current['wind_direction_10m']);
    if (speed == null || direction == null) {
      return null;
    }

    return WindReading(
      speedKmh: speed,
      directionDeg: direction,
      fetchedAt: DateTime.now(),
    );
  } catch (_) {
    return null;
  }
}

double? _numberFromJson(Object? value) {
  if (value is num) {
    return value.toDouble();
  }
  if (value is String) {
    return double.tryParse(value);
  }
  return null;
}
