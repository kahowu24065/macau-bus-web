import 'dart:ui';

import 'package:flutter/material.dart';

import '../../constants/feature_flags.dart';
import '../../controllers/bus_controller.dart';
import '../../controllers/language_controller.dart';
import '../../models/bus_stop.dart';
import '../../models/nearby_stop.dart';
import '../../utils/stop_arrival_summary.dart';

/// Compact bottom card shown on [MapScreen] for the currently selected stop.
///
/// Displays stop metadata, alert banner (if any), up to 3 approaching buses
/// via [buildStopArrivalSummary], headway insight, data freshness, straight-line
/// walking estimate (when location is available), optional transfer routes,
/// and quick actions.
class MapStopInfoCard extends StatelessWidget {
  const MapStopInfoCard({
    super.key,
    required this.stop,
    required this.busCtrl,
    required this.langCtrl,
    required this.summary,
    required this.isDark,
    required this.easyRead,
    required this.isNearestStop,
    required this.walkingDistance,
    required this.onClose,
    required this.onRefresh,
    required this.onToggleBoarding,
    required this.onToggleAlighting,
    required this.onToggleFavorite,
    required this.onOpenTimetable,
    required this.onOpenWarning,
    this.transferRoutes = const [],
    this.isLoadingTransfers = false,
    this.onSelectTransferRoute,
  });

  final BusStop stop;
  final BusController busCtrl;
  final LanguageController langCtrl;
  final StopArrivalSummary summary;
  final bool isDark;
  final bool easyRead;
  final bool isNearestStop;
  final WalkingDistanceEstimate? walkingDistance;
  final VoidCallback onClose;
  final VoidCallback onRefresh;
  final VoidCallback onToggleBoarding;
  final VoidCallback onToggleAlighting;
  final VoidCallback onToggleFavorite;
  final VoidCallback onOpenTimetable;
  final VoidCallback onOpenWarning;
  final List<TransferRouteInfo> transferRoutes;
  final bool isLoadingTransfers;
  final ValueChanged<TransferRouteInfo>? onSelectTransferRoute;

  @override
  Widget build(BuildContext context) {
    final tr = langCtrl.tr;
    final showAlert = busCtrl.showRouteNotices && stop.hasAlert;
    final localizedName = stop.getLocalizedName(langCtrl.currentLanguage);
    final hasBoarding = busCtrl.boardingStopSeq == stop.seq;
    final hasAlighting = busCtrl.alightingStopSeq == stop.seq;
    final isFavorite = busCtrl.favoriteRoutes.contains(busCtrl.currentRoute);
    final titleColor = isDark ? Colors.white : Colors.black87;
    final subtleColor = isDark ? Colors.white70 : Colors.black54;

    final screenHeight = MediaQuery.sizeOf(context).height;
    final maxHeight = easyRead
        ? (screenHeight * 0.50).clamp(360.0, 460.0)
        : (screenHeight * 0.44).clamp(320.0, 395.0);

    return ConstrainedBox(
      key: const ValueKey('map-stop-info-card'),
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            decoration: BoxDecoration(
              color: isDark
                  ? const Color(0xE618181A)
                  : const Color(0xF2FFFFFF),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: showAlert
                    ? Colors.redAccent.withValues(alpha: 0.65)
                    : (isDark
                        ? Colors.white.withValues(alpha: 0.18)
                        : Colors.black.withValues(alpha: 0.12)),
                width: 1.2,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black38,
                  blurRadius: 14,
                  offset: Offset(0, 6),
                ),
              ],
            ),
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              padding: EdgeInsets.fromLTRB(
                14,
                easyRead ? 12 : 10,
                10,
                easyRead ? 12 : 10,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(
                    localizedName: localizedName,
                    showAlert: showAlert,
                    titleColor: titleColor,
                    subtleColor: subtleColor,
                    tr: tr,
                  ),
                  if (walkingDistance != null) ...[
                    const SizedBox(height: 4),
                    _buildWalkingRow(walkingDistance!, subtleColor, tr),
                  ],
                  if (showAlert) ...[
                    const SizedBox(height: 8),
                    _buildAlertBanner(tr),
                  ],
                  const SizedBox(height: 8),
                  _buildArrivalsSection(tr, subtleColor),
                  if (busCtrl.showLiveArrivals) ...[
                    _buildHeadwayRow(tr, subtleColor),
                    const SizedBox(height: 6),
                    _buildFreshnessRow(tr, subtleColor),
                  ],
                  if (isLoadingTransfers || transferRoutes.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _buildTransferRoutesSection(tr, subtleColor),
                  ],
                  const SizedBox(height: 8),
                  _buildQuickActions(
                    tr: tr,
                    hasBoarding: hasBoarding,
                    hasAlighting: hasAlighting,
                    isFavorite: isFavorite,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTransferRoutesSection(
    String Function(String) tr,
    Color subtleColor,
  ) {
    return Column(
      key: const ValueKey('map-stop-transfer-section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(Icons.swap_horiz, size: easyRead ? 16 : 14, color: subtleColor),
            const SizedBox(width: 4),
            Text(
              tr('map_transfer_routes'),
              style: TextStyle(
                color: subtleColor,
                fontSize: easyRead ? 13 : 11.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (isLoadingTransfers && transferRoutes.isEmpty) ...[
              const SizedBox(width: 6),
              Text(
                tr('map_transfer_loading'),
                style: TextStyle(
                  color: subtleColor,
                  fontSize: easyRead ? 12 : 10.5,
                ),
              ),
            ],
          ],
        ),
        if (transferRoutes.isNotEmpty) ...[
          const SizedBox(height: 5),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: transferRoutes.take(12).map((item) {
                final etaLabel = item.etaMinutes != null
                    ? (item.etaMinutes! <= 0
                        ? tr('arriving_short')
                        : '${item.etaMinutes}${tr('min_short')}')
                    : null;
                final headwayLabel = (etaLabel == null &&
                        item.scheduleHeadway != null &&
                        item.scheduleHeadway!.isNotEmpty)
                    ? '${item.scheduleHeadway}${tr('min_short')}'
                    : null;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: InkWell(
                    key: ValueKey('map-transfer-${item.route}-${item.dir}'),
                    borderRadius: BorderRadius.circular(10),
                    onTap: onSelectTransferRoute == null
                        ? null
                        : () => onSelectTransferRoute!(item),
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: easyRead ? 10 : 8,
                        vertical: easyRead ? 5 : 3.5,
                      ),
                      decoration: BoxDecoration(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.10)
                            : Colors.black.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: item.samePole
                              ? Colors.tealAccent.withValues(alpha: 0.55)
                              : (isDark ? Colors.white24 : Colors.black26),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            item.route,
                            style: TextStyle(
                              color: isDark ? Colors.white : Colors.black87,
                              fontSize: easyRead ? 13.5 : 12,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          if (etaLabel != null) ...[
                            const SizedBox(width: 4),
                            Text(
                              etaLabel,
                              style: TextStyle(
                                color: Colors.amber.shade700,
                                fontSize: easyRead ? 12 : 10.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ] else if (headwayLabel != null) ...[
                            const SizedBox(width: 4),
                            Text(
                              headwayLabel,
                              style: TextStyle(
                                color: subtleColor,
                                fontSize: easyRead ? 11.5 : 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(growable: false),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildHeader({
    required String localizedName,
    required bool showAlert,
    required Color titleColor,
    required Color subtleColor,
    required String Function(String) tr,
  }) {
    final badgeSize = easyRead ? 34.0 : 28.0;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: badgeSize,
          height: badgeSize,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.amber,
            shape: BoxShape.circle,
            border: Border.all(
              color: showAlert
                  ? Colors.redAccent
                  : const Color.fromARGB(255, 114, 0, 162),
              width: 2,
            ),
          ),
          child: Text(
            '${stop.seq}',
            style: TextStyle(
              color: Colors.black,
              fontSize: easyRead ? 15 : 13,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      localizedName,
                      maxLines: easyRead ? 2 : 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: titleColor,
                        fontSize: easyRead ? 18 : 15,
                        fontWeight: FontWeight.w800,
                        height: 1.2,
                      ),
                    ),
                  ),
                  if (isNearestStop) ...[
                    const SizedBox(width: 6),
                    Container(
                      key: const ValueKey('map-stop-nearest-badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.green.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: Colors.green.withValues(alpha: 0.6),
                        ),
                      ),
                      child: Text(
                        tr('map_nearest_stop_badge'),
                        style: TextStyle(
                          color: isDark
                              ? Colors.greenAccent
                              : Colors.green.shade800,
                          fontSize: easyRead ? 12 : 10,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (stop.code.isNotEmpty)
                Text(
                  stop.code,
                  style: TextStyle(
                    color: subtleColor,
                    fontSize: easyRead ? 13 : 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
            ],
          ),
        ),
        if (busCtrl.isEtaInFlight || !summary.minutesReady && busCtrl.showLiveArrivals && busCtrl.etaData != null)
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Colors.amber.shade600,
              ),
            ),
          ),
        SizedBox(
          width: easyRead ? 44 : 34,
          height: easyRead ? 44 : 34,
          child: IconButton(
            key: const ValueKey('map-stop-card-close'),
            padding: EdgeInsets.zero,
            icon: Icon(
              Icons.close,
              size: easyRead ? 24 : 20,
              color: subtleColor,
            ),
            onPressed: onClose,
          ),
        ),
      ],
    );
  }

  Widget _buildWalkingRow(
    WalkingDistanceEstimate walking,
    Color subtleColor,
    String Function(String) tr,
  ) {
    return Row(
      key: const ValueKey('map-stop-walking-row'),
      children: [
        Icon(
          Icons.directions_walk,
          size: easyRead ? 17 : 14,
          color: isDark ? Colors.lightBlueAccent : Colors.blue.shade700,
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            walking.format(tr),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: subtleColor,
              fontSize: easyRead ? 14 : 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildAlertBanner(String Function(String) tr) {
    return Container(
      key: const ValueKey('map-stop-alert-banner'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.redAccent.withValues(alpha: isDark ? 0.2 : 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.redAccent.withValues(alpha: 0.5)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            color: Colors.redAccent,
            size: 18,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              easyRead
                  ? tr('easy_read_stop_closed')
                  : tr('map_stop_alert_banner'),
              style: TextStyle(
                color: isDark ? Colors.red.shade200 : Colors.red.shade900,
                fontSize: easyRead ? 15 : 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            key: const ValueKey('map-stop-alert-details'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: Size(easyRead ? 64 : 48, easyRead ? 36 : 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              foregroundColor: Colors.redAccent,
            ),
            onPressed: onOpenWarning,
            child: Text(
              tr('map_view_alert_details'),
              style: TextStyle(
                fontSize: easyRead ? 14 : 12,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildArrivalsSection(
    String Function(String) tr,
    Color subtleColor,
  ) {
    if (!busCtrl.showLiveArrivals) {
      return Text(
        tr('realtime_pending'),
        style: TextStyle(
          color: subtleColor,
          fontSize: easyRead ? 16 : 13,
          fontWeight: FontWeight.w600,
        ),
      );
    }

    if (busCtrl.isLoadingETA && summary.rows.isEmpty) {
      return Row(
        children: [
          const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Colors.amber,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            tr('loading_data'),
            style: TextStyle(
              color: subtleColor,
              fontSize: easyRead ? 15 : 13,
            ),
          ),
        ],
      );
    }

    if (summary.rows.isEmpty) {
      return Text(
        tr('click_to_update'),
        style: TextStyle(
          color: subtleColor,
          fontSize: easyRead ? 15 : 13,
        ),
      );
    }

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            width: 3.5,
            decoration: BoxDecoration(
              color: _barColor(),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < summary.rows.length; i++)
                  _buildArrivalRow(i, summary.rows[i], tr),
                if (!summary.minutesReady &&
                    summary.rows.any((r) => !r.isPlaceholder))
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      tr('map_updating_eta'),
                      style: TextStyle(
                        color: subtleColor,
                        fontSize: easyRead ? 13 : 11,
                        fontStyle: FontStyle.italic,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Color _barColor() {
    switch (summary.serviceState) {
      case StopServiceState.ended:
      case StopServiceState.noServiceToday:
        return Colors.grey;
      case StopServiceState.notStarted:
      case StopServiceState.lastBus:
        return Colors.deepOrangeAccent;
      default:
        return Colors.amber;
    }
  }

  Widget _buildArrivalRow(
    int index,
    UpcomingBusRow row,
    String Function(String) tr,
  ) {
    final isPrimary = index == 0;
    final statusColor = row.isPlaceholder
        ? (isDark ? Colors.grey.shade300 : Colors.grey.shade700)
        : (isDark
            ? (isPrimary ? Colors.amber : Colors.amber.shade200)
            : (isPrimary ? Colors.orange.shade800 : Colors.orange.shade600));
    final plateColor = isDark
        ? (isPrimary ? Colors.grey.shade300 : Colors.grey.shade500)
        : (isPrimary ? Colors.grey.shade800 : Colors.grey.shade600);

    final statusFont = easyRead
        ? (isPrimary ? 19.0 : 16.0)
        : (isPrimary ? 15.0 : 13.0);
    final plateFont = easyRead ? 14.0 : 11.5;

    return Padding(
      key: ValueKey('map-stop-arrival-$index'),
      padding: EdgeInsets.only(top: index == 0 ? 0 : (easyRead ? 6 : 4)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Wrap(
              spacing: 6,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  row.status,
                  style: TextStyle(
                    color: statusColor,
                    fontSize: statusFont,
                    fontWeight: isPrimary ? FontWeight.w800 : FontWeight.w600,
                    height: 1.25,
                  ),
                ),
                if (row.atStop)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.deepOrange.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      tr('map_at_stop_badge'),
                      style: TextStyle(
                        color: isDark
                            ? Colors.orangeAccent
                            : Colors.deepOrange.shade700,
                        fontSize: easyRead ? 12 : 10,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (row.plate.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(
              '${tr('bus_plate')}${row.plate}',
              style: TextStyle(
                color: plateColor,
                fontSize: plateFont,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHeadwayRow(
    String Function(String) tr,
    Color subtleColor,
  ) {
    final headway = summary.headway;
    if (headway.status == HeadwayStatus.insufficient) {
      if (!headway.hasMultipleApproaching || !summary.minutesReady) {
        return const SizedBox.shrink();
      }
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(
          tr('map_headway_unavailable'),
          key: const ValueKey('map-headway-info'),
          style: TextStyle(
            color: subtleColor,
            fontSize: easyRead ? 13 : 11,
          ),
        ),
      );
    }

    final gap = headway.gapMinutes ?? 0;
    final IconData icon;
    final Color accent;
    final String text;
    switch (headway.status) {
      case HeadwayStatus.bunching:
        icon = Icons.compress;
        accent = isDark ? Colors.lightBlueAccent : Colors.blue.shade700;
        text = tr('map_headway_bunching').replaceAll('@mins', '$gap');
        break;
      case HeadwayStatus.largeGap:
        icon = Icons.hourglass_bottom;
        accent = isDark ? Colors.orangeAccent : Colors.deepOrange.shade700;
        text = tr('map_headway_large_gap').replaceAll('@mins', '$gap');
        break;
      case HeadwayStatus.normal:
        icon = Icons.schedule;
        accent = subtleColor;
        text = tr('map_headway_normal').replaceAll('@mins', '$gap');
        break;
      case HeadwayStatus.insufficient:
        return const SizedBox.shrink();
    }

    final isHighlighted = headway.status != HeadwayStatus.normal;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        key: const ValueKey('map-headway-info'),
        padding: EdgeInsets.symmetric(
          horizontal: isHighlighted ? 8 : 0,
          vertical: isHighlighted ? 3 : 0,
        ),
        decoration: isHighlighted
            ? BoxDecoration(
                color: accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
              )
            : null,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: easyRead ? 15 : 13, color: accent),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                text,
                style: TextStyle(
                  color: accent,
                  fontSize: easyRead ? 13 : 11.5,
                  fontWeight:
                      isHighlighted ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFreshnessRow(
    String Function(String) tr,
    Color subtleColor,
  ) {
    final age = busCtrl.etaAgeSeconds;
    final failed = busCtrl.lastEtaFetchFailed;
    final stale = busCtrl.isEtaStale;

    final Color color;
    final IconData icon;
    final String message;

    if (failed) {
      color = Colors.redAccent;
      icon = Icons.cloud_off;
      message = age != null
          ? tr('map_refresh_failed_stale').replaceAll('@secs', '$age')
          : tr('map_refresh_failed');
    } else if (stale && age != null) {
      color = isDark ? Colors.orangeAccent : Colors.orange.shade800;
      icon = Icons.warning_amber_rounded;
      message = tr('map_data_stale').replaceAll('@secs', '$age');
    } else if (age != null) {
      color = subtleColor;
      icon = Icons.update;
      message =
          '${tr('map_updated_ago').replaceAll('@secs', '$age')} · ${tr('map_next_refresh').replaceAll('@secs', '${busCtrl.countdownSeconds}')}';
    } else {
      color = subtleColor;
      icon = Icons.update;
      message = tr('map_next_refresh')
          .replaceAll('@secs', '${busCtrl.countdownSeconds}');
    }

    return Row(
      key: const ValueKey('map-stop-freshness'),
      children: [
        Icon(icon, size: easyRead ? 15 : 12.5, color: color),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            message,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: color,
              fontSize: easyRead ? 13 : 11,
              fontWeight: (failed || stale) ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
        if (failed || stale)
          InkWell(
            onTap: onRefresh,
            borderRadius: BorderRadius.circular(6),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Text(
                tr('map_retry'),
                style: TextStyle(
                  color: Colors.amber.shade700,
                  fontSize: easyRead ? 13 : 11,
                  fontWeight: FontWeight.w800,
                  decoration: TextDecoration.underline,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildQuickActions({
    required String Function(String) tr,
    required bool hasBoarding,
    required bool hasAlighting,
    required bool isFavorite,
  }) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          _ActionChip(
            key: const ValueKey('map-action-boarding'),
            icon: hasBoarding
                ? Icons.notifications_active
                : Icons.directions_bus,
            label: hasBoarding
                ? tr('cancel_boarding_alarm')
                : tr('boarding_alarm'),
            active: hasBoarding,
            activeColor: Colors.amber,
            isDark: isDark,
            easyRead: easyRead,
            onTap: onToggleBoarding,
          ),
          const SizedBox(width: 6),
          _ActionChip(
            key: const ValueKey('map-action-alighting'),
            icon: hasAlighting
                ? Icons.notifications_active
                : Icons.pin_drop_outlined,
            label: hasAlighting
                ? tr('cancel_alighting_alarm')
                : tr('alighting_alarm'),
            active: hasAlighting,
            activeColor: Colors.blueAccent,
            isDark: isDark,
            easyRead: easyRead,
            onTap: onToggleAlighting,
          ),
          const SizedBox(width: 6),
          _ActionChip(
            key: const ValueKey('map-action-favorite'),
            icon: isFavorite ? Icons.star : Icons.star_border,
            label: tr('favorite'),
            active: isFavorite,
            activeColor: Colors.amber,
            isDark: isDark,
            easyRead: easyRead,
            onTap: onToggleFavorite,
          ),
          if (FeatureFlags.showTimetable) ...[
            const SizedBox(width: 6),
            _ActionChip(
              key: const ValueKey('map-action-timetable'),
              icon: Icons.schedule,
              label: tr('timetable'),
              active: false,
              activeColor: Colors.amber,
              isDark: isDark,
              easyRead: easyRead,
              onTap: onOpenTimetable,
            ),
          ],
        ],
      ),
    );
  }
}

class _ActionChip extends StatelessWidget {
  const _ActionChip({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.activeColor,
    required this.isDark,
    required this.easyRead,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final Color activeColor;
  final bool isDark;
  final bool easyRead;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final fg = active
        ? activeColor
        : (isDark ? Colors.white.withValues(alpha: 0.9) : Colors.black87);
    final bg = active
        ? activeColor.withValues(alpha: isDark ? 0.2 : 0.14)
        : (isDark
            ? Colors.white.withValues(alpha: 0.08)
            : Colors.black.withValues(alpha: 0.05));
    final border = active
        ? activeColor.withValues(alpha: 0.65)
        : (isDark ? Colors.white24 : Colors.black12);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          constraints: BoxConstraints(minHeight: easyRead ? 44 : 32),
          padding: EdgeInsets.symmetric(
            horizontal: easyRead ? 12 : 9,
            vertical: easyRead ? 8 : 5,
          ),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: easyRead ? 19 : 15, color: fg),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  color: fg,
                  fontSize: easyRead ? 14 : 11.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
