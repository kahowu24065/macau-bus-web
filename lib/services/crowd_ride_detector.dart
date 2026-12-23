import 'dart:math';
import 'package:latlong2/latlong.dart';

/// Minimal stop descriptor required for local on-device bus-ride matching.
class CrowdStopPoint {
  final int seq;
  final String code;
  final double lat;
  final double lng;

  const CrowdStopPoint({
    required this.seq,
    required this.code,
    required this.lat,
    required this.lng,
  });

  bool get hasValidCoord => lat.abs() > 1 && lng.abs() > 1;
}

/// Anonymized stop-to-stop travel time sample. Contains ZERO raw GPS tracks or PII.
class CrowdHopSample {
  final String sessionId;
  final String route;
  final String dir;
  final int fromSeq;
  final int toSeq;
  final String fromCode;
  final String toCode;
  final double sec;
  final int tsMs;
  final int dwellMs;
  final double maxCrossM;
  final double avgSpeedKmh;
  final double segM;

  const CrowdHopSample({
    required this.sessionId,
    required this.route,
    required this.dir,
    required this.fromSeq,
    required this.toSeq,
    required this.fromCode,
    required this.toCode,
    required this.sec,
    required this.tsMs,
    required this.dwellMs,
    required this.maxCrossM,
    required this.avgSpeedKmh,
    required this.segM,
  });

  Map<String, dynamic> toPayloadJson() => {
        'sessionId': sessionId,
        'route': route,
        'dir': dir,
        'hops': [
          {
            'fromSeq': fromSeq,
            'toSeq': toSeq,
            'fromCode': fromCode,
            'toCode': toCode,
            'sec': double.parse(sec.toStringAsFixed(1)),
            'ts': tsMs,
            'dwellMs': dwellMs,
            'maxCrossM': double.parse(maxCrossM.toStringAsFixed(1)),
            'avgSpeedKmh': double.parse(avgSpeedKmh.toStringAsFixed(1)),
            'segM': double.parse(segM.toStringAsFixed(1)),
          }
        ],
      };
}

enum CrowdRideStopReason {
  none,
  offRoute,
  alightedWalking,
  stationary,
  reachedTerminus,
  alightingAlarmFired,
  maxDurationReached,
  routeChanged,
  appBackgrounded,
  disabled,
}

class CrowdRideStepResult {
  final CrowdHopSample? completedHop;
  final CrowdRideStopReason stoppedReason;
  final bool sessionActive;

  const CrowdRideStepResult({
    this.completedHop,
    this.stoppedReason = CrowdRideStopReason.none,
    this.sessionActive = false,
  });
}

/// On-device bus ride & stop-to-stop hop detector with strict privacy and auto-stop rules.
///
/// Key safety guarantees:
/// - Runs strictly in memory using an ephemeral random session ID rotated on every ride.
/// - Never transmits raw GPS coordinates, device IDs, or user identifiers.
/// - Automatically stops when the rider alights (off-route, walking speed, stationary,
///   reached terminus, alighting alarm fired, backgrounded, or 90-minute hard cap).
class CrowdRideDetector {
  static const double stopMatchRadiusM = 45.0;
  static const double maxCorridorCrossM = 45.0;
  static const double offRouteThresholdM = 90.0;
  static const int offRouteMaxStreak = 3;
  static const double walkingSpeedMaxMps = 1.67; // ~6 km/h
  static const Duration walkingAutoStopDuration = Duration(seconds: 150);
  static const double stationaryRadiusM = 20.0;
  static const Duration stationaryAutoStopDuration = Duration(minutes: 5);
  static const Duration maxSessionDuration = Duration(minutes: 90);
  static const double minHopSec = 15.0;
  static const double maxHopSec = 900.0;
  static const double minAvgSpeedKmh = 6.0;
  static const double maxAvgSpeedKmh = 65.0;

  final Distance _distance = const Distance();
  final Random _rng;

  String _sessionId;
  String? _activeRoute;
  String? _activeDir;
  DateTime? _sessionStartedAt;

  int? _lastStopSeq;
  String _lastStopCode = '';
  LatLng? _lastStopCoord;
  DateTime? _lastStopEnterAt;
  DateTime? _lastStopLeaveAt;
  bool _insideLastStop = false;
  double _maxCrossSinceLastStop = 0.0;

  int _offRouteStreak = 0;
  DateTime? _walkingSince;
  LatLng? _stationaryAnchor;
  DateTime? _stationarySince;

  CrowdRideDetector({Random? random})
      : _rng = random ?? Random.secure(),
        _sessionId = _generateEphemeralId(random ?? Random.secure());

  String get sessionId => _sessionId;
  bool get isSessionActive => _lastStopSeq != null && _activeRoute != null;
  String? get activeRoute => _activeRoute;
  int? get lastMatchedStopSeq => _lastStopSeq;

  static String _generateEphemeralId(Random rng) {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final buf = StringBuffer('r_');
    for (int i = 0; i < 20; i++) {
      buf.write(chars[rng.nextInt(chars.length)]);
    }
    return buf.toString();
  }

  void stopSession([CrowdRideStopReason reason = CrowdRideStopReason.disabled]) {
    _activeRoute = null;
    _activeDir = null;
    _sessionStartedAt = null;
    _lastStopSeq = null;
    _lastStopCode = '';
    _lastStopCoord = null;
    _lastStopEnterAt = null;
    _lastStopLeaveAt = null;
    _insideLastStop = false;
    _maxCrossSinceLastStop = 0.0;
    _offRouteStreak = 0;
    _walkingSince = null;
    _stationaryAnchor = null;
    _stationarySince = null;
    _sessionId = _generateEphemeralId(_rng);
  }

  /// Distance in meters from [p] to the closest segment of [chain].
  double distanceToCorridorM(LatLng p, List<LatLng> chain) {
    if (chain.isEmpty) return double.infinity;
    if (chain.length == 1) {
      return _distance.as(LengthUnit.Meter, p, chain.first);
    }
    final lat0Rad = p.latitude * pi / 180.0;
    final kx = cos(lat0Rad) * 111320.0;
    const ky = 110574.0;
    final px = p.longitude * kx;
    final py = p.latitude * ky;

    double best = double.infinity;
    for (int i = 0; i < chain.length - 1; i++) {
      final a = chain[i];
      final b = chain[i + 1];
      final ax = a.longitude * kx;
      final ay = a.latitude * ky;
      final bx = b.longitude * kx;
      final by = b.latitude * ky;
      final dx = bx - ax;
      final dy = by - ay;
      final len2 = dx * dx + dy * dy;
      double t = len2 > 0 ? ((px - ax) * dx + (py - ay) * dy) / len2 : 0.0;
      if (t < 0.0) t = 0.0;
      if (t > 1.0) t = 1.0;
      final qx = ax + t * dx;
      final qy = ay + t * dy;
      final d = sqrt((px - qx) * (px - qx) + (py - qy) * (py - qy));
      if (d < best) best = d;
    }
    return best;
  }

  CrowdRideStepResult onPositionSample({
    required LatLng point,
    required double speedMps,
    required DateTime timestamp,
    required String route,
    required String dir,
    required List<CrowdStopPoint> stops,
    List<LatLng>? polyline,
  }) {
    final cleanRoute = route.trim().toUpperCase();
    final cleanDir = dir.trim();
    if (cleanRoute.isEmpty || stops.length < 2) {
      return const CrowdRideStepResult();
    }

    // Route or direction changed -> cleanly end previous ride session.
    if (_activeRoute != null &&
        (_activeRoute != cleanRoute || _activeDir != cleanDir)) {
      stopSession(CrowdRideStopReason.routeChanged);
    }

    // Hard 90-minute session cap -> auto-stop to prevent indefinite tracking.
    if (_sessionStartedAt != null &&
        timestamp.difference(_sessionStartedAt!) > maxSessionDuration) {
      stopSession(CrowdRideStopReason.maxDurationReached);
      return const CrowdRideStepResult(
        stoppedReason: CrowdRideStopReason.maxDurationReached,
      );
    }

    final validStops = stops.where((s) => s.hasValidCoord).toList(growable: false);
    if (validStops.length < 2) return const CrowdRideStepResult();

    final corridor = (polyline != null && polyline.length >= 2)
        ? polyline
        : validStops.map((s) => LatLng(s.lat, s.lng)).toList(growable: false);

    final crossM = distanceToCorridorM(point, corridor);

    // Off-route auto-stop (3 consecutive samples > 90m away from route corridor).
    if (crossM > offRouteThresholdM) {
      if (isSessionActive) {
        _offRouteStreak += 1;
        if (_offRouteStreak >= offRouteMaxStreak) {
          stopSession(CrowdRideStopReason.offRoute);
          return const CrowdRideStepResult(
            stoppedReason: CrowdRideStopReason.offRoute,
          );
        }
      }
      return CrowdRideStepResult(sessionActive: isSessionActive);
    }
    _offRouteStreak = 0;

    if (isSessionActive && crossM > _maxCrossSinceLastStop) {
      _maxCrossSinceLastStop = crossM;
    }

    // Match nearest stop within stopMatchRadiusM first so walking detection
    // knows immediately when the rider has left the previous stop.
    CrowdStopPoint? matched;
    double matchedDist = double.infinity;
    for (final stop in validStops) {
      final d = _distance.as(LengthUnit.Meter, point, LatLng(stop.lat, stop.lng));
      if (d <= stopMatchRadiusM && d < matchedDist) {
        // Prefer forward progression when multiple stops are nearby (e.g. loop/close poles)
        if (_lastStopSeq != null && stop.seq < _lastStopSeq!) continue;
        matchedDist = d;
        matched = stop;
      }
    }

    if (matched == null && _insideLastStop) {
      _insideLastStop = false;
      _lastStopLeaveAt = timestamp;
    }

    // Stationary & walking-speed alighting detection (only once a ride has started).
    if (isSessionActive) {
      if (_stationaryAnchor == null) {
        _stationaryAnchor = point;
        _stationarySince = timestamp;
      } else {
        final movedM = _distance.as(LengthUnit.Meter, _stationaryAnchor!, point);
        if (movedM >= stationaryRadiusM) {
          _stationaryAnchor = point;
          _stationarySince = timestamp;
        } else if (_stationarySince != null &&
            timestamp.difference(_stationarySince!) >= stationaryAutoStopDuration) {
          stopSession(CrowdRideStopReason.stationary);
          return const CrowdRideStepResult(
            stoppedReason: CrowdRideStopReason.stationary,
          );
        }
      }

      if (speedMps >= 0 && speedMps < walkingSpeedMaxMps && !_insideLastStop) {
        _walkingSince ??= timestamp;
        if (timestamp.difference(_walkingSince!) >= walkingAutoStopDuration) {
          stopSession(CrowdRideStopReason.alightedWalking);
          return const CrowdRideStepResult(
            stoppedReason: CrowdRideStopReason.alightedWalking,
          );
        }
      } else if (speedMps >= walkingSpeedMaxMps) {
        _walkingSince = null;
      }
    }

    if (matched == null) {
      return CrowdRideStepResult(sessionActive: isSessionActive);
    }

    final matchedCoord = LatLng(matched.lat, matched.lng);

    // First stop observed on this route: anchor ride start (nothing uploaded yet).
    if (_lastStopSeq == null) {
      _activeRoute = cleanRoute;
      _activeDir = cleanDir;
      _sessionStartedAt = timestamp;
      _lastStopSeq = matched.seq;
      _lastStopCode = matched.code;
      _lastStopCoord = matchedCoord;
      _lastStopEnterAt = timestamp;
      _lastStopLeaveAt = null;
      _insideLastStop = true;
      _maxCrossSinceLastStop = crossM;
      _stationaryAnchor = point;
      _stationarySince = timestamp;
      return const CrowdRideStepResult(sessionActive: true);
    }

    // Still at the same stop -> update dwell state.
    if (matched.seq == _lastStopSeq) {
      _insideLastStop = true;
      return const CrowdRideStepResult(sessionActive: true);
    }

    // Progressed forward!
    CrowdHopSample? emitted;
    if (matched.seq == _lastStopSeq! + 1 &&
        _lastStopEnterAt != null &&
        _lastStopCoord != null) {
      final sec = timestamp.difference(_lastStopEnterAt!).inMilliseconds / 1000.0;
      final straightM = _distance.as(LengthUnit.Meter, _lastStopCoord!, matchedCoord);
      final segM = max(40.0, straightM * 1.2);
      final avgSpeedKmh = sec > 0 ? (segM / sec) * 3.6 : 0.0;
      final dwellMs = _lastStopLeaveAt != null
          ? max(0, _lastStopLeaveAt!.difference(_lastStopEnterAt!).inMilliseconds)
          : 0;

      if (sec >= minHopSec &&
          sec <= maxHopSec &&
          avgSpeedKmh >= minAvgSpeedKmh &&
          avgSpeedKmh <= maxAvgSpeedKmh &&
          _maxCrossSinceLastStop <= maxCorridorCrossM) {
        emitted = CrowdHopSample(
          sessionId: _sessionId,
          route: cleanRoute,
          dir: cleanDir,
          fromSeq: _lastStopSeq!,
          toSeq: matched.seq,
          fromCode: _lastStopCode,
          toCode: matched.code,
          sec: sec,
          tsMs: timestamp.millisecondsSinceEpoch,
          dwellMs: dwellMs,
          maxCrossM: _maxCrossSinceLastStop,
          avgSpeedKmh: avgSpeedKmh,
          segM: segM,
        );
      }
    }

    // Reached final terminus stop -> emit final hop and immediately end session!
    final lastSeqOnRoute = stops.last.seq;
    if (matched.seq >= lastSeqOnRoute) {
      stopSession(CrowdRideStopReason.reachedTerminus);
      return CrowdRideStepResult(
        completedHop: emitted,
        stoppedReason: CrowdRideStopReason.reachedTerminus,
        sessionActive: false,
      );
    }

    // Advance anchor to the new stop.
    _lastStopSeq = matched.seq;
    _lastStopCode = matched.code;
    _lastStopCoord = matchedCoord;
    _lastStopEnterAt = timestamp;
    _lastStopLeaveAt = null;
    _insideLastStop = true;
    _maxCrossSinceLastStop = crossM;
    _walkingSince = null;

    return CrowdRideStepResult(
      completedHop: emitted,
      sessionActive: true,
    );
  }
}
