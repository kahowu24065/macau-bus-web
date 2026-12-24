import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:macau_bus_app/controllers/bus_controller.dart';
import 'package:macau_bus_app/models/bus_stop.dart';
import 'package:macau_bus_app/services/bus_api_service.dart';
import 'package:macau_bus_app/services/gpx_service.dart';
import 'package:macau_bus_app/services/open_data_config.dart';

BusStop _stop({
  required int seq,
  required String name,
  required double lat,
  required double lng,
}) {
  return BusStop(
    seq: seq,
    name: name,
    nameZh: name,
    nameZhHans: name,
    namePt: name,
    nameEn: name,
    code: 'M$seq/1',
    lat: lat,
    lng: lng,
  );
}

List<BusStop> _stops102() => [
      _stop(seq: 1, name: '筷子基總站', lat: 22.207, lng: 113.543),
      _stop(seq: 9, name: '漁翁街/勞工事務局', lat: 22.201, lng: 113.548),
      _stop(seq: 17, name: '澳門運動場', lat: 22.193, lng: 113.552),
      _stop(seq: 24, name: '橫琴澳方口岸', lat: 22.140, lng: 113.548),
    ];

List<BusStop> _stops3A() => [
      _stop(seq: 1, name: '司打口總站', lat: 22.186, lng: 113.536),
      _stop(seq: 9, name: '亞馬喇前地', lat: 22.189, lng: 113.541),
      _stop(seq: 18, name: '水坑尾', lat: 22.192, lng: 113.545),
      _stop(seq: 36, name: '司打口總站', lat: 22.186, lng: 113.536),
    ];

List<BusStop> _stops3ADir1() => [
      _stop(seq: 1, name: '司打口總站', lat: 22.186, lng: 113.536),
      _stop(seq: 12, name: '高士德', lat: 22.198, lng: 113.548),
      _stop(seq: 36, name: '司打口總站', lat: 22.186, lng: 113.536),
    ];

Map<String, dynamic> _okStops(List<BusStop> stops) => {
      'success': true,
      'stops': stops,
    };

String _shapeBody(List<LatLng> points) {
  final encoded = [
    for (final p in points) {'lat': p.latitude, 'lng': p.longitude},
  ];
  return jsonEncode({'success': true, 'points': encoded});
}

const _line102 = [LatLng(22.207, 113.543), LatLng(22.140, 113.548)];
const _line3A = [LatLng(22.186, 113.536), LatLng(22.192, 113.545)];
const _line3ADir1 = [LatLng(22.186, 113.536), LatLng(22.198, 113.548)];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({'language_code': 'zh'});
    OpenDataConfig.instance.debugApply(
      configRealtime: true,
      configRouteNotices: true,
      etaRealtime: true,
    );
    BusApiService.debugFetchBusETA =
        (route, dir, {targetStopSeq, lang = 'zh'}) async => {
              'success': true,
              'etaData': {'status': '約 3 分鐘'},
              'allBuses': [],
            };
  });

  tearDown(() {
    BusApiService.debugFetchStops = null;
    BusApiService.debugFetchBusETA = null;
    GPXService.debugFetch = null;
    OpenDataConfig.instance.debugReset();
  });

  Future<void> waitUntil(bool Function() done) async {
    for (var i = 0; i < 50; i++) {
      if (done()) return;
      await Future<void>.delayed(Duration.zero);
    }
    fail('timed out waiting for route load');
  }

  test('late 102 stops and shape cannot replace 3A after a transfer switch', () async {
    final pendingStops = <String, Completer<Map<String, dynamic>>>{};
    final pendingShapes = <String, Completer<http.Response>>{};

    BusApiService.debugFetchStops = (route, dir, {lang = 'zh'}) {
      final done = Completer<Map<String, dynamic>>();
      pendingStops['$route-$dir'] = done;
      return done.future;
    };
    GPXService.debugFetch = (uri) {
      final route = uri.queryParameters['route'] ?? '';
      final dir = uri.queryParameters['dir'] ?? '';
      final done = Completer<http.Response>();
      pendingShapes['$route-$dir'] = done;
      return done.future;
    };

    final bus = BusController();
    try {
      bus.currentRoute = '102';
      bus.currentDirection = 0;
      final first = bus.fetchStops();
      await waitUntil(() => pendingStops.containsKey('102-0'));

      bus.currentDirection = 0;
      bus.setRoute('3A');
      final second = bus.fetchStops();
      await waitUntil(() => pendingStops.containsKey('3A-0'));

      pendingStops['3A-0']!.complete(_okStops(_stops3A()));
      await waitUntil(() => pendingShapes.containsKey('3A-0'));
      pendingShapes['3A-0']!.complete(http.Response(_shapeBody(_line3A), 200));
      await second;
      await waitUntil(() => bus.gpxRoutePoints.isNotEmpty);

      expect(bus.currentRoute, '3A');
      expect(bus.stopsList, hasLength(4));
      expect(bus.stopsList[1].name, '亞馬喇前地');
      expect(bus.stopsList.last.name, '司打口總站');
      expect(bus.outboundTerminal, '司打口總站');
      expect(bus.gpxRoutePoints.first.latitude, _line3A.first.latitude);
      expect(bus.gpxRoutePoints.last.latitude, _line3A.last.latitude);

      pendingStops['102-0']!.complete(_okStops(_stops102()));
      await first;
      await Future<void>.delayed(Duration.zero);
      if (pendingShapes.containsKey('102-0') &&
          !pendingShapes['102-0']!.isCompleted) {
        pendingShapes['102-0']!.complete(http.Response(_shapeBody(_line102), 200));
        await Future<void>.delayed(Duration.zero);
      }

      expect(bus.currentRoute, '3A');
      expect(bus.currentDirection, 0);
      expect(bus.stopsList, hasLength(4));
      expect(bus.stopsList[1].name, '亞馬喇前地');
      expect(bus.stopsList.any((s) => s.name.contains('漁翁街')), isFalse);
      expect(bus.outboundTerminal, '司打口總站');
      expect(bus.gpxRoutePoints.first.latitude, _line3A.first.latitude);
      expect(bus.gpxRoutePoints.last.longitude, _line3A.last.longitude);

      final prefs = await SharedPreferences.getInstance();
      final cached3A = prefs.getString('cache_stops_v2_3A_0_zh');
      final cached102 = prefs.getString('cache_stops_v2_102_0_zh');
      expect(cached3A, isNotNull);
      expect(cached3A, contains('亞馬喇前地'));
      expect(cached3A, isNot(contains('漁翁街')));
      expect(cached102, isNotNull);
      expect(cached102, contains('漁翁街/勞工事務局'));
      expect(cached102, isNot(contains('亞馬喇前地')));

      final shape3A = prefs.getString('cache_route_shape_v2_3A_0');
      final shape102 = prefs.getString('cache_route_shape_v2_102_0');
      expect(shape3A, contains('22.186'));
      expect(shape3A, isNot(contains('22.207')));
      if (shape102 != null) {
        expect(shape102, contains('22.207'));
        expect(shape102, isNot(contains('22.186')));
      }
    } finally {
      bus.dispose();
    }
  });

  test('late previous direction cannot replace stops or the purple line', () async {
    final pendingStops = <int, Completer<Map<String, dynamic>>>{};
    final pendingShapes = <int, Completer<http.Response>>{};

    BusApiService.debugFetchStops = (route, dir, {lang = 'zh'}) {
      final done = Completer<Map<String, dynamic>>();
      pendingStops[dir] = done;
      return done.future;
    };
    GPXService.debugFetch = (uri) {
      final dir = int.parse(uri.queryParameters['dir'] ?? '0');
      final done = Completer<http.Response>();
      pendingShapes[dir] = done;
      return done.future;
    };

    final bus = BusController();
    try {
      bus.currentRoute = '3A';
      bus.currentDirection = 0;
      final outbound = bus.fetchStops();
      await waitUntil(() => pendingStops.containsKey(0));

      bus.toggleDirection();
      final inbound = bus.fetchStops();
      await waitUntil(() => pendingStops.containsKey(1));

      pendingStops[1]!.complete(_okStops(_stops3ADir1()));
      await waitUntil(() => pendingShapes.containsKey(1));
      pendingShapes[1]!.complete(http.Response(_shapeBody(_line3ADir1), 200));
      await inbound;
      await waitUntil(() => bus.gpxRoutePoints.isNotEmpty);

      pendingStops[0]!.complete(_okStops(_stops3A()));
      await outbound;
      await Future<void>.delayed(Duration.zero);
      if (pendingShapes.containsKey(0) && !pendingShapes[0]!.isCompleted) {
        pendingShapes[0]!.complete(http.Response(_shapeBody(_line3A), 200));
        await Future<void>.delayed(Duration.zero);
      }

      expect(bus.currentDirection, 1);
      expect(bus.stopsList, hasLength(3));
      expect(bus.stopsList[1].name, '高士德');
      expect(bus.gpxRoutePoints.last.latitude, _line3ADir1.last.latitude);
    } finally {
      bus.dispose();
    }
  });

  test('late 102 shape cannot redraw the line after 3A is showing', () async {
    BusApiService.debugFetchStops = (route, dir, {lang = 'zh'}) async {
      if (route == '102') return _okStops(_stops102());
      return _okStops(_stops3A());
    };

    final pendingShapes = <String, Completer<http.Response>>{};
    GPXService.debugFetch = (uri) {
      final route = uri.queryParameters['route'] ?? '';
      final done = Completer<http.Response>();
      pendingShapes[route] = done;
      return done.future;
    };

    final bus = BusController();
    try {
      bus.currentRoute = '102';
      final first = bus.fetchStops();
      await waitUntil(() => pendingShapes.containsKey('102'));

      bus.setRoute('3A');
      final second = bus.fetchStops();
      await waitUntil(() => pendingShapes.containsKey('3A'));

      pendingShapes['3A']!.complete(http.Response(_shapeBody(_line3A), 200));
      await second;
      await waitUntil(() => bus.gpxRoutePoints.isNotEmpty);

      pendingShapes['102']!.complete(http.Response(_shapeBody(_line102), 200));
      await first;
      await Future<void>.delayed(Duration.zero);

      expect(bus.currentRoute, '3A');
      expect(bus.stopsList.last.name, '司打口總站');
      expect(bus.gpxRoutePoints.first.latitude, _line3A.first.latitude);
      expect(bus.gpxRoutePoints.last.latitude, _line3A.last.latitude);
      expect(
        bus.gpxRoutePoints.any((p) => p.latitude == _line102.first.latitude),
        isFalse,
      );
    } finally {
      bus.dispose();
    }
  });
}
