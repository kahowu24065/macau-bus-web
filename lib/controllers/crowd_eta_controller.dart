import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/bus_stop.dart';
import '../services/crowd_hop_uploader.dart';
import '../services/crowd_ride_detector.dart';

/// Opt-in controller for anonymous passenger crowdsourced ETA timing.
///
/// Strictly OFF by default (`crowd_eta_opt_in = false`). Only activates when the
/// user explicitly agrees and toggles it ON in Settings, reuses the existing GPS
/// stream without requesting Always-background permissions, and automatically stops
/// when the rider alights, leaves the route, reaches the terminus, or backgrounds the app.
class CrowdEtaController extends ChangeNotifier {
  static const String optInPrefKey = 'crowd_eta_opt_in';

  final CrowdRideDetector _detector;
  final CrowdHopUploader _uploader;

  bool _enabled = false;
  bool _loaded = false;
  int _uploadedHopsCount = 0;
  CrowdRideStopReason _lastStopReason = CrowdRideStopReason.none;

  CrowdEtaController({
    CrowdRideDetector? detector,
    CrowdHopUploader? uploader,
  })  : _detector = detector ?? CrowdRideDetector(),
        _uploader = uploader ?? CrowdHopUploader() {
    unawaited(_loadPref());
  }

  bool get enabled => _enabled;
  bool get loaded => _loaded;
  bool get isSessionActive => _enabled && _detector.isSessionActive;
  String? get activeRoute => _enabled ? _detector.activeRoute : null;
  int get uploadedHopsCount => _uploadedHopsCount;
  CrowdRideStopReason get lastStopReason => _lastStopReason;

  Future<void> _loadPref() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(optInPrefKey) ?? false;
    } catch (_) {
      _enabled = false;
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    if (_enabled == value) return;
    _enabled = value;
    if (!value) {
      _detector.stopSession(CrowdRideStopReason.disabled);
      _lastStopReason = CrowdRideStopReason.disabled;
    }
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(optInPrefKey, value);
    } catch (_) {}
  }

  /// Feed a GPS update from the already-active [LocationController] stream.
  /// Strictly no-op when opt-in is OFF.
  CrowdRideStepResult handleLocationUpdate({
    required LatLng point,
    required double speedMps,
    required DateTime timestamp,
    required String route,
    required String dir,
    required List<BusStop> stops,
    List<LatLng>? polyline,
  }) {
    if (!_enabled) return const CrowdRideStepResult();

    final stopPoints = stops
        .map((s) => CrowdStopPoint(seq: s.seq, code: s.code, lat: s.lat, lng: s.lng))
        .toList(growable: false);

    final wasActive = _detector.isSessionActive;
    final res = _detector.onPositionSample(
      point: point,
      speedMps: speedMps,
      timestamp: timestamp,
      route: route,
      dir: dir,
      stops: stopPoints,
      polyline: polyline,
    );

    if (res.stoppedReason != CrowdRideStopReason.none) {
      _lastStopReason = res.stoppedReason;
    }

    if (res.completedHop != null) {
      unawaited(_upload(res.completedHop!));
    }

    if (wasActive != _detector.isSessionActive ||
        res.stoppedReason != CrowdRideStopReason.none) {
      notifyListeners();
    }
    return res;
  }

  Future<void> _upload(CrowdHopSample hop) async {
    final ok = await _uploader.uploadHop(hop);
    if (ok) {
      _uploadedHopsCount += 1;
      notifyListeners();
    }
  }

  /// Called immediately when the user's alighting alarm triggers.
  void onAlightingAlarmFired() {
    if (!_detector.isSessionActive) return;
    _detector.stopSession(CrowdRideStopReason.alightingAlarmFired);
    _lastStopReason = CrowdRideStopReason.alightingAlarmFired;
    notifyListeners();
  }

  /// Stops foreground ride sensing immediately if the app goes to background
  /// without an active user-initiated alighting reminder.
  void onAppBackgrounded({required bool hasActiveAlightingAlarm}) {
    if (hasActiveAlightingAlarm || !_detector.isSessionActive) return;
    _detector.stopSession(CrowdRideStopReason.appBackgrounded);
    _lastStopReason = CrowdRideStopReason.appBackgrounded;
    notifyListeners();
  }
}
