import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

class LocationController extends ChangeNotifier {
  LatLng? userLocation;
  double userHeading = 0.0;
  double lastSpeedMps = -1.0;
  DateTime? lastLocationTimestamp;
  bool isLocating = false;
  bool isFollowingUser = false;
  StreamSubscription<Position>? _positionStream;

  int _locateEpoch = 0;

  @override
  void dispose() {
    _locateEpoch++;
    _positionStream?.cancel();
    super.dispose();
  }

  /// Fetch current position with an explicit timeout and graceful fallback to
  /// last-known position so the GPS spinner never hangs indefinitely indoors.
  Future<Position?> _fetchInitialPosition(LocationSettings settings) async {
    Position? lastKnown;
    if (!kIsWeb) {
      try {
        lastKnown = await Geolocator.getLastKnownPosition();
      } catch (_) {
        lastKnown = null;
      }
    }
    try {
      return await Geolocator.getCurrentPosition(locationSettings: settings)
          .timeout(const Duration(seconds: 8));
    } on TimeoutException {
      return lastKnown;
    } catch (_) {
      if (lastKnown != null) return lastKnown;
      rethrow;
    }
  }

  Future<void> toggleLocationTracking(Function(LatLng) onLocationUpdated) async {
    if (isFollowingUser || isLocating) {
      // Cancel any in-flight locate or active GPS stream cleanly.
      _locateEpoch++;
      await _positionStream?.cancel();
      _positionStream = null;
      isFollowingUser = false;
      isLocating = false;
      notifyListeners();
      return;
    }

    final int epoch = ++_locateEpoch;
    isLocating = true;
    notifyListeners();

    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (epoch != _locateEpoch) return;
      if (!serviceEnabled) {
        isLocating = false;
        notifyListeners();
        throw Exception('請先開啟定位服務');
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (epoch != _locateEpoch) return;
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (epoch != _locateEpoch) return;
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        isLocating = false;
        notifyListeners();
        throw Exception('定位權限被拒絕');
      }

      const settings = LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 2,
        timeLimit: Duration(seconds: 8),
      );
      final Position? pos = await _fetchInitialPosition(settings);
      if (epoch != _locateEpoch) return;

      if (pos != null) {
        _updateLocation(pos);
        onLocationUpdated(LatLng(pos.latitude, pos.longitude));
      }

      // 🌟 升級 2：在建立全新監聽前，強制終止並清除任何可能殘留嘅幽靈 Stream
      await _positionStream?.cancel();
      _positionStream = null;
      if (epoch != _locateEpoch) return;

      isFollowingUser = true;
      isLocating = false;
      notifyListeners();

      _positionStream = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 2,
        ),
      ).listen(
        (Position position) {
          if (epoch != _locateEpoch) return;
          _updateLocation(position);
          if (isFollowingUser) {
            onLocationUpdated(LatLng(position.latitude, position.longitude));
          }
        },
        onError: (Object error) {
          debugPrint('GPS stream error: $error');
        },
      );
    } catch (e) {
      if (epoch == _locateEpoch) {
        isLocating = false;
        isFollowingUser = false;
        notifyListeners();
      }
      rethrow;
    }
  }

  /// Location updates for the alighting reminder. [background] is only used
  /// after Always authorization, so map following stays While Using.
  Future<void> trackForAlighting(
    void Function(LatLng) onLocationUpdated, {
    required bool background,
  }) async {
    final int epoch = ++_locateEpoch;
    isLocating = true;
    notifyListeners();
    try {
      final bool useBackground =
          background && defaultTargetPlatform == TargetPlatform.iOS;
      final LocationSettings settings = useBackground
          ? AppleSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 2,
              allowBackgroundLocationUpdates: true,
              showBackgroundLocationIndicator: true,
              pauseLocationUpdatesAutomatically: false,
              timeLimit: const Duration(seconds: 8),
            )
          : const LocationSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 2,
              timeLimit: Duration(seconds: 8),
            );
      final Position? pos = await _fetchInitialPosition(settings);
      if (epoch != _locateEpoch) return;

      if (pos != null) {
        _updateLocation(pos);
        onLocationUpdated(LatLng(pos.latitude, pos.longitude));
      }
      await _positionStream?.cancel();
      _positionStream = null;
      if (epoch != _locateEpoch) return;

      isFollowingUser = true;
      isLocating = false;
      notifyListeners();

      final LocationSettings streamSettings = useBackground
          ? AppleSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 2,
              allowBackgroundLocationUpdates: true,
              showBackgroundLocationIndicator: true,
              pauseLocationUpdatesAutomatically: false,
            )
          : const LocationSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 2,
            );
      _positionStream =
          Geolocator.getPositionStream(locationSettings: streamSettings).listen(
        (Position position) {
          if (epoch != _locateEpoch) return;
          _updateLocation(position);
          if (isFollowingUser) {
            onLocationUpdated(LatLng(position.latitude, position.longitude));
          }
        },
        onError: (Object error) {
          debugPrint('Alighting GPS stream error: $error');
        },
      );
    } catch (e) {
      if (epoch == _locateEpoch) {
        isLocating = false;
        notifyListeners();
      }
      rethrow;
    }
  }

  void _updateLocation(Position position) {
    userLocation = LatLng(position.latitude, position.longitude);
    if (position.heading > 0) userHeading = position.heading;
    lastSpeedMps = position.speed.isFinite ? position.speed : -1.0;
    lastLocationTimestamp = position.timestamp;
    notifyListeners();
  }
}