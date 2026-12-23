import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:macau_bus_app/controllers/bus_controller.dart';
import 'package:macau_bus_app/controllers/easy_read_mode_controller.dart';
import 'package:macau_bus_app/controllers/language_controller.dart';
import 'package:macau_bus_app/controllers/location_controller.dart';
import 'package:macau_bus_app/controllers/navigation_controller.dart';
import 'package:macau_bus_app/models/bus.dart';
import 'package:macau_bus_app/models/bus_stop.dart';
import 'package:macau_bus_app/services/bus_api_service.dart';
import 'package:macau_bus_app/services/open_data_config.dart';
import 'package:macau_bus_app/views/screens/map_screen.dart';

class _OfflineHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    throw const SocketException('widget test is offline');
  }
}

BusStop _makeStop(
  int seq, {
  bool hasAlert = false,
  String? alertUrl,
}) {
  return BusStop(
    seq: seq,
    name: '測試站$seq',
    nameZh: '測試站$seq',
    nameZhHans: '测试站$seq',
    namePt: 'Paragem Teste $seq',
    nameEn: 'Test Stop $seq',
    code: 'M10$seq/1',
    lat: 22.198 + (seq - 1) * 0.0025,
    lng: 113.543,
    hasAlert: hasAlert,
    alertUrl: alertUrl,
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
    HttpOverrides.global = previousHttp;
    OpenDataConfig.instance.debugReset();
  });

  Future<void> pumpMap(
    WidgetTester tester, {
    required BusController bus,
    LocationController? location,
    String lang = 'zh',
    bool easyRead = false,
    Brightness brightness = Brightness.dark,
    double textScale = 1.0,
    bool autoOpenSelectedStopCard = true,
  }) async {
    SharedPreferences.setMockInitialValues({'language_code': lang});
    final language = LanguageController();
    final loc = location ?? LocationController();
    final nav = NavigationController();
    final easy = EasyReadModeController.fixed(easyRead);
    addTearDown(language.dispose);
    if (location == null) addTearDown(loc.dispose);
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
        child: MaterialApp(
          theme: ThemeData(brightness: brightness),
          builder: (context, child) {
            final mq = MediaQuery.of(context);
            return MediaQuery(
              data: mq.copyWith(textScaler: TextScaler.linear(textScale)),
              child: child ?? const SizedBox.shrink(),
            );
          },
          home: MapScreen(
            key: ValueKey('map-$lang-$easyRead-$brightness-$textScale'),
            autoOpenSelectedStopCard: autoOpenSelectedStopCard,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets(
    'stop info card auto-opens, shows 1-3 buses, avoids stale minutes on switch, and closes cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final pending = <Completer<Map<String, dynamic>>>[];
      BusApiService.debugFetchBusETA =
          (String route, int dir, {int? targetStopSeq, String lang = 'zh'}) {
        final c = Completer<Map<String, dynamic>>();
        pending.add(c);
        return c.future;
      };

      final bus = BusController();
      addTearDown(bus.dispose);
      bus.setRoute('3');
      bus.stopsList = [for (var i = 1; i <= 5; i++) _makeStop(i)];
      bus.selectedStopSeq = 4;
      bus.etaData = {'status': '約 3 分鐘', 'busLicense': 'MB-1'};
      bus.lastEtaUpdatedAt = DateTime.now();
      bus.allBusesList = const [
        Bus(busLicense: 'MB-1', lat: 22.203, lng: 113.543, speed: 20, currentStopSeq: 3, atStop: false, etaMinutes: 3),
        Bus(busLicense: 'MB-2', lat: 22.2005, lng: 113.543, speed: 18, currentStopSeq: 2, atStop: false, etaMinutes: 4),
        Bus(busLicense: 'MB-3', lat: 22.198, lng: 113.543, speed: 22, currentStopSeq: 1, atStop: false, etaMinutes: 12),
      ];

      await pumpMap(tester, bus: bus);

      // Auto-opened stop card with stop metadata, 3 buses, and bunching headway (gap 1 min).
      expect(find.byKey(const ValueKey('map-stop-info-card')), findsOneWidget);
      expect(find.text('M104/1'), findsOneWidget);
      expect(find.byKey(const ValueKey('map-stop-arrival-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-stop-arrival-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-stop-arrival-2')), findsOneWidget);
      expect(find.textContaining('MB-1'), findsOneWidget);
      expect(find.textContaining('MB-2'), findsOneWidget);
      expect(find.textContaining('MB-3'), findsOneWidget);
      expect(find.byKey(const ValueKey('map-headway-info')), findsOneWidget);
      expect(find.textContaining('兩班車接近'), findsOneWidget);

      // Selected stop name label is always visible on the map.
      expect(find.byKey(const ValueKey('stop-label-4')), findsOneWidget);

      // Switch to stop 5: stale minutes from stop 4 must disappear immediately.
      await tester.tap(find.byKey(const ValueKey('stop-pin-5')));
      await tester.pump();
      expect(bus.selectedStopSeq, 5);
      expect(find.text('M105/1'), findsOneWidget);
      expect(find.textContaining('約 3 分鐘'), findsNothing);
      expect(pending, hasLength(1));

      // Complete ETA for stop 5 with new minutes.
      pending.single.complete({
        'success': true,
        'etaData': {'status': '約 6 分鐘', 'busLicense': 'MB-1'},
        'allBuses': const [
          Bus(busLicense: 'MB-1', lat: 22.203, lng: 113.543, speed: 20, currentStopSeq: 3, atStop: false, etaMinutes: 6),
        ],
      });
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('約 6 分鐘'), findsOneWidget);

      // Favorite toggle works directly from quick actions.
      expect(bus.favoriteRoutes.contains('3'), isFalse);
      await tester.tap(find.byKey(const ValueKey('map-action-favorite')));
      await tester.pump();
      expect(bus.favoriteRoutes.contains('3'), isTrue);

      // Close stop card via X button.
      await tester.tap(find.byKey(const ValueKey('map-stop-card-close')));
      await tester.pump();
      expect(find.byKey(const ValueKey('map-stop-info-card')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'alert markers, affected-stops banner, localized labels, and freshness staleness render accurately',
    (tester) async {
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeNow = DateTime(2026, 12, 23, 12, 0, 40);
      final bus = BusController();
      addTearDown(bus.dispose);
      bus.nowProvider = () => fakeNow;
      bus.setRoute('3');
      bus.stopsList = [
        _makeStop(1),
        _makeStop(2, hasAlert: true, alertUrl: 'internal_api_call'),
        _makeStop(3, hasAlert: true, alertUrl: 'https://www.dsat.gov.mo/notice'),
      ];
      bus.selectedStopSeq = 2;
      bus.etaData = {'status': '約 5 分鐘', 'busLicense': 'MB-STALE'};
      bus.lastEtaUpdatedAt = DateTime(2026, 12, 23, 12, 0, 5); // 35s old -> stale
      bus.allBusesList = const [
        Bus(busLicense: 'MB-STALE', lat: 22.198, lng: 113.543, speed: 15, currentStopSeq: 1, atStop: false, etaMinutes: 5),
      ];

      await pumpMap(tester, bus: bus, lang: 'en');

      // Alert badges on stops 2 & 3, NOT on stop 1.
      expect(find.byKey(const ValueKey('stop-alert-badge-1')), findsNothing);
      expect(find.byKey(const ValueKey('stop-alert-badge-2')), findsOneWidget);
      expect(find.byKey(const ValueKey('stop-alert-badge-3')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-affected-stops-banner')), findsOneWidget);
      expect(find.text('2 stop(s) affected on this route'), findsOneWidget);

      // Alert banner inside selected stop card.
      expect(find.byKey(const ValueKey('map-stop-alert-banner')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-stop-alert-details')), findsOneWidget);

      // Localized English stop name on map label.
      expect(find.byKey(const ValueKey('stop-label-2')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('stop-label-2')),
          matching: find.text('Test Stop 2'),
        ),
        findsOneWidget,
      );

      // Data freshness shows stale warning (35s old) and retry action.
      expect(find.byKey(const ValueKey('map-freshness-bar')), findsOneWidget);
      expect(find.textContaining('35 s ago'), findsWidgets);
      expect(find.byKey(const ValueKey('map-freshness-retry')), findsOneWidget);

      // Simulate fetch failure while preserving previous bus.
      BusApiService.debugFetchBusETA =
          (String route, int dir, {int? targetStopSeq, String lang = 'zh'}) async {
        return {'success': false, 'message': 'offline'};
      };
      await bus.fetchBusETA();
      await tester.pump();
      expect(bus.lastEtaFetchFailed, isTrue);
      expect(bus.allBusesList, hasLength(1));
      expect(find.textContaining('Refresh failed'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'enriched bus popup shows distance to selected stop, toggles follow-bus, and stops on user drag or bus disappearance',
    (tester) async {
      tester.view.physicalSize = const Size(600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bus = BusController();
      addTearDown(bus.dispose);
      bus.setRoute('3');
      bus.stopsList = [for (var i = 1; i <= 4; i++) _makeStop(i)];
      bus.selectedStopSeq = 3;
      bus.etaData = {'status': '約 4 分鐘', 'busLicense': 'MB-FOLLOW'};
      bus.allBusesList = const [
        Bus(
          busLicense: 'MB-FOLLOW',
          lat: 22.198,
          lng: 113.543,
          speed: 24,
          currentStopSeq: 1,
          atStop: false,
          etaMinutes: 4,
        ),
      ];

      await pumpMap(tester, bus: bus, autoOpenSelectedStopCard: false);

      // Open bus popup.
      await tester.tap(find.byKey(const ValueKey('bus-hit-MB-FOLLOW')));
      await tester.pump();
      expect(find.byKey(const ValueKey('bus-tab-MB-FOLLOW')), findsOneWidget);
      expect(find.text('距選中站 2 站 · 約 4 分鐘'), findsOneWidget);
      expect(find.text('現近：測試站1'), findsOneWidget);
      expect(find.byKey(const ValueKey('bus-follow-btn-MB-FOLLOW')), findsOneWidget);

      // Start following the bus.
      await tester.tap(find.byKey(const ValueKey('bus-follow-btn-MB-FOLLOW')));
      await tester.pump();
      expect(find.byKey(const ValueKey('map-following-banner')), findsOneWidget);
      expect(find.text('跟車中：MB-FOLLOW'), findsOneWidget);

      // Dragging the map cancels follow-bus so camera never fights user.
      final mapCenter = tester.getCenter(find.byType(FlutterMap));
      await tester.dragFrom(mapCenter, const Offset(120, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('map-following-banner')), findsNothing);

      // Re-enable following, then simulate bus disappearing from API list.
      await tester.tap(find.byKey(const ValueKey('bus-follow-btn-MB-FOLLOW')));
      await tester.pump();
      expect(find.byKey(const ValueKey('map-following-banner')), findsOneWidget);

      bus.allBusesList = const [];
      bus.notifyListeners();
      await tester.pump();
      expect(find.byKey(const ValueKey('map-following-banner')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'walking distance hidden without location; shown with nearest badge and toggleable 300m/500m radius circles when located',
    (tester) async {
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bus = BusController();
      addTearDown(bus.dispose);
      bus.setRoute('3');
      bus.stopsList = [for (var i = 1; i <= 3; i++) _makeStop(i)];
      bus.selectedStopSeq = 1;

      final loc = LocationController();
      addTearDown(loc.dispose);

      // 1. Without location permission/fix: no walking distance, no radius toggle, no error.
      await pumpMap(tester, bus: bus, location: loc);
      expect(find.byKey(const ValueKey('map-stop-walking-row')), findsNothing);
      expect(find.byKey(const ValueKey('walk-radius-fab')), findsNothing);
      expect(find.byType(CircleLayer), findsNothing);

      // 2. With user location near stop 1: walking row, nearest badge, and toggleable CircleLayer.
      loc.userLocation = const LatLng(22.199, 113.543);
      loc.notifyListeners();
      await tester.pump();

      expect(find.byKey(const ValueKey('map-stop-walking-row')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-stop-nearest-badge')), findsOneWidget);
      expect(find.byKey(const ValueKey('stop-nearest-ring-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('walk-radius-fab')), findsOneWidget);
      expect(find.byType(CircleLayer), findsNothing);

      await tester.tap(find.byKey(const ValueKey('walk-radius-fab')));
      await tester.pump();
      expect(find.byType(CircleLayer), findsOneWidget);

      // Easy Read + 1.35x text scale renders stop card without overflow.
      await pumpMap(
        tester,
        bus: bus,
        location: loc,
        easyRead: true,
        brightness: Brightness.light,
        textScale: 1.35,
      );
      expect(find.byKey(const ValueKey('map-stop-info-card')), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
