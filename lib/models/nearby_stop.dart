/// Route passing a stop (used by Transfer Routes in [MapStopInfoCard] and Nearby Stops sheet).
class TransferRouteInfo {
  final String route;
  final int dir;
  final int seq;
  final String direction;
  final bool samePole;
  final int? etaMinutes;
  final String? status;
  final bool etaCached;
  final String? scheduleHeadway;

  const TransferRouteInfo({
    required this.route,
    required this.dir,
    required this.seq,
    this.direction = '',
    this.samePole = true,
    this.etaMinutes,
    this.status,
    this.etaCached = false,
    this.scheduleHeadway,
  });

  factory TransferRouteInfo.fromJson(Map<String, dynamic> json) {
    final rawDir = json['dir'];
    final dirInt = rawDir is int
        ? rawDir
        : int.tryParse(rawDir?.toString() ?? '0') ?? 0;
    final rawSeq = json['seq'];
    final seqInt = rawSeq is int
        ? rawSeq
        : int.tryParse(rawSeq?.toString() ?? '1') ?? 1;
    final rawEta = json['etaMinutes'];
    final etaInt = rawEta is num
        ? rawEta.round()
        : (rawEta != null ? int.tryParse(rawEta.toString()) : null);
    final rawHw = json['scheduleHeadway']?.toString().trim();
    return TransferRouteInfo(
      route: (json['route'] ?? '').toString().trim().toUpperCase(),
      dir: dirInt,
      seq: seqInt,
      direction: (json['direction'] ?? '').toString(),
      samePole: json['samePole'] != false,
      etaMinutes: etaInt,
      status: json['status']?.toString(),
      etaCached: json['etaCached'] == true,
      scheduleHeadway: (rawHw != null && rawHw.isNotEmpty) ? rawHw : null,
    );
  }
}

/// Bus stop returned by `/api/stops/nearby` with distance and passing routes.
class NearbyStopInfo {
  final String code;
  final String baseCode;
  final String name;
  final String nameZh;
  final String nameZhHans;
  final String namePt;
  final String nameEn;
  final double lat;
  final double lng;
  final int distance;
  final List<TransferRouteInfo> routes;

  const NearbyStopInfo({
    required this.code,
    required this.baseCode,
    required this.name,
    required this.nameZh,
    required this.nameZhHans,
    required this.namePt,
    required this.nameEn,
    required this.lat,
    required this.lng,
    required this.distance,
    required this.routes,
  });

  String getLocalizedName(String langCode) {
    switch (langCode) {
      case 'zhHans':
        return nameZhHans.isNotEmpty ? nameZhHans : nameZh;
      case 'pt':
        return namePt.isNotEmpty ? namePt : nameZh;
      case 'en':
        return nameEn.isNotEmpty ? nameEn : (namePt.isNotEmpty ? namePt : nameZh);
      default:
        return nameZh.isNotEmpty ? nameZh : name;
    }
  }

  factory NearbyStopInfo.fromJson(Map<String, dynamic> json) {
    final rawRoutes = (json['routes'] as List?) ?? const [];
    return NearbyStopInfo(
      code: (json['code'] ?? '').toString().trim().toUpperCase(),
      baseCode: (json['baseCode'] ?? json['code'] ?? '').toString().trim().toUpperCase(),
      name: (json['name'] ?? json['nameZh'] ?? json['code'] ?? '').toString(),
      nameZh: (json['nameZh'] ?? json['name'] ?? json['code'] ?? '').toString(),
      nameZhHans: (json['nameZhHans'] ?? json['nameZh'] ?? json['name'] ?? '').toString(),
      namePt: (json['namePt'] ?? json['nameZh'] ?? json['name'] ?? '').toString(),
      nameEn: (json['nameEn'] ?? json['namePt'] ?? json['nameZh'] ?? '').toString(),
      lat: (json['lat'] as num?)?.toDouble() ?? 0.0,
      lng: (json['lng'] as num?)?.toDouble() ?? 0.0,
      distance: (json['distance'] as num?)?.round() ?? 0,
      routes: rawRoutes
          .whereType<Map<String, dynamic>>()
          .map(TransferRouteInfo.fromJson)
          .where((r) => r.route.isNotEmpty)
          .toList(growable: false),
    );
  }
}
