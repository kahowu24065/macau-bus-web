import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import '../constants/app_translations.dart';
import '../controllers/bus_controller.dart';
import '../models/bus.dart';
import 'bus_eta_estimate.dart';
import 'easy_read_arrival.dart';

/// High-level service state for a stop on the active route/direction.
enum StopServiceState {
  normal,
  notStarted,
  lastBus,
  ended,
  noServiceToday,
  realtimePending,
  loading,
}

/// One arrival row rendered on both the route stop card and the map stop card.
class UpcomingBusRow {
  final String status;
  final String plate;
  final int? stopsAway;
  final int? estimatedMinutes;
  final bool atStop;
  final bool isPlaceholder;

  const UpcomingBusRow({
    required this.status,
    required this.plate,
    this.stopsAway,
    this.estimatedMinutes,
    this.atStop = false,
    this.isPlaceholder = false,
  });

  Map<String, String> toLegacyMap() => {'status': status, 'plate': plate};
}

enum HeadwayStatus {
  normal,
  bunching,
  largeGap,
  insufficient,
}

class HeadwayInsight {
  final HeadwayStatus status;
  final int? gapMinutes;
  final int? secondBusWaitMinutes;
  final bool hasMultipleApproaching;

  const HeadwayInsight({
    required this.status,
    this.gapMinutes,
    this.secondBusWaitMinutes,
    this.hasMultipleApproaching = false,
  });
}

class StopArrivalSummary {
  final List<UpcomingBusRow> rows;
  final StopServiceState serviceState;
  final HeadwayInsight headway;
  final bool minutesReady;

  const StopArrivalSummary({
    required this.rows,
    required this.serviceState,
    required this.headway,
    required this.minutesReady,
  });
}

/// Relation between a specific [Bus] and the currently selected stop.
class BusToStopRelation {
  final int stopsAway;
  final int? estimatedMinutes;
  final bool atSelectedStop;
  final bool hasPassed;

  const BusToStopRelation({
    required this.stopsAway,
    required this.estimatedMinutes,
    required this.atSelectedStop,
    required this.hasPassed,
  });
}

/// Straight-line distance & rough walking estimate between user and a stop.
class WalkingDistanceEstimate {
  final int meters;
  final int estimatedMinutes;

  const WalkingDistanceEstimate({
    required this.meters,
    required this.estimatedMinutes,
  });

  String format(String Function(String key) tr) {
    if (meters >= 1000) {
      final km = (meters / 1000.0).toStringAsFixed(1);
      return tr('map_straight_walk_km')
          .replaceAll('@dist', km)
          .replaceAll('@mins', '$estimatedMinutes');
    }
    return tr('map_straight_walk_m')
        .replaceAll('@dist', '$meters')
        .replaceAll('@mins', '$estimatedMinutes');
  }
}

/// Straight-line distance estimate (~75 m/min walking pace, minimum 1 min).
WalkingDistanceEstimate computeWalkingDistance(LatLng from, LatLng to) {
  const calc = Distance();
  final rawMeters = calc.as(LengthUnit.Meter, from, to);
  final meters = rawMeters.isFinite && rawMeters >= 0 ? rawMeters.round() : 0;
  final mins = math.max(1, (meters / 75.0).ceil());
  return WalkingDistanceEstimate(meters: meters, estimatedMinutes: mins);
}

/// Computes headway / bunching / large-gap insight from approaching buses' ETAs.
///
/// Only buses approaching the target stop with concrete minute counts are used;
/// missing ETAs return [HeadwayStatus.insufficient] instead of guessing.
HeadwayInsight computeHeadwayInsight({
  required List<int?> approachingMinutes,
  required bool minutesReady,
  int bunchingMaxGapMins = 2,
  int largeGapMinMins = 15,
}) {
  final hasMultiple = approachingMinutes.length >= 2;
  if (!minutesReady || !hasMultiple) {
    return HeadwayInsight(
      status: HeadwayStatus.insufficient,
      hasMultipleApproaching: hasMultiple,
    );
  }
  final first = approachingMinutes[0];
  final second = approachingMinutes[1];
  if (first == null || second == null) {
    return const HeadwayInsight(
      status: HeadwayStatus.insufficient,
      hasMultipleApproaching: true,
    );
  }
  final gap = math.max(0, second - first);
  final HeadwayStatus status;
  if (gap <= bunchingMaxGapMins) {
    status = HeadwayStatus.bunching;
  } else if (gap >= largeGapMinMins) {
    status = HeadwayStatus.largeGap;
  } else {
    status = HeadwayStatus.normal;
  }
  return HeadwayInsight(
    status: status,
    gapMinutes: gap,
    secondBusWaitMinutes: second,
    hasMultipleApproaching: true,
  );
}

/// Builds the unified approaching-bus rows, service status, and headway insight
/// for [busCtrl.selectedStopSeq]. Shared by [BusRouteScreen] and [MapScreen].
StopArrivalSummary buildStopArrivalSummary(
  BusController busCtrl,
  String Function(String key) tr, {
  required bool easyRead,
  int maxBuses = 2,
  DateTime? now,
}) {
  if (!busCtrl.showLiveArrivals) {
    return const StopArrivalSummary(
      rows: [],
      serviceState: StopServiceState.realtimePending,
      headway: HeadwayInsight(status: HeadwayStatus.insufficient),
      minutesReady: false,
    );
  }
  if (busCtrl.etaData == null && busCtrl.allBusesList.isEmpty) {
    return StopArrivalSummary(
      rows: const [],
      serviceState: busCtrl.isLoadingETA
          ? StopServiceState.loading
          : StopServiceState.normal,
      headway: const HeadwayInsight(status: HeadwayStatus.insufficient),
      minutesReady: busCtrl.etaMinutesForSelectedStop,
    );
  }

  final rawEtaStatus = busCtrl.etaData?['status']?.toString() ?? '';
  final cleanEta =
      rawEtaStatus.replaceAll(RegExp(r'[\(（].*?[\)）]'), '').trim();

  final hasBusesOnRoad = busCtrl.allBusesList.isNotEmpty;
  final isTerminalNoService =
      busCtrl.isNoServiceToday || cleanEta.contains('不設服務');

  final endedFromEta = cleanEta.contains('本日服務已結束') ||
      cleanEta.contains('服務已結束') ||
      cleanEta.contains('收車') ||
      cleanEta.contains('尾班車已過') ||
      cleanEta.toLowerCase().contains('service ended') ||
      cleanEta.toLowerCase().contains('terminad');
  final notStartedFromEta = cleanEta.contains('尚未開始') ||
      cleanEta.contains('未開始') ||
      cleanEta.toLowerCase().contains('not started') ||
      cleanEta.toLowerCase().contains('não iniciado') ||
      cleanEta.toLowerCase().contains('nao iniciado');

  final isServiceStopped = busCtrl.isServiceNotStarted ||
      busCtrl.isServiceEnded ||
      notStartedFromEta ||
      endedFromEta;

  final minutesReady = busCtrl.etaMinutesForSelectedStop;
  int? firstBusMins;
  if (minutesReady) {
    final minMatch = RegExp(
      r'(?:約\s*|~\s*)?(\d+)\s*(?:分鐘|mins|min)',
      caseSensitive: false,
    ).firstMatch(cleanEta);
    if (minMatch != null) {
      firstBusMins = int.tryParse(minMatch.group(1)!);
    }
  }

  final officialPlate = busCtrl.etaData?['busLicense']?.toString() ??
      busCtrl.etaData?['busPlate']?.toString() ??
      busCtrl.etaData?['plate']?.toString() ??
      '';

  final rows = <UpcomingBusRow>[];
  final approachingMinutesForHeadway = <int?>[];

  if (busCtrl.selectedStopSeq != null && hasBusesOnRoad) {
    final targetSeq = busCtrl.selectedStopSeq!;
    final approachingBuses = busCtrl.allBusesList.where((b) {
      if (b.currentStopSeq <= 0 || b.currentStopSeq > targetSeq) {
        return false;
      }
      // Still tagged with this stop after leaving it. The next bus is first.
      if (b.currentStopSeq == targetSeq && !b.atStop) return false;
      return true;
    }).toList()
      ..sort(
        (a, b) => (targetSeq - a.currentStopSeq)
            .compareTo(targetSeq - b.currentStopSeq),
      );

    var firstBusDiff = -1;
    var referenceMinutes = firstBusMins;
    var seenRow = 0;

    for (final bus in approachingBuses) {
      final diff = targetSeq - bus.currentStopSeq;
      if (firstBusDiff == -1) firstBusDiff = diff;
      final isFirst = seenRow == 0;
      String status;
      int? concreteMins;
      if (diff > 0) {
        final estimated = approachingEtaMinutes(
          busEtaMinutes: minutesReady ? bus.etaMinutes : null,
          isFirst: isFirst,
          stopsAway: diff,
          firstStopsAway: firstBusDiff,
          firstStatusMinutes: isFirst ? firstBusMins : referenceMinutes,
        );
        if (isFirst && estimated != null) referenceMinutes = estimated;
        final estimatedMins = estimated ?? 0;
        if (minutesReady && estimated != null && estimated > 0) {
          concreteMins = estimated;
        }
        status = approachingStatus(
          easyRead: easyRead,
          stopsAway: diff,
          estimatedMins: estimatedMins,
          tr: tr,
        );
      } else {
        if (minutesReady) concreteMins = 0;
        status = approachingStatus(
          easyRead: easyRead,
          stopsAway: 0,
          estimatedMins: 0,
          tr: tr,
        );
      }

      if (approachingMinutesForHeadway.length < 2) {
        approachingMinutesForHeadway.add(concreteMins);
      }
      if (rows.length < maxBuses) {
        rows.add(
          UpcomingBusRow(
            status: status,
            plate: bus.busLicense.trim(),
            stopsAway: diff,
            estimatedMinutes: concreteMins,
            atStop: diff <= 0 && bus.atStop,
          ),
        );
      }
      seenRow++;
      if (rows.length >= maxBuses && approachingMinutesForHeadway.length >= 2) {
        break;
      }
    }
  }

  final clock = now ?? DateTime.now();
  StopServiceState serviceState = StopServiceState.normal;
  if (isTerminalNoService) {
    serviceState = StopServiceState.noServiceToday;
  } else if (hasBusesOnRoad && isServiceStopped) {
    serviceState = StopServiceState.lastBus;
  } else if (busCtrl.isServiceEnded || endedFromEta) {
    serviceState = StopServiceState.ended;
  } else if (busCtrl.isServiceNotStarted || notStartedFromEta) {
    serviceState = StopServiceState.notStarted;
  } else if (isServiceStopped) {
    serviceState = clock.hour < 4
        ? StopServiceState.ended
        : StopServiceState.notStarted;
  }

  if (rows.isEmpty) {
    if (isTerminalNoService) {
      rows.add(UpcomingBusRow(
        status: tr('no_service_today'),
        plate: '',
        isPlaceholder: true,
      ));
    } else if (hasBusesOnRoad && isServiceStopped) {
      rows.add(UpcomingBusRow(
        status: tr('last_bus_departed'),
        plate: '',
        isPlaceholder: true,
      ));
    } else if (busCtrl.isServiceEnded || endedFromEta) {
      rows.add(UpcomingBusRow(
        status: tr('service_ended'),
        plate: '',
        isPlaceholder: true,
      ));
    } else if (busCtrl.isServiceNotStarted || notStartedFromEta) {
      rows.add(UpcomingBusRow(
        status: tr('service_not_started'),
        plate: '',
        isPlaceholder: true,
      ));
    } else if (isServiceStopped) {
      rows.add(UpcomingBusRow(
        status: clock.hour < 4
            ? tr('service_ended')
            : tr('service_not_started'),
        plate: '',
        isPlaceholder: true,
      ));
    } else if (busCtrl.etaData != null && !minutesReady) {
      rows.add(UpcomingBusRow(
        status: tr('click_to_update'),
        plate: '',
        isPlaceholder: true,
      ));
    } else if (busCtrl.etaData != null) {
      rows.add(UpcomingBusRow(
        status: cleanEta.isEmpty
            ? tr('click_to_update')
            : presentArrivalStatus(
                easyRead: easyRead,
                status: AppTranslations.localizeEtaStatus(cleanEta, tr),
                tr: tr,
              ),
        plate: officialPlate.trim(),
        isPlaceholder: cleanEta.isEmpty,
      ));
    }
  }

  final isStoppedStatus = rows.isNotEmpty &&
      ((rows.first.status).contains(tr('service_ended')) ||
          (rows.first.status).contains(tr('service_not_started')) ||
          (rows.first.status).contains(tr('no_service_today')) ||
          (rows.first.status).contains(tr('last_bus_departed')) ||
          (rows.first.status).contains(tr('waiting_at_terminal')) ||
          (rows.first.status).contains('等候總站發車') ||
          (rows.first.status).contains(tr('click_to_update')));

  if (!isStoppedStatus && rows.isNotEmpty && rows.length < maxBuses) {
    if (isServiceStopped) {
      rows.add(UpcomingBusRow(
        status: tr('last_bus_departed'),
        plate: '',
        isPlaceholder: true,
      ));
    } else {
      rows.add(UpcomingBusRow(
        status: tr('waiting_at_terminal'),
        plate: '',
        isPlaceholder: true,
      ));
    }
  }

  final headway = computeHeadwayInsight(
    approachingMinutes: approachingMinutesForHeadway,
    minutesReady: minutesReady,
  );

  return StopArrivalSummary(
    rows: rows,
    serviceState: serviceState,
    headway: headway,
    minutesReady: minutesReady,
  );
}

/// Computes how many stops & minutes a specific [bus] is from [busCtrl.selectedStopSeq].
/// Returns null if no stop is selected or the bus has no valid stop seq.
BusToStopRelation? computeBusToSelectedStop(BusController busCtrl, Bus bus) {
  final targetSeq = busCtrl.selectedStopSeq;
  if (targetSeq == null || targetSeq <= 0 || bus.currentStopSeq <= 0) {
    return null;
  }
  final diff = targetSeq - bus.currentStopSeq;
  if (diff < 0 || (diff == 0 && !bus.atStop)) {
    return BusToStopRelation(
      stopsAway: 0,
      estimatedMinutes: null,
      atSelectedStop: false,
      hasPassed: true,
    );
  }
  if (diff == 0 && bus.atStop) {
    return const BusToStopRelation(
      stopsAway: 0,
      estimatedMinutes: 0,
      atSelectedStop: true,
      hasPassed: false,
    );
  }

  int? mins;
  if (busCtrl.etaMinutesForSelectedStop) {
    mins = boardingBusLiveMinutes(
      buses: busCtrl.allBusesList,
      targetSeq: targetSeq,
      license: bus.busLicense,
      etaStatus: busCtrl.etaData?['status']?.toString(),
    );
    if (mins != null && mins <= 0) mins = null;
  }
  return BusToStopRelation(
    stopsAway: diff,
    estimatedMinutes: mins,
    atSelectedStop: false,
    hasPassed: false,
  );
}
