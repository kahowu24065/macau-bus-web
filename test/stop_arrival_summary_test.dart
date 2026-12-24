import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:macau_bus_app/constants/app_translations.dart';
import 'package:macau_bus_app/controllers/bus_controller.dart';
import 'package:macau_bus_app/models/bus.dart';
import 'package:macau_bus_app/services/open_data_config.dart';
import 'package:macau_bus_app/utils/stop_arrival_summary.dart';
import 'package:macau_bus_app/views/widgets/stop_warning_helper.dart';

String _tr(String key, [String lang = 'zh']) {
  return AppTranslations.data[lang]?[key] ?? AppTranslations.data['zh']?[key] ?? key;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    OpenDataConfig.instance.debugApply(
      configRealtime: true,
      configRouteNotices: true,
      etaRealtime: true,
    );
  });

  tearDown(() {
    OpenDataConfig.instance.debugReset();
  });

  group('buildStopArrivalSummary', () {
    test('returns up to 3 approaching buses sorted nearest-first', () {
      final bus = BusController();
      addTearDown(bus.dispose);
      bus.currentRoute = '3';
      bus.selectedStopSeq = 6;
      bus.etaData = {'status': '約 2 分鐘', 'busLicense': 'MB-1'};
      bus.allBusesList = const [
        Bus(busLicense: 'MB-PASSED', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 7, atStop: true, etaMinutes: 0),
        Bus(busLicense: 'MB-3', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 1, atStop: false, etaMinutes: 14),
        Bus(busLicense: 'MB-1', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 5, atStop: false, etaMinutes: 2),
        Bus(busLicense: 'MB-2', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 3, atStop: false, etaMinutes: 7),
        Bus(busLicense: 'MB-4', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 1, atStop: true, etaMinutes: 20),
      ];

      final summary = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(summary.serviceState, StopServiceState.normal);
      expect(summary.rows, hasLength(3));
      expect(summary.rows.map((r) => r.plate).toList(), ['MB-1', 'MB-2', 'MB-3']);
      expect(summary.rows[0].stopsAway, 1);
      expect(summary.rows[0].estimatedMinutes, 2);
      expect(summary.rows[1].stopsAway, 3);
      expect(summary.rows[1].estimatedMinutes, 7);
      expect(summary.rows[2].stopsAway, 5);
      expect(summary.rows[2].estimatedMinutes, 14);
      expect(summary.headway.status, HeadwayStatus.normal);
      expect(summary.headway.gapMinutes, 5);
    });

    test('drops stale minutes after stop switch while keeping stops away', () {
      final bus = BusController();
      addTearDown(bus.dispose);
      bus.currentRoute = '3';
      bus.selectedStopSeq = 4;
      bus.etaData = {'status': '約 5 分鐘'};
      bus.allBusesList = const [
        Bus(busLicense: 'MB-1', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 2, etaMinutes: 5),
        Bus(busLicense: 'MB-2', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 1, etaMinutes: 10),
      ];

      bus.selectStop(6);
      final summary = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(summary.minutesReady, isFalse);
      expect(summary.rows, hasLength(3));
      expect(summary.rows[0].estimatedMinutes, isNull);
      expect(summary.rows[0].status, contains('4'));
      expect(summary.rows[0].status, isNot(contains('5 分鐘')));
      expect(summary.rows[2].isPlaceholder, isTrue);
      expect(summary.rows[2].status, _tr('waiting_at_terminal'));
      expect(summary.headway.status, HeadwayStatus.insufficient);
    });

    test('appends a single waiting_at_terminal row when 1 or 2 real buses approach under maxBuses: 3', () {
      final bus = BusController();
      addTearDown(bus.dispose);
      bus.currentRoute = '102';
      bus.selectedStopSeq = 6;
      bus.etaData = {'status': '約 8 分鐘', 'busLicense': 'AC3981'};

      // 1 real bus -> 1 real + 1 waiting_at_terminal (no duplicate placeholder)
      bus.allBusesList = const [
        Bus(busLicense: 'AC3981', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 3, etaMinutes: 8),
      ];
      final oneBus = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(oneBus.rows, hasLength(2));
      expect(oneBus.rows[0].plate, 'AC3981');
      expect(oneBus.rows[1].isPlaceholder, isTrue);
      expect(oneBus.rows[1].status, _tr('waiting_at_terminal'));

      // 2 real buses -> 2 real + 1 waiting_at_terminal (3 rows)
      bus.allBusesList = const [
        Bus(busLicense: 'AC3981', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 3, etaMinutes: 8),
        Bus(busLicense: 'AC3982', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 1, etaMinutes: 16),
      ];
      final twoBuses = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(twoBuses.rows, hasLength(3));
      expect(twoBuses.rows[0].plate, 'AC3981');
      expect(twoBuses.rows[1].plate, 'AC3982');
      expect(twoBuses.rows[2].isPlaceholder, isTrue);
      expect(twoBuses.rows[2].status, _tr('waiting_at_terminal'));
    });

    test('handles service ended, not started, no service today, and last bus', () {
      final bus = BusController();
      addTearDown(bus.dispose);
      bus.currentRoute = '3';
      bus.selectedStopSeq = 2;

      bus.etaData = {'status': '本日不設服務'};
      bus.allBusesList = const [];
      var s = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(s.serviceState, StopServiceState.noServiceToday);
      expect(s.rows.first.status, _tr('no_service_today'));

      bus.etaData = {'status': '本日服務已結束'};
      s = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(s.serviceState, StopServiceState.ended);
      expect(s.rows.first.status, _tr('service_ended'));

      bus.etaData = {'status': '本日服務尚未開始'};
      s = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(s.serviceState, StopServiceState.notStarted);
      expect(s.rows.first.status, _tr('service_not_started'));

      bus.etaData = {'status': '尾班車已過'};
      bus.allBusesList = const [
        Bus(busLicense: 'MB-LAST', lat: 22.2, lng: 113.5, speed: 20, currentStopSeq: 5, atStop: true),
      ];
      s = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(s.serviceState, StopServiceState.lastBus);
      expect(s.rows.first.status, _tr('last_bus_departed'));
    });

    test('respects showLiveArrivals == false', () {
      OpenDataConfig.instance.debugApply(configRealtime: false, etaRealtime: false);
      final bus = BusController();
      addTearDown(bus.dispose);
      bus.currentRoute = '3';
      bus.selectedStopSeq = 2;
      final summary = buildStopArrivalSummary(bus, _tr, easyRead: false, maxBuses: 3);
      expect(summary.serviceState, StopServiceState.realtimePending);
      expect(summary.rows, isEmpty);
    });
  });

  group('computeHeadwayInsight', () {
    test('detects bunching, normal, large gap, and insufficient cases', () {
      final bunched = computeHeadwayInsight(
        approachingMinutes: const [3, 4],
        minutesReady: true,
      );
      expect(bunched.status, HeadwayStatus.bunching);
      expect(bunched.gapMinutes, 1);

      final normal = computeHeadwayInsight(
        approachingMinutes: const [3, 10],
        minutesReady: true,
      );
      expect(normal.status, HeadwayStatus.normal);
      expect(normal.gapMinutes, 7);

      final largeGap = computeHeadwayInsight(
        approachingMinutes: const [2, 20],
        minutesReady: true,
      );
      expect(largeGap.status, HeadwayStatus.largeGap);
      expect(largeGap.gapMinutes, 18);

      final missingEta = computeHeadwayInsight(
        approachingMinutes: const [2, null],
        minutesReady: true,
      );
      expect(missingEta.status, HeadwayStatus.insufficient);
      expect(missingEta.hasMultipleApproaching, isTrue);

      final singleBus = computeHeadwayInsight(
        approachingMinutes: const [2],
        minutesReady: true,
      );
      expect(singleBus.status, HeadwayStatus.insufficient);
      expect(singleBus.hasMultipleApproaching, isFalse);
    });
  });

  group('computeBusToSelectedStop', () {
    test('computes stops away, minutes, at stop, and passed states', () {
      final busCtrl = BusController();
      addTearDown(busCtrl.dispose);
      busCtrl.currentRoute = '3';
      busCtrl.selectedStopSeq = 5;
      busCtrl.etaData = {'status': '約 4 分鐘'};
      const approachBus = Bus(
        busLicense: 'MB-A',
        lat: 22.2,
        lng: 113.5,
        speed: 25,
        currentStopSeq: 3,
        atStop: false,
        etaMinutes: 4,
      );
      const atBus = Bus(
        busLicense: 'MB-AT',
        lat: 22.2,
        lng: 113.5,
        speed: 0,
        currentStopSeq: 5,
        atStop: true,
      );
      const leavingBus = Bus(
        busLicense: 'MB-LEFT',
        lat: 22.2,
        lng: 113.5,
        speed: 15,
        currentStopSeq: 5,
        atStop: false,
      );
      const passedBus = Bus(
        busLicense: 'MB-PAST',
        lat: 22.2,
        lng: 113.5,
        speed: 30,
        currentStopSeq: 6,
        atStop: false,
      );
      busCtrl.allBusesList = const [approachBus, atBus, leavingBus, passedBus];

      final rApproach = computeBusToSelectedStop(busCtrl, approachBus)!;
      expect(rApproach.hasPassed, isFalse);
      expect(rApproach.atSelectedStop, isFalse);
      expect(rApproach.stopsAway, 2);
      expect(rApproach.estimatedMinutes, 4);

      final rAt = computeBusToSelectedStop(busCtrl, atBus)!;
      expect(rAt.atSelectedStop, isTrue);
      expect(rAt.hasPassed, isFalse);

      final rLeaving = computeBusToSelectedStop(busCtrl, leavingBus)!;
      expect(rLeaving.hasPassed, isTrue);

      final rPassed = computeBusToSelectedStop(busCtrl, passedBus)!;
      expect(rPassed.hasPassed, isTrue);
    });
  });

  group('parseExternalAlertUrl', () {
    test('allows only http/https external URLs and rejects internal sentinels', () {
      expect(parseExternalAlertUrl('https://www.dsat.gov.mo/notice/1'), isNotNull);
      expect(parseExternalAlertUrl('http://example.com/a'), isNotNull);
      expect(parseExternalAlertUrl('internal_api_call'), isNull);
      expect(parseExternalAlertUrl('internal:123'), isNull);
      expect(parseExternalAlertUrl(''), isNull);
      expect(parseExternalAlertUrl(null), isNull);
      expect(parseExternalAlertUrl('javascript:alert(1)'), isNull);
      expect(parseExternalAlertUrl('/relative/path'), isNull);
    });
  });

  group('computeWalkingDistance & i18n parity', () {
    test('formats meters and kilometers with explicit straight-line wording', () {
      final near = computeWalkingDistance(
        const LatLng(22.1987, 113.5439),
        const LatLng(22.2005, 113.5439),
      );
      expect(near.meters, inInclusiveRange(150, 260));
      expect(near.estimatedMinutes, greaterThanOrEqualTo(2));
      expect(near.format((k) => _tr(k, 'zh')), contains('直線約'));
      expect(near.format((k) => _tr(k, 'en')), contains('straight'));

      final far = computeWalkingDistance(
        const LatLng(22.1987, 113.5439),
        const LatLng(22.2120, 113.5439),
      );
      expect(far.meters, greaterThan(1000));
      expect(far.format((k) => _tr(k, 'zh')), contains('公里'));
      expect(far.format((k) => _tr(k, 'pt')), contains('km'));
    });

    test('all new map translation keys exist across zh, zhHans, pt, and en', () {
      const keys = [
        'map_affected_stops',
        'map_view_alert_details',
        'map_stop_alert_banner',
        'map_updated_ago',
        'map_next_refresh',
        'map_data_stale',
        'map_refresh_failed_stale',
        'map_refresh_failed',
        'map_retry',
        'map_updating_eta',
        'map_headway_normal',
        'map_headway_bunching',
        'map_headway_large_gap',
        'map_headway_after_next',
        'map_headway_unavailable',
        'map_bus_to_selected_stops',
        'map_bus_to_selected_stops_mins',
        'map_bus_at_selected',
        'map_bus_passed_selected',
        'map_bus_near_stop',
        'map_follow_bus',
        'map_stop_following',
        'map_following_banner',
        'map_follow_ended',
        'map_straight_walk_m',
        'map_straight_walk_km',
        'map_nearest_stop_badge',
        'map_walk_radius_toggle',
        'map_at_stop_badge',
      ];
      for (final lang in const ['zh', 'zhHans', 'pt', 'en']) {
        final dict = AppTranslations.data[lang]!;
        for (final key in keys) {
          expect(
            dict[key],
            isNotNull,
            reason: 'Missing key "$key" in language "$lang"',
          );
          expect(
            dict[key]!.trim(),
            isNotEmpty,
            reason: 'Empty key "$key" in language "$lang"',
          );
        }
      }
    });
  });
}
