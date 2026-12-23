import 'dart:math';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../models/bus.dart';
import '../models/bus_stop.dart';

/// Estimated traffic severity for a bus route segment based solely on live
/// moving-bus speed observations. Segments without a moving bus stay [unknown]
/// and render in the default route colour (never fabricated as live traffic).
enum SegmentTrafficLevel {
  unknown,
  smooth,
  slow,
  congested,
}

class ColoredRouteSegment {
  final int fromSeq;
  final int toSeq;
  final List<LatLng> points;
  final SegmentTrafficLevel level;
  final double estimatedSpeedKmh;

  const ColoredRouteSegment({
    required this.fromSeq,
    required this.toSeq,
    required this.points,
    required this.level,
    required this.estimatedSpeedKmh,
  });

  Color get color {
    switch (level) {
      case SegmentTrafficLevel.congested:
        return Colors.redAccent;
      case SegmentTrafficLevel.slow:
        return Colors.orangeAccent;
      case SegmentTrafficLevel.smooth:
        return const Color(0xFF22C55E);
      case SegmentTrafficLevel.unknown:
        return const Color.fromARGB(255, 114, 0, 162);
    }
  }
}

/// Classify a moving bus's speed (km/h) into a conservative congestion level.
/// Stopped buses (`atStop == true`) or invalid speeds (`<= 0`) are ignored.
SegmentTrafficLevel classifyBusSpeedKmh(double speedKmh) {
  if (!speedKmh.isFinite || speedKmh <= 0) return SegmentTrafficLevel.unknown;
  if (speedKmh < 10.0) return SegmentTrafficLevel.congested;
  if (speedKmh < 18.0) return SegmentTrafficLevel.slow;
  return SegmentTrafficLevel.smooth;
}

/// Build colored polyline overlays for segments that currently have at least
/// one moving bus with a plausible speed reading.
///
/// Returns an empty list whenever [enabled] is false, live data is stale/failed
/// ([isDataStale]), or no moving bus speed samples exist — guaranteeing the map
/// falls back cleanly to its original route colour.
List<ColoredRouteSegment> buildCongestionSegments({
  required bool enabled,
  required bool isDataStale,
  required List<List<LatLng>> routeLines,
  required List<BusStop> stops,
  required List<Bus> buses,
}) {
  if (!enabled || isDataStale || stops.length < 2 || buses.isEmpty) {
    return const [];
  }

  // Group live moving-bus speeds by segment index (currentStopSeq -> currentStopSeq + 1).
  final speedsBySeq = <int, List<double>>{};
  for (final bus in buses) {
    final seq = bus.currentStopSeq;
    if (seq < 1 || seq >= stops.length) continue;
    // Ignore buses currently dwelling at a stop (speed ~ 0 is boarding, not a traffic jam).
    if (bus.atStop) continue;
    final spd = bus.speed;
    if (!spd.isFinite || spd <= 0.5 || spd > 80.0) continue;
    speedsBySeq.putIfAbsent(seq, () => <double>[]).add(spd);
  }
  if (speedsBySeq.isEmpty) return const [];

  // Flatten polyline vertices into a single continuous chain when available.
  final chain = <LatLng>[];
  for (final line in routeLines) {
    for (final p in line) {
      if (chain.isEmpty ||
          chain.last.latitude != p.latitude ||
          chain.last.longitude != p.longitude) {
        chain.add(p);
      }
    }
  }

  // Map each stop seq -> closest vertex index on the polyline (monotonic).
  final stopVertexIdx = <int, int>{};
  if (chain.length >= 2) {
    int searchFrom = 0;
    for (final stop in stops) {
      if (stop.lat.abs() < 1 || stop.lng.abs() < 1) continue;
      int bestIdx = searchFrom;
      double bestD2 = double.infinity;
      for (int i = searchFrom; i < chain.length; i++) {
        final dLat = chain[i].latitude - stop.lat;
        final dLng = chain[i].longitude - stop.lng;
        final d2 = dLat * dLat + dLng * dLng;
        if (d2 < bestD2) {
          bestD2 = d2;
          bestIdx = i;
        }
      }
      stopVertexIdx[stop.seq] = bestIdx;
      searchFrom = bestIdx;
    }
  }

  final out = <ColoredRouteSegment>[];
  for (final entry in speedsBySeq.entries) {
    final fromSeq = entry.key;
    final toSeq = fromSeq + 1;
    final speeds = entry.value;
    // Conservative average when multiple buses are in the same segment.
    final avgSpeed = speeds.reduce((a, b) => a + b) / speeds.length;
    final level = classifyBusSpeedKmh(avgSpeed);
    if (level == SegmentTrafficLevel.unknown) continue;

    List<LatLng> segPoints = const [];
    final idxA = stopVertexIdx[fromSeq];
    final idxB = stopVertexIdx[toSeq];
    if (chain.length >= 2 && idxA != null && idxB != null && idxB > idxA) {
      segPoints = chain.sublist(idxA, min(chain.length, idxB + 1));
    } else {
      final a = stops.firstWhere((s) => s.seq == fromSeq, orElse: () => stops.first);
      final b = stops.firstWhere((s) => s.seq == toSeq, orElse: () => stops.last);
      if (a.lat.abs() > 1 && b.lat.abs() > 1) {
        segPoints = [LatLng(a.lat, a.lng), LatLng(b.lat, b.lng)];
      }
    }

    if (segPoints.length >= 2) {
      out.add(
        ColoredRouteSegment(
          fromSeq: fromSeq,
          toSeq: toSeq,
          points: segPoints,
          level: level,
          estimatedSpeedKmh: avgSpeed,
        ),
      );
    }
  }
  return out;
}
