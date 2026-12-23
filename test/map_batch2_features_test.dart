import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:macau_bus_app/constants/app_translations.dart';
import 'package:macau_bus_app/controllers/background_controller.dart';
import 'package:macau_bus_app/controllers/bus_controller.dart';
import 'package:macau_bus_app/controllers/easy_read_mode_controller.dart';
import 'package:macau_bus_app/controllers/language_controller.dart';
import 'package:macau_bus_app/controllers/location_controller.dart';
import 'package:macau_bus_app/controllers/navigation_controller.dart';
import 'package:macau_bus_app/models/bus.dart';
import 'package:macau_bus_app/models/bus_stop.dart';
import 'package:macau_bus_app/models/nearby_stop.dart';
import 'package:macau_bus_app/services/bus_api_service.dart';
import 'package:macau_bus_app/services/open_data_config.dart';
import 'package:macau_bus_app/utils/map_route_congestion.dart';
import 'package:macau_bus_app/utils/map_segment_reference.dart';
import 'package:macau_bus_app/views/screens/bus_route_screen.dart';
import 'package:macau_bus_app/views/screens/map_screen.dart';
import 'package:macau_bus_app/views/widgets/map_route_progress_strip.dart';
import 'package:macau_bus_app/views/widgets/map_tile_attribution.dart';

class _OfflineHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    throw const SocketException('widget test is offline');
  }
}

BusStop _makeStop(int seq, {bool hasAlert = false}) {
  return BusStop(
    seq: seq,
    name: '測試站$seq',
    nameZh: '測試站$seq',
    nameZhHans: '测试站$seq',
    namePt: 'Paragem $seq',
    nameEn: 'Stop $seq',
    code: 'M10$seq/1',
    lat: 22.198 + (seq - 1) * 0.002,
    lng: 113.543,
    hasAlert: hasAlert,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final previousHttp = HttpOverrides.current;

  setUp(() {
    HttpOverrides.global = _OfflineHttpOverrides();
    OpenDataConfig.instance.debugApply(
      configRealtime: true,
      configRouteNotices: true,
      etaRealtime: true,
    );
  });

  tearDown(() {
    BusApiService.debugFetchBusETA = null;
    BusApiService.debugFetchNearbyStops = null;
    BusApiService.debugFetchStopRoutes = null;
    HttpOverrides.global = previousHttp;
    OpenDataConfig.instance.debugReset();
  });

  group('map_route_congestion unit tests', () {
    test('classifyBusSpeedKmh applies conservative thresholds', () {
      expect(classifyBusSpeedKmh(0), SegmentTrafficLevel.unknown);
      expect(classifyBusSpeedKmh(-5), SegmentTrafficLevel.unknown);
      expect(classifyBusSpeedKmh(7.5), SegmentTrafficLevel.congested);
      expect(classifyBusSpeedKmh(14.0), SegmentTrafficLevel.slow);
      expect(classifyBusSpeedKmh(22.0), SegmentTrafficLevel.smooth);
    });

    test('buildCongestionSegments ignores atStop buses, empty segments, and stale data', () {
      final stops = [_makeStop(1), _makeStop(2), _makeStop(3), _makeStop(4)];
      final line = stops.map((s) => LatLng(s.lat, s.lng)).toList();
      final buses = [
        // Moving slowly between stop 1 and 2 -> congested
        const Bus(
          busLicense: 'AA-11-11',
          lat: 22.199,
          lng: 113.543,
          speed: 8.0,
          currentStopSeq: 1,
          atStop: false,
        ),
        // Dwelling at stop 2 -> must NOT colour segment 2->3
        const Bus(
          busLicense: 'BB-22-22',
          lat: 22.200,
          lng: 113.543,
          speed: 2.0,
          currentStopSeq: 2,
          atStop: true,
        ),
        // Moving smoothly between stop 3 and 4 -> smooth
        const Bus(
          busLicense: 'CC-33-33',
          lat: 22.203,
          lng: 113.543,
          speed: 24.0,
          currentStopSeq: 3,
          atStop: false,
        ),
      ];

      final segments = buildCongestionSegments(
        enabled: true,
        isDataStale: false,
        routeLines: [line],
        stops: stops,
        buses: buses,
      );
      expect(segments.length, 2);
      final seg1 = segments.firstWhere((s) => s.fromSeq == 1);
      final seg3 = segments.firstWhere((s) => s.fromSeq == 3);
      expect(seg1.level, SegmentTrafficLevel.congested);
      expect(seg3.level, SegmentTrafficLevel.smooth);
      expect(segments.any((s) => s.fromSeq == 2), isFalse);

      // Disabled -> empty
      expect(
        buildCongestionSegments(
          enabled: false,
          isDataStale: false,
          routeLines: [line],
          stops: stops,
          buses: buses,
        ),
        isEmpty,
      );

      // Stale / failed -> empty (fallback to original route colour)
      expect(
        buildCongestionSegments(
          enabled: true,
          isDataStale: true,
          routeLines: [line],
          stops: stops,
          buses: buses,
        ),
        isEmpty,
      );
    });
  });

  group('NearbyStopInfo & TransferRouteInfo models', () {
    test('parses JSON and localizes stop names across all 4 languages', () {
      final stop = NearbyStopInfo.fromJson({
        'code': 'M172/1',
        'baseCode': 'M172',
        'name': '亞馬喇前地',
        'nameZh': '亞馬喇前地',
        'nameZhHans': '亚马喇前地',
        'namePt': 'Praça Ferreira do Amaral',
        'nameEn': 'Ferreira Amaral Square',
        'lat': 22.1902,
        'lng': 113.5432,
        'distance': 142,
        'routes': [
          {
            'route': '3',
            'dir': 0,
            'seq': 5,
            'direction': '關閘',
            'etaMinutes': 4,
            'etaCached': true,
          },
        ],
      });

      expect(stop.code, 'M172/1');
      expect(stop.distance, 142);
      expect(stop.getLocalizedName('zh'), '亞馬喇前地');
      expect(stop.getLocalizedName('zhHans'), '亚马喇前地');
      expect(stop.getLocalizedName('pt'), 'Praça Ferreira do Amaral');
      expect(stop.getLocalizedName('en'), 'Ferreira Amaral Square');
      expect(stop.routes.single.route, '3');
      expect(stop.routes.single.etaMinutes, 4);
      expect(stop.routes.single.etaCached, isTrue);
    });
  });

  group('MapRouteProgressStrip widget', () {
    testWidgets('renders stops, live bus badges, selection callback, and collapse',
        (tester) async {
      BusStop? tapped;
      var collapsed = false;
      final stops = [_makeStop(1), _makeStop(2, hasAlert: true), _makeStop(3)];
      final buses = [
        const Bus(
          busLicense: 'MX-10-01',
          lat: 22.198,
          lng: 113.543,
          speed: 15,
          currentStopSeq: 2,
          atStop: false,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MapRouteProgressStrip(
              stops: stops,
              buses: buses,
              selectedStopSeq: 1,
              boardingStopSeq: 2,
              alightingStopSeq: 3,
              showLiveArrivals: true,
              showRouteNotices: true,
              isDark: true,
              easyRead: false,
              langCode: 'zh',
              onSelectStop: (s) => tapped = s,
              onCollapse: () => collapsed = true,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('map-route-progress-strip')), findsOneWidget);
      expect(find.byKey(const ValueKey('progress-bus-2')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('progress-stop-3')));
      await tester.pump();
      expect(tapped?.seq, 3);

      await tester.tap(find.byKey(const ValueKey('progress-strip-collapse')));
      await tester.pump();
      expect(collapsed, isTrue);
    });
  });

  group('MapScreen Batch 2 integration', () {
    Future<void> pumpMap(
      WidgetTester tester, {
      required BusController bus,
      String lang = 'zh',
    }) async {
      SharedPreferences.setMockInitialValues({'language_code': lang});
      final language = LanguageController();
      final loc = LocationController();
      final nav = NavigationController();
      final easy = EasyReadModeController.fixed(false);
      addTearDown(language.dispose);
      addTearDown(loc.dispose);
      addTearDown(nav.dispose);
      addTearDown(easy.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<BusController>.value(value: bus),
            ChangeNotifierProvider<LanguageController>.value(value: language),
            ChangeNotifierProvider<LocationController>.value(value: loc),
            ChangeNotifierProvider<NavigationController>.value(value: nav),
            ChangeNotifierProvider<EasyReadModeController>.value(value: easy),
          ],
          child: const MaterialApp(
            home: MapScreen(autoOpenSelectedStopCard: true),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets(
      'progress strip, congestion overlay, nearby stops sheet, and stop-card transfer routes work end-to-end',
      (tester) async {
        tester.view.physicalSize = const Size(430, 932);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        BusApiService.debugFetchBusETA = (route, dir, {targetStopSeq, lang = 'zh'}) async => {
              'success': true,
              'allBuses': <Bus>[],
              'realtimeFlagKnown': true,
              'realtimeAvailable': true,
            };
        BusApiService.debugFetchStopRoutes = (
          stopCode, {
          bool includeEta = true,
          String lang = 'zh',
          String? excludeRoute,
        }) async {
          return const [
            TransferRouteInfo(
              route: '33',
              dir: 1,
              seq: 4,
              direction: '筷子基',
              etaMinutes: 3,
              etaCached: true,
            ),
            TransferRouteInfo(
              route: 'MT4',
              dir: 0,
              seq: 7,
              direction: '關閘',
            ),
          ];
        };
        BusApiService.debugFetchNearbyStops = ({
          required double lat,
          required double lng,
          int radius = 500,
          String? excludeRoute,
        }) async {
          return const [
            NearbyStopInfo(
              code: 'M201/1',
              baseCode: 'M201',
              name: '附近換乘站',
              nameZh: '附近換乘站',
              nameZhHans: '附近换乘站',
              namePt: 'Paragem Próxima',
              nameEn: 'Nearby Transfer Stop',
              lat: 22.2005,
              lng: 113.5435,
              distance: 120,
              routes: [
                TransferRouteInfo(
                  route: '101X',
                  dir: 0,
                  seq: 2,
                  direction: '港珠澳大橋',
                ),
              ],
            ),
          ];
        };

        final bus = BusController();
        addTearDown(bus.dispose);
        bus.currentRoute = '1';
        bus.currentDirection = 0;
        bus.stopsList = [_makeStop(1), _makeStop(2), _makeStop(3)];
        bus.gpxRouteLines = [
          bus.stopsList.map((s) => LatLng(s.lat, s.lng)).toList(),
        ];
        bus.selectedStopSeq = 2;
        bus.lastEtaUpdatedAt = DateTime.now();
        bus.allBusesList = const [
          Bus(
            busLicense: 'AA-10-10',
            lat: 22.199,
            lng: 113.543,
            speed: 8.5,
            currentStopSeq: 1,
            atStop: false,
            etaMinutes: 2,
          ),
        ];

        await pumpMap(tester, bus: bus);

        // 1. Transfer routes loaded inside MapStopInfoCard
        expect(find.byKey(const ValueKey('map-stop-transfer-section')), findsOneWidget);
        expect(find.byKey(const ValueKey('map-transfer-33-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('map-transfer-MT4-0')), findsOneWidget);

        // 2. Toggle progress strip open & collapse
        await tester.tap(find.byKey(const ValueKey('progress-strip-fab')));
        await tester.pump();
        expect(find.byKey(const ValueKey('map-route-progress-strip')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('progress-strip-collapse')));
        await tester.pump();
        expect(find.byKey(const ValueKey('map-route-progress-strip')), findsNothing);

        // 3. Toggle traffic colors -> legend pill + colored overlay polyline added
        int polylineCountBefore = tester
            .widget<PolylineLayer>(find.byType(PolylineLayer))
            .polylines
            .length;
        await tester.tap(find.byKey(const ValueKey('traffic-colors-fab')));
        await tester.pump();
        expect(find.byKey(const ValueKey('map-traffic-legend')), findsOneWidget);
        int polylineCountAfter = tester
            .widget<PolylineLayer>(find.byType(PolylineLayer))
            .polylines
            .length;
        expect(polylineCountAfter, greaterThan(polylineCountBefore));

        // 4. Toggle nearby stops -> marker appears -> tap opens sheet -> tap switches route
        await tester.tap(find.byKey(const ValueKey('nearby-stops-fab')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byKey(const ValueKey('nearby-stop-M201/1')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('nearby-stop-M201/1')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byKey(const ValueKey('nearby-stop-sheet')), findsOneWidget);
        expect(find.byKey(const ValueKey('nearby-route-101X-0')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('nearby-route-101X-0')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(bus.currentRoute, '101X');
        expect(bus.currentDirection, 0);
      },
    );

    test('all Batch 2 translation keys exist across zh, zhHans, pt, and en', () {
      const keys = [
        'map_progress_toggle',
        'map_traffic_toggle',
        'map_traffic_legend',
        'map_traffic_slow',
        'map_traffic_congested',
        'map_nearby_stops_toggle',
        'map_nearby_zoom_hint',
        'map_nearby_stop_routes',
        'map_transfer_routes',
        'map_transfer_loading',
        'map_switch_route_hint',
        'min_short',
        'arriving_short',
      ];
      for (final lang in ['zh', 'zhHans', 'pt', 'en']) {
        final dict = AppTranslations.data[lang];
        expect(dict, isNotNull, reason: 'Missing dictionary for $lang');
        for (final key in keys) {
          final val = dict![key];
          expect(val, isNotNull, reason: 'Missing $key for $lang');
          expect(val!.trim(), isNotEmpty, reason: 'Empty $key for $lang');
        }
      }
    });

    test('approach braking keeps mid-segment speed intact and smoothly tapers near stop cap', () {
      // Mid-segment (200m left on 400m segment): unchanged
      expect(
        approachBrakingSpeedKmh(
          rawSpeedKmh: 36,
          remainingToCapMeters: 200,
          segmentLengthMeters: 400,
        ),
        36,
      );
      // Inside final 60m braking zone (15m left): sqrt(15/60) = 0.5 -> 18 km/h
      expect(
        approachBrakingSpeedKmh(
          rawSpeedKmh: 36,
          remainingToCapMeters: 15,
          segmentLengthMeters: 400,
        ),
        closeTo(18.0, 0.01),
      );
      // At cap (<= 2m): drops cleanly to 0
      expect(
        approachBrakingSpeedKmh(
          rawSpeedKmh: 36,
          remainingToCapMeters: 1.5,
          segmentLengthMeters: 400,
        ),
        0,
      );
      // Soft approach cap eases smoothly and never exceeds cap
      final eased = softApproachCapMeters(390, 400, brakeZoneMeters: 55);
      expect(eased, lessThan(390));
      expect(eased, greaterThan(345));
      expect(softApproachCapMeters(600, 400, brakeZoneMeters: 55), lessThanOrEqualTo(400));
    });

    testWidgets(
      'top-left attribution never overlaps warning banner and controls bar lays out horizontally on narrow and wide screens',
      (tester) async {
        for (final size in [const Size(320, 667), const Size(430, 932)]) {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;

          final bus = BusController();
          bus.currentRoute = '102';
          bus.currentDirection = 0;
          bus.stopsList = [
            _makeStop(1),
            _makeStop(2, hasAlert: true),
            _makeStop(3),
          ];
          bus.selectedStopSeq = 2;
          bus.lastEtaUpdatedAt = DateTime.now();
          bus.allBusesList = const [
            Bus(
              busLicense: 'AA-11-11',
              lat: 22.198,
              lng: 113.543,
              speed: 15,
              currentStopSeq: 1,
              atStop: false,
            ),
          ];

          await pumpMap(tester, bus: bus);

          final attrRect = tester.getRect(find.byType(MapTileAttribution));
          final warnRect = tester.getRect(
            find.byKey(const ValueKey('map-affected-stops-banner')),
          );
          expect(
            attrRect.bottom,
            lessThanOrEqualTo(warnRect.top),
            reason: 'Attribution overlapped warning banner at width ${size.width}',
          );

          // Horizontal controls bar: all buttons sit on the same horizontal row within screen bounds
          final trafficRect =
              tester.getRect(find.byKey(const ValueKey('traffic-colors-fab')));
          final nearbyRect =
              tester.getRect(find.byKey(const ValueKey('nearby-stops-fab')));
          final progressRect =
              tester.getRect(find.byKey(const ValueKey('progress-strip-fab')));
          final gpsRect = tester.getRect(find.byKey(const ValueKey('gps-fab')));
          expect((trafficRect.center.dy - gpsRect.center.dy).abs(), lessThan(2.0));
          expect((nearbyRect.center.dy - gpsRect.center.dy).abs(), lessThan(2.0));
          expect((progressRect.center.dy - gpsRect.center.dy).abs(), lessThan(2.0));
          expect(trafficRect.left, greaterThanOrEqualTo(0));
          expect(gpsRect.right, lessThanOrEqualTo(size.width));

          // Stop card maxHeight constraint gives generous room (>= 320px) and
          // omits the duplicate bottom-right alert chip since the top alert banner already has it.
          final cardBox = tester.widget<ConstrainedBox>(
            find.byKey(const ValueKey('map-stop-info-card')),
          );
          expect(cardBox.constraints.maxHeight, greaterThanOrEqualTo(320.0));
          expect(find.byKey(const ValueKey('map-action-alert')), findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          bus.dispose();
        }
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      },
    );

    testWidgets(
      'BusRouteScreen (station tab) displays up to 3 upcoming buses',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        SharedPreferences.setMockInitialValues({'language_code': 'zh'});
        final bus = BusController();
        final language = LanguageController();
        final loc = LocationController();
        final nav = NavigationController();
        final bg = BackgroundController();
        final easy = EasyReadModeController.fixed(false);
        addTearDown(bus.dispose);
        addTearDown(language.dispose);
        addTearDown(loc.dispose);
        addTearDown(nav.dispose);
        addTearDown(bg.dispose);
        addTearDown(easy.dispose);

        bus.currentRoute = '102';
        bus.currentDirection = 0;
        bus.stopsList = [
          _makeStop(1),
          _makeStop(2),
          _makeStop(3),
          _makeStop(4),
          _makeStop(5),
        ];
        bus.selectedStopSeq = 5;
        bus.allBusesList = const [
          Bus(
            busLicense: 'AB5218',
            lat: 22.204,
            lng: 113.543,
            speed: 20,
            currentStopSeq: 4,
            atStop: false,
            etaMinutes: 2,
          ),
          Bus(
            busLicense: 'AC3500',
            lat: 22.202,
            lng: 113.543,
            speed: 20,
            currentStopSeq: 3,
            atStop: false,
            etaMinutes: 6,
          ),
          Bus(
            busLicense: 'AC3949',
            lat: 22.200,
            lng: 113.543,
            speed: 20,
            currentStopSeq: 2,
            atStop: false,
            etaMinutes: 11,
          ),
          Bus(
            busLicense: 'AD9999',
            lat: 22.198,
            lng: 113.543,
            speed: 20,
            currentStopSeq: 1,
            atStop: false,
            etaMinutes: 16,
          ),
        ];

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<BusController>.value(value: bus),
              ChangeNotifierProvider<LanguageController>.value(value: language),
              ChangeNotifierProvider<LocationController>.value(value: loc),
              ChangeNotifierProvider<NavigationController>.value(value: nav),
              ChangeNotifierProvider<BackgroundController>.value(value: bg),
              ChangeNotifierProvider<EasyReadModeController>.value(value: easy),
            ],
            child: const MaterialApp(home: BusRouteScreen()),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.byKey(const ValueKey('station-arrival-0')), findsOneWidget);
        expect(find.byKey(const ValueKey('station-arrival-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('station-arrival-2')), findsOneWidget);
        expect(find.byKey(const ValueKey('station-arrival-3')), findsNothing);
        expect(find.textContaining('AB5218'), findsOneWidget);
        expect(find.textContaining('AC3500'), findsOneWidget);
        expect(find.textContaining('AC3949'), findsOneWidget);
      },
    );
  });
}
