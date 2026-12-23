import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';

import '../../controllers/bus_controller.dart';
import '../../controllers/crowd_eta_controller.dart';
import '../../controllers/language_controller.dart';
import '../../controllers/location_controller.dart';
import '../../models/bus_stop.dart';
import '../../services/alighting_location_service.dart';
import '../../utils/alighting_location.dart';
import '../../utils/boarding_alert_schedule.dart';
import '../../utils/easy_read_access.dart';
import 'route_liquid_glass_nav.dart';

/// Shared boarding and alighting reminder flows for [BusRouteScreen] and [MapScreen].
class StopAlarmHelper {
  static Future<void> explainAlightingAlways(
    BuildContext context,
    LanguageController langCtrl,
    bool isDark,
  ) {
    return showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: isDark ? const Color(0xFF2A2A2A) : Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(
          langCtrl.tr('alighting_always_title'),
          style: TextStyle(
            color: isDark ? Colors.white : Colors.black,
            fontSize: 18,
            fontWeight: FontWeight.bold,
          ),
        ),
        content: Text(
          langCtrl.tr('alighting_always_desc'),
          style: TextStyle(
            color: isDark ? Colors.white70 : Colors.black87,
            fontSize: 15,
            height: 1.4,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: Text(
              langCtrl.tr('cancel'),
              style: const TextStyle(color: Colors.grey, fontSize: 16),
            ),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogCtx);
              Geolocator.openAppSettings();
            },
            child: Text(
              langCtrl.tr('open_settings'),
              style: const TextStyle(
                color: Colors.blueAccent,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  static Future<void> toggleBoardingAlarm(
    BuildContext hostContext, {
    required BusStop stop,
    required BusController busCtrl,
    required LanguageController langCtrl,
    VoidCallback? onCloseSheet,
  }) async {
    final hasBoarding = busCtrl.boardingStopSeq == stop.seq;
    if (hasBoarding) {
      await busCtrl.setBoardingStop(null);
      onCloseSheet?.call();
      return;
    }
    final outcome = await busCtrl.setBoardingStop(stop.seq);
    onCloseSheet?.call();
    if (!hostContext.mounted) return;
    final messageKey = outcome.messageKey;
    if (messageKey != null) {
      final detail = outcome.detail;
      final label = detail == null || detail.isEmpty
          ? langCtrl.tr(messageKey)
          : '${langCtrl.tr(messageKey)} ($detail)';
      ScaffoldMessenger.of(hostContext).showSnackBar(
        RouteLiquidGlassNavStyle.snackBar(
          context: hostContext,
          content: Text(label),
          backgroundColor: Colors.redAccent,
          duration: const Duration(seconds: 4),
        ),
      );
    } else if (outcome.started && outcome.minutes != null) {
      ScaffoldMessenger.of(hostContext).showSnackBar(
        RouteLiquidGlassNavStyle.snackBar(
          context: hostContext,
          content: Text(
            boardingTrackedAwayBody(
              langCtrl.currentLanguage,
              outcome.minutes!,
            ),
          ),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  static Future<void> toggleAlightingAlarm(
    BuildContext hostContext, {
    required BusStop stop,
    required BusController busCtrl,
    required LocationController locCtrl,
    required LanguageController langCtrl,
    required bool isDark,
    BuildContext? dialogContext,
    VoidCallback? onCloseSheet,
  }) async {
    final hasAlighting = busCtrl.alightingStopSeq == stop.seq;
    if (hasAlighting) {
      busCtrl.setAlightingStop(null);
      onCloseSheet?.call();
      return;
    }

    final promptCtx = dialogContext ?? hostContext;
    if (!locCtrl.isFollowingUser) {
      final bool? openGps = await showDialog<bool>(
        context: promptCtx,
        builder: (dialogCtx) => AlertDialog(
          backgroundColor: isDark ? const Color(0xFF2A2A2A) : Colors.white,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Row(
            children: [
              const Icon(Icons.location_off,
                  color: Colors.redAccent, size: 24),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  langCtrl.tr('need_gps'),
                  style: TextStyle(
                    color: isDark ? Colors.white : Colors.black,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: Text(
            langCtrl.tr('need_gps_desc'),
            style: TextStyle(
              color: isDark ? Colors.white70 : Colors.black87,
              fontSize: 15,
              height: 1.4,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, false),
              child: Text(
                langCtrl.tr('cancel'),
                style: const TextStyle(color: Colors.grey, fontSize: 16),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, true),
              child: Text(
                langCtrl.tr('open'),
                style: const TextStyle(
                  color: Colors.blueAccent,
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      );
      if (openGps != true || !promptCtx.mounted) return;
    }

    final decision =
        await AlightingLocationService.requestForAlightingReminder();
    if (!promptCtx.mounted) return;
    final action = decision.action;
    if (action == AlightingPermissionAction.denied) {
      onCloseSheet?.call();
      if (hostContext.mounted) {
        ScaffoldMessenger.of(hostContext).showSnackBar(
          RouteLiquidGlassNavStyle.snackBar(
            context: hostContext,
            content: Text(langCtrl.tr('gps_failed')),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
      return;
    }
    if (action == AlightingPermissionAction.settingsOnly) {
      onCloseSheet?.call();
      if (hostContext.mounted) {
        await explainAlightingAlways(hostContext, langCtrl, isDark);
      }
      return;
    }

    CrowdEtaController? crowdCtrl;
    try {
      crowdCtrl = hostContext.read<CrowdEtaController>();
    } catch (_) {
      crowdCtrl = null;
    }

    busCtrl.setAlightingStop(stop.seq);
    try {
      await locCtrl.trackForAlighting(
        (loc) {
          final fired = busCtrl.checkAlightingAlarm(loc);
          if (fired) {
            crowdCtrl?.onAlightingAlarmFired();
          }
        },
        background: action == AlightingPermissionAction.ready,
      );
    } catch (_) {
      busCtrl.setAlightingStop(null);
      onCloseSheet?.call();
      if (hostContext.mounted) {
        ScaffoldMessenger.of(hostContext).showSnackBar(
          RouteLiquidGlassNavStyle.snackBar(
            context: hostContext,
            content: Text(langCtrl.tr('gps_failed')),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
      return;
    }
    if (!promptCtx.mounted) return;
    onCloseSheet?.call();
    if (!hostContext.mounted) return;
    if (action == AlightingPermissionAction.foregroundAndSettings) {
      await explainAlightingAlways(hostContext, langCtrl, isDark);
      return;
    }
    if (!EasyReadAccess.enabled(hostContext, listen: false)) {
      ScaffoldMessenger.of(hostContext).showSnackBar(
        RouteLiquidGlassNavStyle.snackBar(
          context: hostContext,
          content: Text(langCtrl.tr('gps_opened')),
          backgroundColor: Colors.green,
        ),
      );
    }
  }

  static void showAlarmBottomSheet(
    BuildContext context, {
    required BusStop stop,
    required BusController busCtrl,
    required LocationController locCtrl,
    required bool isDark,
  }) {
    final hostContext = context;
    final langCtrl = context.read<LanguageController>();
    final localizedName = stop.getLocalizedName(langCtrl.currentLanguage);

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (BuildContext sheetContext, StateSetter setModalState) {
            final hasBoarding = busCtrl.boardingStopSeq == stop.seq;
            final hasAlighting = busCtrl.alightingStopSeq == stop.seq;
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey[600],
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    langCtrl.tr('set_alarm'),
                    style: const TextStyle(
                      color: Colors.amber,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '${stop.seq}. $localizedName (${stop.code})',
                    style: TextStyle(
                      color: isDark ? Colors.white : Colors.black,
                      fontSize: 16,
                    ),
                  ),
                  const SizedBox(height: 24),
                  ListTile(
                    leading: CircleAvatar(
                      backgroundColor: Colors.amber.withValues(alpha: 0.2),
                      child:
                          const Icon(Icons.directions_bus, color: Colors.amber),
                    ),
                    title: Text(
                      hasBoarding
                          ? langCtrl.tr('cancel_boarding_alarm')
                          : langCtrl.tr('boarding_alarm'),
                      style: TextStyle(
                        color: isDark ? Colors.white : Colors.black,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    subtitle: Text(
                      langCtrl.tr('boarding_alarm_desc'),
                      style: const TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                    trailing: Icon(
                      hasBoarding ? Icons.check_circle : Icons.chevron_right,
                      color: hasBoarding ? Colors.amber : Colors.grey,
                    ),
                    onTap: () => toggleBoardingAlarm(
                      hostContext,
                      stop: stop,
                      busCtrl: busCtrl,
                      langCtrl: langCtrl,
                      onCloseSheet: () {
                        if (sheetContext.mounted) Navigator.pop(sheetContext);
                      },
                    ),
                  ),
                  Divider(
                    height: 1,
                    color: isDark ? Colors.white10 : Colors.black12,
                  ),
                  ListTile(
                    leading: CircleAvatar(
                      backgroundColor: Colors.blueAccent.withValues(alpha: 0.2),
                      child: const Icon(Icons.location_on,
                          color: Colors.blueAccent),
                    ),
                    title: Text(
                      hasAlighting
                          ? langCtrl.tr('cancel_alighting_alarm')
                          : langCtrl.tr('alighting_alarm'),
                      style: TextStyle(
                        color: isDark ? Colors.white : Colors.black,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    subtitle: Text(
                      langCtrl.tr('alighting_alarm_desc'),
                      style: const TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                    trailing: Icon(
                      hasAlighting ? Icons.check_circle : Icons.chevron_right,
                      color: hasAlighting ? Colors.blueAccent : Colors.grey,
                    ),
                    onTap: () => toggleAlightingAlarm(
                      hostContext,
                      stop: stop,
                      busCtrl: busCtrl,
                      locCtrl: locCtrl,
                      langCtrl: langCtrl,
                      isDark: isDark,
                      dialogContext: sheetContext,
                      onCloseSheet: () {
                        if (sheetContext.mounted) Navigator.pop(sheetContext);
                      },
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
              ),
            );
          },
        );
      },
    );
  }
}
