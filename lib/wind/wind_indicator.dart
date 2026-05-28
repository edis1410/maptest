import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_compass/flutter_compass.dart';

import 'wind_service.dart';

class WindIndicator extends StatelessWidget {
  const WindIndicator({super.key, required this.reading, this.onTap});

  final WindReading? reading;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final reading = this.reading;

    return Material(
      color: Colors.white,
      elevation: 4,
      shadowColor: Colors.black26,
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: reading == null
              ? const _WindPlaceholder()
              : _WindContent(reading: reading),
        ),
      ),
    );
  }
}

class _WindContent extends StatelessWidget {
  const _WindContent({required this.reading});

  final WindReading reading;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<CompassEvent>(
      stream: FlutterCompass.events,
      builder: (context, snapshot) {
        final heading = snapshot.data?.heading;
        final baseDeg = ((reading.directionDeg + 180) % 360 + 360) % 360;
        final effectiveDeg = heading == null
            ? baseDeg
            : ((baseDeg - heading) % 360 + 360) % 360;
        final angle = effectiveDeg * math.pi / 180.0;

        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Transform.rotate(
              angle: angle,
              child: const Icon(
                Icons.arrow_upward,
                size: 18,
                color: Color(0xFF186A8A),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '${reading.speedKmh.round()} km/h',
              style: const TextStyle(
                color: Color(0xFF222222),
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 4),
            Text(
              reading.compass,
              style: const TextStyle(
                color: Color(0xFF8A8A8A),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        );
      },
    );
  }
}

class _WindPlaceholder extends StatelessWidget {
  const _WindPlaceholder();

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: const [
        Icon(Icons.air, size: 18, color: Color(0xFFB5B5B5)),
        SizedBox(width: 6),
        Text(
          'Wind --',
          style: TextStyle(
            color: Color(0xFF8A8A8A),
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }
}
