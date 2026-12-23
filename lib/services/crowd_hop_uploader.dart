import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../config/api_config.dart';
import 'crowd_ride_detector.dart';

/// Fail-silent uploader for anonymized bus hop travel times (`POST /api/crowd-hop`).
/// Sends ZERO raw GPS coordinates, ZERO device IDs, and ZERO user identifiers.
class CrowdHopUploader {
  final http.Client _client;
  final Uri _endpoint;

  CrowdHopUploader({
    http.Client? client,
    Uri? endpoint,
  })  : _client = client ?? http.Client(),
        _endpoint = endpoint ?? Uri.parse('${ApiConfig.api}/crowd-hop');

  Future<bool> uploadHop(CrowdHopSample sample) async {
    try {
      final response = await _client
          .post(
            _endpoint,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode(sample.toPayloadJson()),
          )
          .timeout(const Duration(seconds: 5));
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('crowd-hop upload skipped: $e');
      return false;
    }
  }
}
