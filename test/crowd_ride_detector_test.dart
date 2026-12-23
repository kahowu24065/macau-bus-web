import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:macau_bus_app/controllers/crowd_eta_controller.dart';
import 'package:macau_bus_app/models/bus_stop.dart';
import 'package:macau_bus_app/services/crowd_hop_uploader.dart';
import 'package:macau_bus_app/services/crowd_ride_detector.dart';

void main() {
  final sampleStops = <CrowdStopPoint>[
    const CrowdStopPoint(seq: 1, code: 'M1', lat: 22.1900, lng: 113.5400),
    const CrowdStopPoint(seq: 2, code: 'M2', lat: 22.1935, lng: 113.5400), // ~390m north
    const CrowdStopPoint(seq: 3, code: 'M3', lat: 22.1970, lng: 113.5400), // ~390m north
    const CrowdStopPoint(seq: 4, code: 'M4', lat: 22.2005, lng: 113.5400), // terminus
  ];

  group('CrowdRideDetector', () {
    test('emits anonymized stop-to-stop hops and stops automatically at terminus', () {
      final detector = CrowdRideDetector(random: Random(42));
      final t0 = DateTime.utc(2026, 12, 23, 1, 0, 0);

      // Anchor at stop 1
      final r1 = detector.onPositionSample(
        point: const LatLng(22.1900, 113.5400),
        speedMps: 0.0,
        timestamp: t0,
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      expect(r1.sessionActive, isTrue);
      expect(r1.completedHop, isNull);

      // Moving along corridor between stop 1 and stop 2
      final mid = detector.onPositionSample(
        point: const LatLng(22.1918, 113.5400),
        speedMps: 6.5,
        timestamp: t0.add(const Duration(seconds: 35)),
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      expect(mid.sessionActive, isTrue);
      expect(mid.completedHop, isNull);

      // Arrives at stop 2 after 70s -> emits hop 1->2
      final r2 = detector.onPositionSample(
        point: const LatLng(22.1935, 113.5400),
        speedMps: 2.0,
        timestamp: t0.add(const Duration(seconds: 70)),
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      expect(r2.sessionActive, isTrue);
      expect(r2.completedHop, isNotNull);
      expect(r2.completedHop!.fromSeq, 1);
      expect(r2.completedHop!.toSeq, 2);
      expect(r2.completedHop!.sec, closeTo(70.0, 0.1));

      // Verify payload contains ZERO raw coordinates or personal identifiers
      final payload = r2.completedHop!.toPayloadJson();
      final rawJson = jsonEncode(payload);
      expect(rawJson.contains('lat'), isFalse);
      expect(rawJson.contains('lng'), isFalse);
      expect(rawJson.contains('22.19'), isFalse);
      expect(rawJson.contains('113.54'), isFalse);

      // Hop 2->3 and 3->4 (terminus auto-stop!)
      final r3 = detector.onPositionSample(
        point: const LatLng(22.1970, 113.5400),
        speedMps: 6.0,
        timestamp: t0.add(const Duration(seconds: 135)),
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      expect(r3.completedHop!.fromSeq, 2);
      expect(r3.completedHop!.toSeq, 3);
      expect(r3.sessionActive, isTrue);

      final prevSessionId = detector.sessionId;
      final r4 = detector.onPositionSample(
        point: const LatLng(22.2005, 113.5400),
        speedMps: 5.0,
        timestamp: t0.add(const Duration(seconds: 205)),
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      expect(r4.completedHop!.fromSeq, 3);
      expect(r4.completedHop!.toSeq, 4);
      expect(r4.stoppedReason, CrowdRideStopReason.reachedTerminus);
      expect(r4.sessionActive, isFalse);
      expect(detector.sessionId, isNot(prevSessionId));
    });

    test('auto-stops after 3 off-route GPS samples (rider alighted and walked away)', () {
      final detector = CrowdRideDetector(random: Random(7));
      final t0 = DateTime.utc(2026, 12, 23, 2, 0, 0);

      detector.onPositionSample(
        point: const LatLng(22.1900, 113.5400),
        speedMps: 0.0,
        timestamp: t0,
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      expect(detector.isSessionActive, isTrue);

      CrowdRideStepResult last = const CrowdRideStepResult();
      for (int i = 1; i <= 3; i++) {
        // ~200m east of route corridor (>90m off-route threshold)
        last = detector.onPositionSample(
          point: const LatLng(22.1905, 113.5422),
          speedMps: 1.2,
          timestamp: t0.add(Duration(seconds: i * 15)),
          route: '25',
          dir: '0',
          stops: sampleStops,
        );
      }
      expect(last.stoppedReason, CrowdRideStopReason.offRoute);
      expect(last.sessionActive, isFalse);
      expect(detector.isSessionActive, isFalse);
    });

    test('auto-stops when sustained walking speed detected after leaving a stop', () {
      final detector = CrowdRideDetector(random: Random(9));
      final t0 = DateTime.utc(2026, 12, 23, 3, 0, 0);

      detector.onPositionSample(
        point: const LatLng(22.1900, 113.5400),
        speedMps: 0.0,
        timestamp: t0,
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      // Leave stop 1 at walking pace (~1.1 m/s) along the street for 160s
      detector.onPositionSample(
        point: const LatLng(22.1910, 113.5400),
        speedMps: 1.1,
        timestamp: t0.add(const Duration(seconds: 20)),
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      final stopped = detector.onPositionSample(
        point: const LatLng(22.1920, 113.5400),
        speedMps: 1.1,
        timestamp: t0.add(const Duration(seconds: 180)),
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      expect(stopped.stoppedReason, CrowdRideStopReason.alightedWalking);
      expect(stopped.sessionActive, isFalse);
    });

    test('auto-stops after 90-minute hard session cap', () {
      final detector = CrowdRideDetector(random: Random(11));
      final t0 = DateTime.utc(2026, 12, 23, 4, 0, 0);

      detector.onPositionSample(
        point: const LatLng(22.1900, 113.5400),
        speedMps: 0.0,
        timestamp: t0,
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      final res = detector.onPositionSample(
        point: const LatLng(22.1915, 113.5400),
        speedMps: 5.0,
        timestamp: t0.add(const Duration(minutes: 91)),
        route: '25',
        dir: '0',
        stops: sampleStops,
      );
      expect(res.stoppedReason, CrowdRideStopReason.maxDurationReached);
      expect(detector.isSessionActive, isFalse);
    });
  });

  group('CrowdEtaController opt-in & lifecycle safety', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('is OFF by default and uploads anonymized hops only after opt-in', () async {
      final uploaded = <Map<String, dynamic>>[];
      final mockClient = MockClient((http.Request req) async {
        uploaded.add(jsonDecode(req.body) as Map<String, dynamic>);
        return http.Response('{"success":true,"accepted":1}', 200);
      });

      final ctrl = CrowdEtaController(
        detector: CrowdRideDetector(random: Random(1)),
        uploader: CrowdHopUploader(client: mockClient),
      );
      expect(ctrl.enabled, isFalse);

      final busStops = <BusStop>[
        const BusStop(
          seq: 1,
          code: 'M1',
          name: 'A',
          nameZh: 'A',
          nameZhHans: 'A',
          namePt: 'A',
          nameEn: 'A',
          lat: 22.1900,
          lng: 113.5400,
        ),
        const BusStop(
          seq: 2,
          code: 'M2',
          name: 'B',
          nameZh: 'B',
          nameZhHans: 'B',
          namePt: 'B',
          nameEn: 'B',
          lat: 22.1935,
          lng: 113.5400,
        ),
        const BusStop(
          seq: 3,
          code: 'M3',
          name: 'C',
          nameZh: 'C',
          nameZhHans: 'C',
          namePt: 'C',
          nameEn: 'C',
          lat: 22.1970,
          lng: 113.5400,
        ),
      ];
      final t0 = DateTime.utc(2026, 12, 23, 5, 0, 0);

      // While OFF -> strictly no-op
      ctrl.handleLocationUpdate(
        point: const LatLng(22.1900, 113.5400),
        speedMps: 0,
        timestamp: t0,
        route: '25',
        dir: '0',
        stops: busStops,
      );
      expect(ctrl.isSessionActive, isFalse);

      // User explicitly opts IN
      await ctrl.setEnabled(true);
      expect(ctrl.enabled, isTrue);

      ctrl.handleLocationUpdate(
        point: const LatLng(22.1900, 113.5400),
        speedMps: 0,
        timestamp: t0,
        route: '25',
        dir: '0',
        stops: busStops,
      );
      expect(ctrl.isSessionActive, isTrue);

      ctrl.handleLocationUpdate(
        point: const LatLng(22.1935, 113.5400),
        speedMps: 6.0,
        timestamp: t0.add(const Duration(seconds: 65)),
        route: '25',
        dir: '0',
        stops: busStops,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(uploaded.length, 1);
      expect(uploaded.first['route'], '25');
      expect(ctrl.uploadedHopsCount, 1);

      // Backgrounding WITHOUT alighting alarm immediately stops foreground session
      ctrl.onAppBackgrounded(hasActiveAlightingAlarm: false);
      expect(ctrl.isSessionActive, isFalse);
      expect(ctrl.lastStopReason, CrowdRideStopReason.appBackgrounded);

      // Start again and verify alighting alarm immediately stops session
      ctrl.handleLocationUpdate(
        point: const LatLng(22.1900, 113.5400),
        speedMps: 0,
        timestamp: t0.add(const Duration(minutes: 5)),
        route: '25',
        dir: '0',
        stops: busStops,
      );
      expect(ctrl.isSessionActive, isTrue);
      ctrl.onAlightingAlarmFired();
      expect(ctrl.isSessionActive, isFalse);
      expect(ctrl.lastStopReason, CrowdRideStopReason.alightingAlarmFired);
    });
  });
}
