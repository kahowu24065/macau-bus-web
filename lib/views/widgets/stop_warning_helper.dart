import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../controllers/bus_controller.dart';
import '../../controllers/language_controller.dart';
import '../../models/bus_stop.dart';
import '../../services/bus_api_service.dart';
import '../../utils/easy_read_access.dart';
import '../screens/easy_read_more_screen.dart';

/// Validates that [raw] is a real external HTTP(S) URL rather than an internal
/// sentinel such as `'internal_api_call'`.
Uri? parseExternalAlertUrl(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  if (trimmed == 'internal_api_call' || trimmed.startsWith('internal')) {
    return null;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  final scheme = uri.scheme.toLowerCase();
  if ((scheme != 'http' && scheme != 'https') || uri.host.isEmpty) {
    return null;
  }
  return uri;
}

/// Shared stop-warning presentation used by both [BusRouteScreen] and [MapScreen].
class StopWarningHelper {
  static Future<void> openStopWarning(
    BuildContext context, {
    required BusStop stop,
    required BusController busCtrl,
    required Map<String, dynamic> cache,
  }) async {
    final langCtrl = context.read<LanguageController>();
    final easyRead = EasyReadAccess.enabled(context, listen: false);
    if (easyRead) {
      final stopName = stop.getLocalizedName(langCtrl.currentLanguage);
      if (!context.mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => StopDetourDetailPage(
            stopCode: stop.code,
            stopName: stopName,
          ),
        ),
      );
      return;
    }

    final externalUri = parseExternalAlertUrl(stop.alertUrl);
    if (externalUri != null && await canLaunchUrl(externalUri)) {
      await launchUrl(externalUri, mode: LaunchMode.externalApplication);
      return;
    }

    if (!context.mounted) return;

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final stopCode = stop.code.trim().toUpperCase();
    final localizedStopName = stop.getLocalizedName(langCtrl.currentLanguage);
    final cacheKey =
        '${busCtrl.currentRoute}_${stopCode}_${langCtrl.currentLanguage}';

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) =>
          const Center(child: CircularProgressIndicator(color: Colors.amber)),
    );

    Map<String, dynamic>? info;
    try {
      if (cache.containsKey(cacheKey)) {
        info = cache[cacheKey] as Map<String, dynamic>?;
      } else {
        info = await BusApiService.fetchStopDetour(
          route: busCtrl.currentRoute,
          stationCode: stopCode,
          lang: langCtrl.currentLanguage,
        );
        if (info != null) {
          cache[cacheKey] = info;
        }
      }
    } catch (e) {
      debugPrint('獲取車站官方通告失敗: $e');
    }

    if (context.mounted) {
      Navigator.of(context).pop();
    }
    if (!context.mounted) return;

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: isDark ? const Color(0xFF2A2A2A) : Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(
              info != null
                  ? Icons.warning_amber_rounded
                  : Icons.warning_rounded,
              color: info != null ? Colors.redAccent : Colors.amber,
              size: 28,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                info != null
                    ? (info['title']?.toString() ?? langCtrl.tr('route_notice'))
                    : langCtrl.tr('service_warning'),
                style: TextStyle(
                  color: isDark ? Colors.white : Colors.black,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: info != null
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      info['time']?.toString() ?? '',
                      style: TextStyle(
                        color: isDark ? Colors.white70 : Colors.black87,
                        fontSize: 14,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (info['suspendStops'] is List &&
                        (info['suspendStops'] as List).isNotEmpty) ...[
                      Text(
                        langCtrl.tr('suspended_stops'),
                        style: const TextStyle(
                          color: Colors.redAccent,
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                      ...((info['suspendStops'] as List).map(
                        (s) => Text(
                          '• $s',
                          style: TextStyle(
                            color: isDark ? Colors.white70 : Colors.black87,
                            fontSize: 13,
                          ),
                        ),
                      )),
                      const SizedBox(height: 8),
                    ],
                    if (info['alternativeStops'] is List &&
                        (info['alternativeStops'] as List).isNotEmpty) ...[
                      Text(
                        langCtrl.tr('temp_alt_stops'),
                        style: const TextStyle(
                          color: Colors.greenAccent,
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                      ...((info['alternativeStops'] as List).map(
                        (s) => Text(
                          '• $s',
                          style: TextStyle(
                            color: isDark ? Colors.white70 : Colors.black87,
                            fontSize: 13,
                          ),
                        ),
                      )),
                      const SizedBox(height: 8),
                    ],
                    if (info['provider'] != null &&
                        info['provider'].toString().isNotEmpty) ...[
                      const Divider(color: Colors.grey),
                      Text(
                        info['provider'].toString(),
                        style: const TextStyle(color: Colors.grey, fontSize: 12),
                      ),
                    ],
                  ],
                )
              : Text(
                  langCtrl
                      .tr('stop_warning_body')
                      .replaceAll('@stop', localizedStopName),
                  style: TextStyle(
                    color: isDark ? Colors.white70 : Colors.black87,
                    fontSize: 15,
                    height: 1.4,
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(
              langCtrl.tr('btn_close'),
              style: const TextStyle(
                color: Colors.amber,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
