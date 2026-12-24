import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/bus_stop.dart';
import '../models/bus.dart';
import '../services/bus_api_service.dart';
import '../services/open_data_config.dart';
import '../constants/app_translations.dart';
import '../constants/feature_flags.dart';
import '../services/gpx_service.dart';
import '../services/notification_service.dart';
import '../services/background_tracker_service.dart';
import '../services/boarding_reminder_client.dart';
import '../services/live_activity_bridge.dart';
import '../utils/boarding_alert_schedule.dart';
import '../utils/boarding_bus_choice.dart';
import '../utils/bus_eta_estimate.dart';
import '../utils/map_segment_reference.dart';
import '../data/local_route_catalog.dart';


class BusController extends ChangeNotifier {
  String currentRoute = '';
  int currentDirection = 0; 
  String outboundTerminal = '去程';
  String inboundTerminal = '回程';

  List<BusStop> stopsList = [];
  List<Bus> allBusesList = [];
  Map<String, dynamic>? etaData;
  dynamic timetableDetails;
  
  bool isLoadingStops = false;
  bool isLoadingETA = false;
  String? errorMessage;

  int? selectedStopSeq;
  int? boardingStopSeq;
  int? alightingStopSeq;

  String? pendingAlarmTitle;
  String? pendingAlarmBody;

  /// Seconds between automatic `/bus-eta` polls while a route stays open.
  /// The server reuses one transport-bureau snapshot for about this long,
  /// so auto-refresh should not ask more often than that. A manual refresh
  /// still calls [fetchBusETA] immediately.
  static const int etaAutoRefreshSeconds = 10;

  /// Age in seconds after which ETA/bus positions are marked potentially stale.
  static const int etaStaleThresholdSeconds = 25;

  int countdownSeconds = etaAutoRefreshSeconds;
  Timer? _autoRefreshTimer;
  bool _etaInFlight = false;
  int _etaRequestId = 0;
  /// Generation for [fetchStops]. A later route/direction load ignores older
  /// in-flight stop responses so they cannot replace the current trip.
  int _stopsRequestId = 0;
  /// Generation for [fetchGPXRoute]. Bumped when stops reload and when a new
  /// shape fetch starts, so a previous route's polyline cannot be drawn.
  int _gpxRequestId = 0;
  String _etaShownRoute = '';
  int _etaShownDir = -1;
  /// Stop seq that [etaData] and each bus's etaMinutes were fetched for.
  /// Null after a stop switch, until the matching /bus-eta is applied.
  int? _etaShownStopSeq;
  /// Set on a stop switch so unbound data is not treated as the new stop's
  /// minutes. Cleared only when that stop's fetch is applied.
  bool _etaMinutesStale = false;

  /// Timestamp of the last successful `/bus-eta` response for the active route/direction.
  DateTime? lastEtaUpdatedAt;

  /// True when the latest `/bus-eta` attempt failed (previous bus positions stay visible).
  bool lastEtaFetchFailed = false;

  /// Clock hook for deterministic freshness testing.
  DateTime Function() nowProvider = DateTime.now;

  bool get isEtaInFlight => _etaInFlight;

  int? get etaAgeSeconds {
    final updatedAt = lastEtaUpdatedAt;
    if (updatedAt == null) return null;
    final secs = nowProvider().difference(updatedAt).inSeconds;
    return secs < 0 ? 0 : secs;
  }

  bool get isEtaStale {
    if (lastEtaFetchFailed) return true;
    final age = etaAgeSeconds;
    return age != null && age >= etaStaleThresholdSeconds;
  }

  List<String> allRoutesWithDir = [];
  /// Festival / special-service routes (節日特別班次), from the server's
  /// specialRoutes (bundled list until the first successful fetch).
  List<String> specialRoutes = List<String>.from(LocalRouteCatalog.special);
  bool isLoadingAllRoutes = false;

  List<LatLng> gpxRoutePoints = [];
  List<List<LatLng>> gpxRouteLines = [];
  List<LatLng> cachedEstimatedCoords = [];
  final Set<int> _stopsMissingOfficialCoords = {};
  final Map<String, _BusLegMotion> _legMotion = {};
  final Map<String, double> _segmentMetersCache = {};

  /// 呢個畫面睇到嘅路段行車時間（秒），route|dir|from|to。
  /// 由車實際行完一段，或者由「ETA 就係下一站」嘅比例反推，慢慢更新。
  final Map<String, double> _segmentSeconds = {};

  /// 每架車而家呢段係幾時開始。車離站先算得知起點。
  final Map<String, _LegClock> _legClocks = {};
  List<int>? _stopGpxIndex;

  String _currentRoutesLang = 'zh';
  Future<void>? _allRoutesInFlight;
  String? _allRoutesInFlightLang;
  String? _catalogNetworkLang;
  
  // 🌟 核心變數：儲存當前語言，由 UI 即時更新，供所有 API 請求使用
  String currentLang = 'zh';

  // 🌟 新增：翻譯函數接口，等 UI 將翻譯機傳入嚟
  String Function(String key)? tr;

  List<String> favoriteRoutes = [];
  bool isSimpleMode = false;

  bool isPickingMapStart = false;
  bool isPickingMapEnd = false;
  LatLng? customMapStart;
  LatLng? customMapEnd;

  final Map<String, BoardingPoint> _lastBusFix = {};
  String? _boardingReminderId;
  String? _boardingLicense;
  String? _boardingStopName;
  /// Unix seconds the Live Activity is currently counting toward.
  double? _boardingLiveEndsAt;
  bool _boardingRestorePosted = false;

  /// Skip a Live Activity write when the card's minutes are already this close.
  /// Rewriting endsAt on every poll restarts the system countdown.
  static const int _liveEtaSlackSeconds = 45;

  static const String _reminderIdKey = 'boarding_reminder_id';
  static const String _reminderRouteKey = 'boarding_reminder_route';
  static const String _reminderDirKey = 'boarding_reminder_dir';
  static const String _reminderStopKey = 'boarding_reminder_stop';
  static const String _reminderLicenseKey = 'boarding_reminder_license';
  static const String _reminderLatKey = 'boarding_reminder_lat';
  static const String _reminderLngKey = 'boarding_reminder_lng';
  static const String _reminderNameKey = 'boarding_reminder_stop_name';
  static const String _reminderStartedKey = 'boarding_reminder_started_at';
  static const String _reminderTokenKey = 'boarding_reminder_activity_token';
  static const String _reminderPushStartKey = 'boarding_reminder_push_to_start';
  static const String _reminderStopsKey = 'boarding_reminder_stops';
  static const String _reminderLangKey = 'boarding_reminder_lang';

  static const Duration _stopsDiskTtl = Duration(days: 1);
  static const Duration _gpxDiskTtl = Duration(days: 30);
  static const Duration _routesDiskTtl = Duration(days: 1);

  /// v2: open-data pole codes (`M198/2`). v1 (`cache_stops_...`) may still hold
  /// DSAT-era codes such as bare `M198` and is left unread.
  /// Favourites are route ids (`favorite_routes`), and boarding alarms are
  /// route + direction + stop sequence, so a pole-code change does not drop them.
  static const String _stopsCacheKeyPrefix = 'cache_stops_v2';

  /// v2: bridge decks stay in the polyline. v1 (`cache_route_shape_$route_$dir`)
  /// stored the pre-1.0.27 split, which dropped Lotus Bridge and Ponte Macau.
  /// Those entries are left unread so a 30-day cache cannot redraw the gap.
  static const String _gpxCacheKeyPrefix = 'cache_route_shape_v2';

  bool _isDiskCacheFresh(SharedPreferences prefs, String key, Duration ttl) {
    final ts = prefs.getInt('${key}_ts');
    if (ts == null) return false;
    return DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ts)) < ttl;
  }

  Future<void> _writeDiskCache(SharedPreferences prefs, String key, String value) async {
    await prefs.setString(key, value);
    await prefs.setInt('${key}_ts', DateTime.now().millisecondsSinceEpoch);
  }

  List<BusStop> _stopsFromDiskJson(String cachedData) {
    final List<dynamic> decoded = jsonDecode(cachedData);
    return decoded.map((e) {
      final map = Map<String, dynamic>.from(e as Map);
      map['hasAlert'] = false;
      map.remove('alertUrl');
      map.remove('suspendState');
      return BusStop.fromJson(map);
    }).toList();
  }

  BusController() {
    allRoutesWithDir = List<String>.from(LocalRouteCatalog.zh);
    loadFavorites();
    _restoreTrackingState(); 
    _loadSimpleModePreference();
    OpenDataConfig.instance.addListener(_onOpenDataConfig);
    unawaited(OpenDataConfig.instance.ensureLoaded());
  }

  bool get showLiveArrivals => OpenDataConfig.instance.showLiveArrivals;
  bool get showRouteNotices => OpenDataConfig.instance.showRouteNotices;

  void _onOpenDataConfig() {
    if (!showLiveArrivals && (allBusesList.isNotEmpty || _legMotion.isNotEmpty)) {
      allBusesList = [];
      _legMotion.clear();
      _legClocks.clear();
    }
    notifyListeners();
  }

  Future<void> _loadSimpleModePreference() async {
    final prefs = await SharedPreferences.getInstance();
    isSimpleMode = prefs.getBool('is_simple_mode') ?? false;
    notifyListeners();
  }

  Future<void> _restoreTrackingState() async {
    final prefs = await SharedPreferences.getInstance();
    final savedRoute = prefs.getString(_reminderRouteKey);
    final savedDir = prefs.getInt(_reminderDirKey);
    final savedStopSeq = prefs.getInt(_reminderStopKey);

    if (savedRoute != null && savedRoute == currentRoute && savedDir == currentDirection && savedStopSeq != null) {
      boardingStopSeq = savedStopSeq;
      _boardingReminderId = prefs.getString(_reminderIdKey);
      _boardingLicense = prefs.getString(_reminderLicenseKey);
      _boardingStopName = prefs.getString(_reminderNameKey);
      if (!_boardingRestorePosted && _boardingReminderId != null) {
        _boardingRestorePosted = true;
        unawaited(_repostBoardingReminder());
      }
    } else {
      boardingStopSeq = null;
      _boardingLicense = null;
      _boardingStopName = null;
      _boardingLiveEndsAt = null;
    }
    notifyListeners();
  }

  void setRoute(String route) {
    currentRoute = route.toUpperCase();
    _restoreTrackingState(); 
    notifyListeners();
    
    SharedPreferences.getInstance().then((prefs) {
      if (currentRoute.isNotEmpty) {
        prefs.setString('last_searched_route', currentRoute);
      }
    });
  }

  void toggleDirection() {
    currentDirection = currentDirection == 0 ? 1 : 0;
    _restoreTrackingState(); 
    notifyListeners();
  }

  List<dynamic> _getTodayTimetableItems() {
    if (timetableDetails == null) return [];
    try {
      final now = DateTime.now();
      bool isHoliday = now.weekday == DateTime.sunday;
      bool isSaturday = now.weekday == DateTime.saturday;

      List<dynamic> items = [];
      
      void extractItemsFromSections(List sections) {
        for (var sec in sections) {
          final title = sec['title']?.toString() ?? '';
          bool addThis = false;
          if (title.contains('每日')) {
            addThis = true;
          } else if (isHoliday && (title.contains('假日') || title.contains('日'))) {
            addThis = true;
          } else if (isSaturday && (title.contains('六') || title.contains('假日'))) {
            addThis = true;
          } else if (!isHoliday && !isSaturday && (title.contains('一') || title.contains('工作日'))) {
            addThis = true;
          }
          
          if (addThis && sec['items'] is List) {
            items.addAll(sec['items']);
          }
        }
        if (items.isEmpty && sections.isNotEmpty) {
          final firstSec = sections.first;
          if (firstSec['items'] is List) items.addAll(firstSec['items']);
        }
      }

      if (timetableDetails is List) {
        extractItemsFromSections(timetableDetails as List);
      } else if (timetableDetails is Map) {
        final details = timetableDetails as Map<String, dynamic>;
        final key = (isHoliday || isSaturday) ? 'holiday' : 'weekday';
        if (details[key] is List) {
          items.addAll(details[key]);
        } else if (details['sections'] is List) {
          extractItemsFromSections(details['sections'] as List);
        }
      }
      return items;
    } catch (e) {
      return [];
    }
  }

  int _getServiceState() {
    try {
      List<dynamic> items = _getTodayTimetableItems();
      if (items.isEmpty) return 0; 

      final now = DateTime.now();
      int currentMins = now.hour * 60 + now.minute;

      bool isRunning = false;
      bool hasFutureBlock = false;
      bool hasPastBlock = false;
      bool hasValidTime = false; 

      for (var item in items) {
        final timeStr = item['time']?.toString().trim() ?? '';
        
        if (timeStr.contains('不設服務')) continue; 
        
        hasValidTime = true; 

        final rangeMatch = RegExp(r'(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})').firstMatch(timeStr);
        
        if (rangeMatch != null) {
          int h1 = int.parse(rangeMatch.group(1)!);
          int m1 = int.parse(rangeMatch.group(2)!);
          int h2 = int.parse(rangeMatch.group(3)!);
          int m2 = int.parse(rangeMatch.group(4)!);
          
          int startMins = h1 * 60 + m1;
          int endMins = h2 * 60 + m2;
          
          if (startMins <= endMins) {
            if (currentMins >= startMins && currentMins <= endMins) isRunning = true;
            if (currentMins < startMins) hasFutureBlock = true;
            if (currentMins > endMins) hasPastBlock = true;
          } else {
            // Overnight window (e.g. 22:00-06:00).
            if (currentMins >= startMins || currentMins <= endMins) {
              isRunning = true;
            } else {
              hasPastBlock = true;
              hasFutureBlock = true;
            }
          }
        } else {
          final timeMatches = RegExp(r'(\d{1,2}):(\d{2})').allMatches(timeStr);
          for (var m in timeMatches) {
            int h = int.parse(m.group(1)!);
            int min = int.parse(m.group(2)!);
            int timeMins = h * 60 + min;
            
            if ((currentMins - timeMins).abs() <= 2) isRunning = true;
            if (timeMins > currentMins) hasFutureBlock = true;
            if (timeMins < currentMins) hasPastBlock = true;
          }
        }
      }

      if (!hasValidTime && items.isNotEmpty) return 3;

      if (isRunning) return 0;
      // Midday gap between peaks still has later trips — not "ended" and not "not started".
      if (hasFutureBlock && hasPastBlock) return 0;
      if (hasFutureBlock) return 2;
      return 1; 
    } catch (e) {
      return 0;
    }
  }

  bool get isServiceEnded => _getServiceState() == 1;
  bool get isServiceNotStarted => _getServiceState() == 2;
  bool get isNoServiceToday => _getServiceState() == 3; 

  List<LatLng> get routePoints {
    return stopsList.where((s) => s.lat != 0.0 && s.lng != 0.0).map((s) => LatLng(s.lat, s.lng)).toList();
  }

  @override
  void dispose() {
    OpenDataConfig.instance.removeListener(_onOpenDataConfig);
    _autoRefreshTimer?.cancel();
    super.dispose();
  }

  void clearPendingAlarm() {
    pendingAlarmTitle = null;
    pendingAlarmBody = null;
  }

  void startPickingMapStart() {
    isPickingMapStart = true;
    isPickingMapEnd = false;
    notifyListeners();
  }

  void startPickingMapEnd() {
    isPickingMapStart = false;
    isPickingMapEnd = true;
    notifyListeners();
  }

  void setCustomMapStart(LatLng? point) {
    customMapStart = point;
    isPickingMapStart = false;
    notifyListeners();
  }

  void setCustomMapEnd(LatLng? point) {
    customMapEnd = point;
    isPickingMapEnd = false;
    notifyListeners();
  }

  void cancelMapPicking() {
    isPickingMapStart = false;
    isPickingMapEnd = false;
    notifyListeners();
  }

  void clearCustomMapPoints() {
    customMapStart = null;
    customMapEnd = null;
    notifyListeners();
  }

  Future<void> toggleSimpleMode(bool value) async {
    isSimpleMode = value;
    notifyListeners();
    
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('is_simple_mode', value);
  }

  Future<void> loadFavorites() async {
    final prefs = await SharedPreferences.getInstance();
    favoriteRoutes = prefs.getStringList('favorite_routes') ?? [];
    notifyListeners();
  }

  Future<void> toggleFavorite(String route) async {
    final cleanRoute = route.trim().toUpperCase();
    if (cleanRoute.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    if (favoriteRoutes.contains(cleanRoute)) {
      favoriteRoutes.remove(cleanRoute);
    } else {
      favoriteRoutes.add(cleanRoute);
    }
    await prefs.setStringList('favorite_routes', favoriteRoutes);
    notifyListeners();
  }

  Future<void> fetchAllRoutes({String lang = 'zh'}) async {
    if (allRoutesWithDir.isEmpty || _currentRoutesLang != lang) {
      allRoutesWithDir = List<String>.from(LocalRouteCatalog.forLang(lang));
      _currentRoutesLang = lang;
      isLoadingAllRoutes = false;
      notifyListeners();
    }

    if (_catalogNetworkLang == lang) return;
    if (_allRoutesInFlight != null && _allRoutesInFlightLang == lang) return;

    final prefs = await SharedPreferences.getInstance();
    final cacheKey = 'cache_all_routes_$lang';
    unawaited(_refreshAllRoutes(lang, prefs, cacheKey));
  }

  Future<void> _refreshAllRoutes(
    String lang,
    SharedPreferences prefs,
    String cacheKey,
  ) async {
    if (_allRoutesInFlight != null && _allRoutesInFlightLang == lang) {
      return;
    }

    final future = () async {
      final routes = await BusApiService.fetchAllRoutes(lang: lang);
      if (routes.isNotEmpty) {
        allRoutesWithDir = routes;
        _currentRoutesLang = lang;
        _catalogNetworkLang = lang;
        final special = BusApiService.lastSpecialRoutes;
        if (special != null) specialRoutes = special;
        try {
          if (special != null) await prefs.setStringList('cache_special_routes', special);
          await prefs.setStringList(cacheKey, routes);
          await prefs.setInt('${cacheKey}_ts', DateTime.now().millisecondsSinceEpoch);
        } catch (e) {
          debugPrint('寫入路線清單快取失敗: $e');
        }
        notifyListeners();
      } else {
        final cached = prefs.getStringList(cacheKey);
        if (cached != null &&
            cached.isNotEmpty &&
            _isDiskCacheFresh(prefs, cacheKey, _routesDiskTtl)) {
          allRoutesWithDir = cached;
          specialRoutes = prefs.getStringList('cache_special_routes') ?? specialRoutes;
          _currentRoutesLang = lang;
          notifyListeners();
        }
      }
      isLoadingAllRoutes = false;
    }();
    _allRoutesInFlightLang = lang;
    _allRoutesInFlight = future;
    try {
      await future;
    } finally {
      if (identical(_allRoutesInFlight, future)) {
        _allRoutesInFlight = null;
        _allRoutesInFlightLang = null;
      }
    }
  }
  
  /// True when the on-screen minute counts belong to [selectedStopSeq].
  ///
  /// False right after a stop switch until /bus-eta for that stop returns.
  /// A null [_etaShownStopSeq] with no pending switch means the payload was
  /// supplied for the current selection (including data set before the first fetch).
  bool get etaMinutesForSelectedStop {
    if (_etaMinutesStale || selectedStopSeq == null) return false;
    if (_etaShownStopSeq == null) return true;
    return _etaShownStopSeq == selectedStopSeq;
  }

  void selectStop(int seq) {
    final previous = selectedStopSeq;
    selectedStopSeq = seq;
    // Drop the previous stop's 「約 N 分鐘」 before the next frame so the card
    // cannot show it, and speech cannot read it, while /bus-eta is in flight.
    if (previous != null && previous != seq && _etaShownStopSeq != seq) {
      _invalidateStopScopedEta();
    }
    notifyListeners();
  }

  /// Clears per-stop status and minutes. Bus positions stay for 「尚有 N 站」.
  void _invalidateStopScopedEta() {
    _etaShownStopSeq = null;
    _etaMinutesStale = true;
    if (etaData != null) {
      final copy = Map<String, dynamic>.from(etaData!);
      copy.remove('status');
      copy.remove('etaMinutes');
      etaData = copy;
    }
    if (allBusesList.any((bus) => bus.etaMinutes != null)) {
      allBusesList = [
        for (final bus in allBusesList)
          if (bus.etaMinutes == null)
            bus
          else
            Bus(
              busLicense: bus.busLicense,
              lat: bus.lat,
              lng: bus.lng,
              speed: bus.speed,
              currentStopSeq: bus.currentStopSeq,
              atStop: bus.atStop,
              etaMinutes: null,
            ),
      ];
    }
  }

  /// Arms a reminder for the first bus on the stop card, or clears it.
  ///
  /// The Live Activity counts the same realtime minutes as 「尚有 N 站 (約 M 分鐘)」
  /// for that first row. When a later refresh puts a different bus on the top
  /// line, the reminder follows it. The server's learned-segment estimate is
  /// only the fallback before that ETA is known. Registering does not poll
  /// the transport bureau.
  Future<BoardingReminderOutcome> setBoardingStop(int? seq) async {
    if (seq == null) {
      await _clearBoardingReminder();
      return const BoardingReminderOutcome.cleared();
    }

    final stop = _stopBySeq(seq);
    final onThisStop = selectedStopSeq == seq;
    // Minutes are stop-scoped. Do not arm a Live Activity from another stop's ETA.
    final minutesReady = onThisStop && etaMinutesForSelectedStop;
    final row = firstStopCardEta(
      buses: allBusesList,
      targetSeq: seq,
      etaStatus: minutesReady ? (etaData?['status']?.toString()) : null,
      useMinutes: minutesReady,
    );
    if (row == null || row.license.trim().isEmpty) {
      return const BoardingReminderOutcome.failed('boarding_no_bus');
    }
    final point = _pointForFirstBus(row);
    if (point == null) {
      return const BoardingReminderOutcome.failed('boarding_no_position');
    }

    final previousId = _boardingReminderId ??
        (await SharedPreferences.getInstance()).getString(_reminderIdKey);
    if (previousId != null && previousId.isNotEmpty) {
      await _clearBoardingReminder();
    }

    final stopName = stop == null ? '' : stop.getLocalizedName(currentLang);
    _boardingLicense = row.license;
    _boardingStopName = stopName;
    final liveMinutes = minutesReady ? row.minutes : null;
    final liveEndsAt = liveMinutes == null ? null : _unixEndsAt(liveMinutes);
    final reminderId = 'br-${DateTime.now().microsecondsSinceEpoch}';
    final stopsPayload = [
      for (final item in stopsList) {'seq': item.seq, 'lat': item.lat, 'lng': item.lng},
    ];
    // Register before any Live Activity token. The token stream does not end
    // when the system has nothing to deliver, and waiting for it left the
    // sheet up and never reached this POST.
    final response = await BoardingReminderClient.register({
      'reminderId': reminderId,
      'route': currentRoute,
      'dir': currentDirection,
      'targetSeq': seq,
      'stopName': stopName,
      'busLicense': row.license,
      'lat': point.lat,
      'lng': point.lng,
      'lang': currentLang,
      'stops': stopsPayload,
      'realtimeEndsAt': ? liveEndsAt,
    });
    // A bus already at this stop can look "passed" to the learned-segment
    // estimate. The card still shows it, so the local activity starts as arrived.
    final arrivedOnCard = response.code == 'passed' && liveMinutes != null && liveMinutes <= 0;
    if (!response.ok && !arrivedOnCard) {
      _boardingLicense = null;
      _boardingStopName = null;
      return BoardingReminderOutcome.failed(boardingServerMessageKey(response.code));
    }

    _boardingRestorePosted = true;
    _boardingReminderId = reminderId;
    boardingStopSeq = seq;
    alightingStopSeq = null;
    _listenForActivityToken(reminderId);
    await _saveBoardingReminder(
      reminderId: reminderId,
      seq: seq,
      license: row.license,
      lat: point.lat,
      lng: point.lng,
      stopName: stopName,
      startedAt: response.startedAt,
      activityToken: null,
      pushToStart: null,
      stopsPayload: stopsPayload,
    );
    await _stopLegacyBoardingPoll();
    notifyListeners();
    final minutes = liveMinutes ?? response.minutes ?? 0;
    final text = liveMinutes == null
        ? ((response.text == null || response.text!.isEmpty) ? stopName : response.text!)
        : stopName;
    // endsAt drives the Lock Screen countdown and the local banners. Both are
    // armed here, before any Live Activity push token exists. A realtime ETA
    // for this stop replaces the learned-segment instant.
    final endsAt = liveEndsAt ?? _endsAtFromResponse(response);
    _boardingLiveEndsAt = endsAt;
    // Activity.request itself is fast. The push token is not: it arrives later
    // on [LiveActivityBridge.onActivityToken] and is posted from there.
    final start = await LiveActivityBridge.startActivity(
      route: currentRoute,
      stopName: stopName,
      minutes: minutes,
      text: text,
      endsAt: endsAt,
      etaLabel: _predictedArrivalLabel(currentLang),
      arrivedText: boardingArrivedLabel(currentLang),
      imminentText: boardingImminentLabel(currentLang),
    );
    if (_boardingReminderId != reminderId) {
      await LiveActivityBridge.end();
      return const BoardingReminderOutcome.started();
    }
    final bannerEnds = liveMinutes != null && liveMinutes <= 0 && endsAt != null
        ? endsAt + 1
        : endsAt;
    await _scheduleBoardingBanners(
      lang: currentLang,
      route: currentRoute,
      stopName: stopName,
      endsAt: bannerEnds,
    );
    if (_boardingReminderId != reminderId) {
      await NotificationService.cancelBoardingAlerts();
      return const BoardingReminderOutcome.started();
    }
    final activityToken = start.token;
    if (activityToken != null && activityToken.isNotEmpty) {
      await _postActivityCredentials(reminderId, activityToken: activityToken);
    }
    unawaited(_postPushToStartToken(reminderId));
    if (!start.started && !start.unavailable) {
      debugPrint('Boarding Live Activity did not start: ${start.error}');
      return BoardingReminderOutcome.started(
        messageKey: start.messageKey,
        detail: start.error,
        minutes: minutes,
      );
    }
    return BoardingReminderOutcome.started(minutes: minutes);
  }

  /// Current fix for the first card bus, or the last usable fix for that plate.
  /// A farther bus is not substituted when this one has no position.
  BoardingPoint? _pointForFirstBus(StopCardEta row) {
    if (boardingCoordsUsable(row.lat, row.lng)) {
      return BoardingPoint(row.lat, row.lng);
    }
    final last = _lastBusFix[row.license];
    if (last != null && boardingCoordsUsable(last.lat, last.lng)) return last;
    return null;
  }

  /// Unix seconds, [minutes] from now. Zero minutes is "now", so the activity
  /// can show 已到達 without counting past the arrival.
  double _unixEndsAt(int minutes) {
    final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
    if (minutes <= 0) return now;
    return now + minutes * 60.0;
  }

  String _boardingStopLabel(int seq) {
    final saved = _boardingStopName?.trim() ?? '';
    if (saved.isNotEmpty) return saved;
    return _stopBySeq(seq)?.getLocalizedName(currentLang) ?? '';
  }

  bool _liveEtaDrifted(int minutes, double endsAt) {
    final previous = _boardingLiveEndsAt;
    if (previous == null) return true;
    final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
    if (minutes <= 0) return previous > now + 1;
    return (previous - endsAt).abs() >= _liveEtaSlackSeconds;
  }

  /// Points the Live Activity and the local banners at the first row of the
  /// route card. A new first bus is followed even inside the slack window.
  /// Does not fetch ETA. A missing row keeps the countdown already shown.
  Future<void> _syncBoardingLiveEta({required int? fetchedStopSeq}) async {
    final seq = boardingStopSeq;
    final id = _boardingReminderId;
    if (seq == null || id == null || id.isEmpty) return;
    if (fetchedStopSeq != seq) return;
    final row = firstStopCardEta(
      buses: allBusesList,
      targetSeq: seq,
      etaStatus: etaData?['status']?.toString(),
    );
    if (row == null || row.minutes == null) return;
    final live = row.minutes!;
    final endsAt = _unixEndsAt(live);
    final followed = row.license.trim();
    final switched = followed.isNotEmpty &&
        followed.toUpperCase() != (_boardingLicense ?? '').trim().toUpperCase();
    if (!switched && !_liveEtaDrifted(live, endsAt)) return;
    if (_boardingReminderId != id) return;
    if (switched) {
      _boardingLicense = followed;
      final prefs = await SharedPreferences.getInstance();
      if (_boardingReminderId != id) return;
      await prefs.setString(_reminderLicenseKey, followed);
      final point = _pointForFirstBus(row);
      if (point != null) {
        await prefs.setDouble(_reminderLatKey, point.lat);
        await prefs.setDouble(_reminderLngKey, point.lng);
      }
    }

    final stopName = _boardingStopLabel(seq);
    // Tell the server before the local write. A push that only decays the
    // learned estimate can still arrive from an older host; the local update
    // then puts the card's minutes back.
    await BoardingReminderClient.register({
      'reminderId': id,
      'realtimeEndsAt': endsAt,
    });
    if (_boardingReminderId != id) return;
    // Bus already at the stop: clear Live Activity + banners so the
    // notification shade does not keep 「已到達」 forever.
    if (live <= 0) {
      await _clearBoardingReminder();
      return;
    }
    await LiveActivityBridge.update(
      minutes: live,
      text: stopName,
      endsAt: endsAt,
      etaLabel: _predictedArrivalLabel(currentLang),
      arrivedText: boardingArrivedLabel(currentLang),
      imminentText: boardingImminentLabel(currentLang),
    );
    if (_boardingReminderId != id) return;
    _boardingLiveEndsAt = endsAt;
    await _scheduleBoardingBanners(
      lang: currentLang,
      route: currentRoute,
      stopName: stopName,
      endsAt: endsAt,
    );
  }

  /// Same instant the Live Activity counts down to. Server endsAt wins;
  /// otherwise the delay (or the minute count) is added to now.
  double? _endsAtFromResponse(BoardingReminderResponse response) {
    final minutes = response.minutes ?? 0;
    final delaySeconds = response.endDelaySeconds ?? (minutes > 0 ? minutes * 60 : 0);
    return response.endsAt ??
        (delaySeconds > 0 ? DateTime.now().millisecondsSinceEpoch / 1000.0 + delaySeconds : null);
  }

  Future<void> _scheduleBoardingBanners({
    required String lang,
    required String route,
    required String stopName,
    required double? endsAt,
  }) async {
    final alerts = buildBoardingAlertNotifications(
      lang: lang,
      route: route,
      stopName: stopName,
      endsAt: endsAt,
      now: DateTime.now(),
    );
    if (alerts.isEmpty) {
      await NotificationService.cancelBoardingAlerts();
      return;
    }
    await NotificationService.scheduleBoardingAlerts(alerts);
  }

  /// Lock Screen / Dynamic Island label in front of the countdown.
  String _predictedArrivalLabel(String lang) {
    return AppTranslations.data[lang]?['predicted_arrival_remaining'] ??
        AppTranslations.data['zh']?['predicted_arrival_remaining'] ??
        '預測到站時間尚餘';
  }

  Future<void> _postActivityCredentials(
    String reminderId, {
    String? activityToken,
    String? pushToStart,
  }) async {
    if (_boardingReminderId != reminderId) return;
    final prefs = await SharedPreferences.getInstance();
    if (_boardingReminderId != reminderId) return;
    if (activityToken != null && activityToken.isNotEmpty) {
      await prefs.setString(_reminderTokenKey, activityToken);
    }
    if (pushToStart != null && pushToStart.isNotEmpty) {
      await prefs.setString(_reminderPushStartKey, pushToStart);
    }
    await BoardingReminderClient.register({
      'reminderId': reminderId,
      if (activityToken != null && activityToken.isNotEmpty) 'activityToken': activityToken,
      if (pushToStart != null && pushToStart.isNotEmpty) 'pushToStartToken': pushToStart,
    });
  }

  /// Push-to-start can take a couple of seconds and must not hold the sheet.
  Future<void> _postPushToStartToken(String reminderId) async {
    final pushToStart = await LiveActivityBridge.pushToStartToken();
    if (_boardingReminderId != reminderId) {
      await LiveActivityBridge.end();
      return;
    }
    if (pushToStart == null || pushToStart.isEmpty) return;
    await _postActivityCredentials(reminderId, pushToStart: pushToStart);
  }

  BusStop? _stopBySeq(int seq) {
    for (final stop in stopsList) {
      if (stop.seq == seq) return stop;
    }
    return null;
  }

  void _rememberBusFixes(List<Bus> buses) {
    for (final bus in buses) {
      if (bus.busLicense.isEmpty) continue;
      if (!boardingCoordsUsable(bus.lat, bus.lng)) continue;
      _lastBusFix[bus.busLicense] = BoardingPoint(bus.lat, bus.lng);
    }
  }

  void _listenForActivityToken(String reminderId) {
    LiveActivityBridge.onActivityToken = (token) {
      if (_boardingReminderId != reminderId || token.isEmpty) return;
      unawaited(() async {
        final prefs = await SharedPreferences.getInstance();
        if (_boardingReminderId != reminderId) return;
        await prefs.setString(_reminderTokenKey, token);
        await BoardingReminderClient.register({
          'reminderId': reminderId,
          'activityToken': token,
        });
      }());
    };
  }

  Future<void> _saveBoardingReminder({
    required String reminderId,
    required int seq,
    required String license,
    required double lat,
    required double lng,
    required String stopName,
    required int? startedAt,
    required String? activityToken,
    required String? pushToStart,
    required List<Map<String, dynamic>> stopsPayload,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_reminderIdKey, reminderId);
    await prefs.setString(_reminderRouteKey, currentRoute);
    await prefs.setInt(_reminderDirKey, currentDirection);
    await prefs.setInt(_reminderStopKey, seq);
    await prefs.setString(_reminderLicenseKey, license);
    await prefs.setDouble(_reminderLatKey, lat);
    await prefs.setDouble(_reminderLngKey, lng);
    await prefs.setString(_reminderNameKey, stopName);
    await prefs.setInt(_reminderStartedKey, startedAt ?? DateTime.now().millisecondsSinceEpoch);
    await prefs.setString(_reminderLangKey, currentLang);
    await prefs.setString(_reminderStopsKey, jsonEncode(stopsPayload));
    if (activityToken != null) {
      await prefs.setString(_reminderTokenKey, activityToken);
    } else {
      await prefs.remove(_reminderTokenKey);
    }
    if (pushToStart != null) {
      await prefs.setString(_reminderPushStartKey, pushToStart);
    } else {
      await prefs.remove(_reminderPushStartKey);
    }
  }

  Future<void> _repostBoardingReminder() async {
    final prefs = await SharedPreferences.getInstance();
    final body = _reminderBodyFromPrefs(prefs);
    if (body == null) return;
    _boardingReminderId = body['reminderId'] as String?;
    _listenForActivityToken(_boardingReminderId ?? '');
    final response = await BoardingReminderClient.register(body);
    if (response.code == 'passed' || response.code == 'segment_times_missing') {
      await _clearBoardingReminder();
      return;
    }
    if (!response.ok || _boardingReminderId != body['reminderId']) return;
    if (_boardingLiveEndsAt != null) return;
    await _scheduleBoardingBanners(
      lang: body['lang'] is String ? body['lang'] as String : currentLang,
      route: body['route'] is String ? body['route'] as String : currentRoute,
      stopName: body['stopName'] is String ? body['stopName'] as String : '',
      endsAt: _endsAtFromResponse(response),
    );
  }

  Map<String, dynamic>? _reminderBodyFromPrefs(SharedPreferences prefs) {
    final id = prefs.getString(_reminderIdKey);
    final lat = prefs.getDouble(_reminderLatKey);
    final lng = prefs.getDouble(_reminderLngKey);
    final seq = prefs.getInt(_reminderStopKey);
    if (id == null || lat == null || lng == null || seq == null) return null;
    List<dynamic> stops = const [];
    final rawStops = prefs.getString(_reminderStopsKey);
    if (rawStops != null) {
      try {
        final decoded = jsonDecode(rawStops);
        if (decoded is List) stops = decoded;
      } catch (_) {}
    }
    return {
      'reminderId': id,
      'route': prefs.getString(_reminderRouteKey) ?? currentRoute,
      'dir': prefs.getInt(_reminderDirKey) ?? currentDirection,
      'targetSeq': seq,
      'stopName': prefs.getString(_reminderNameKey) ?? '',
      'busLicense': prefs.getString(_reminderLicenseKey) ?? '',
      'lat': lat,
      'lng': lng,
      'lang': prefs.getString(_reminderLangKey) ?? currentLang,
      'startedAt': prefs.getInt(_reminderStartedKey),
      if ((prefs.getString(_reminderTokenKey) ?? '').isNotEmpty)
        'activityToken': prefs.getString(_reminderTokenKey),
      if ((prefs.getString(_reminderPushStartKey) ?? '').isNotEmpty)
        'pushToStartToken': prefs.getString(_reminderPushStartKey),
      'stops': stops,
    };
  }

  Future<void> _clearBoardingReminder() async {
    final prefs = await SharedPreferences.getInstance();
    final id = _boardingReminderId ?? prefs.getString(_reminderIdKey);
    boardingStopSeq = null;
    _boardingReminderId = null;
    _boardingLicense = null;
    _boardingStopName = null;
    _boardingLiveEndsAt = null;
    LiveActivityBridge.onActivityToken = null;
    await NotificationService.cancelBoardingAlerts();
    await LiveActivityBridge.end();
    if (id != null && id.isNotEmpty) {
      await BoardingReminderClient.cancel(id);
    }
    await prefs.remove(_reminderIdKey);
    await prefs.remove(_reminderRouteKey);
    await prefs.remove(_reminderDirKey);
    await prefs.remove(_reminderStopKey);
    await prefs.remove(_reminderLicenseKey);
    await prefs.remove(_reminderLatKey);
    await prefs.remove(_reminderLngKey);
    await prefs.remove(_reminderNameKey);
    await prefs.remove(_reminderStartedKey);
    await prefs.remove(_reminderTokenKey);
    await prefs.remove(_reminderPushStartKey);
    await prefs.remove(_reminderStopsKey);
    await prefs.remove(_reminderLangKey);
    await _stopLegacyBoardingPoll();
    notifyListeners();
  }

  Future<void> _stopLegacyBoardingPoll() async {
    try {
      await BackgroundTrackerService.stopTracking();
    } catch (e) {
      debugPrint('stop boarding poll: $e');
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('track_route');
      await prefs.remove('track_dir');
      await prefs.remove('track_stop_seq');
    }
  }

  void setAlightingStop(int? seq) {
    alightingStopSeq = seq;
    if (seq != null) boardingStopSeq = null;
    notifyListeners();
  }

  void stopAutoRefresh() {
    _autoRefreshTimer?.cancel();
    _autoRefreshTimer = null;
    notifyListeners();
  }

  void startAutoRefresh() {
    stopAutoRefresh();
    countdownSeconds = etaAutoRefreshSeconds;
    notifyListeners();

    _autoRefreshTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      advanceBusMotion();
      if (_etaInFlight) return;
      if (countdownSeconds > 1) {
        countdownSeconds--;
        notifyListeners();
      } else {
        countdownSeconds = etaAutoRefreshSeconds;
        fetchBusETA(isAutoRefresh: true);
      }
    });
  }

  bool _gpxLoadStillCurrent(int requestId, String route, int dir) {
    return requestId == _gpxRequestId &&
        currentRoute == route &&
        currentDirection == dir;
  }

  List<List<Map<String, double>>> _routeLinesToCacheJson(List<List<LatLng>> lines) {
    return [
      for (final line in lines)
        [
          for (final p in line) {'lat': p.latitude, 'lng': p.longitude},
        ],
    ];
  }

  Future<void> fetchGPXRoute() async {
    if (!FeatureFlags.showRouteTrajectory) {
      if (gpxRoutePoints.isNotEmpty || gpxRouteLines.isNotEmpty || cachedEstimatedCoords.isNotEmpty) {
        gpxRoutePoints = [];
        gpxRouteLines = [];
        cachedEstimatedCoords = [];
        _stopGpxIndex = null;
        notifyListeners();
      }
      return;
    }
    if (currentRoute.isEmpty) return;

    final requestId = ++_gpxRequestId;
    final route = currentRoute;
    final dir = currentDirection;
    final String cacheKey = '${_gpxCacheKeyPrefix}_${route}_$dir';

    final prefs = await SharedPreferences.getInstance();
    if (!_gpxLoadStillCurrent(requestId, route, dir)) return;

    final String? cachedGpx = prefs.getString(cacheKey);
    final bool gpxFresh = cachedGpx != null && _isDiskCacheFresh(prefs, cacheKey, _gpxDiskTtl);

    if (gpxFresh) {
      try {
        _applyRouteLines(GPXService.linesFromCached(jsonDecode(cachedGpx)));
        _updateEstimatedCoords();
        notifyListeners();
      } catch (e) {
        debugPrint('讀取GPX快取失敗: $e');
      }
    }

    final lines = await GPXService.fetchRouteLines(route, dir);
    if (lines.isNotEmpty) {
      try {
        await _writeDiskCache(prefs, cacheKey, jsonEncode(_routeLinesToCacheJson(lines)));
      } catch (e) {
        debugPrint('寫入GPX快取失敗: $e');
      }
      if (!_gpxLoadStillCurrent(requestId, route, dir)) return;
      _applyRouteLines(lines);
      _updateEstimatedCoords();
      notifyListeners();
    } else if (!gpxFresh && cachedGpx != null) {
      if (!_gpxLoadStillCurrent(requestId, route, dir)) return;
      try {
        _applyRouteLines(GPXService.linesFromCached(jsonDecode(cachedGpx)));
        _updateEstimatedCoords();
        notifyListeners();
      } catch (e) {
        debugPrint('讀取過期GPX快取失敗: $e');
      }
    }
  }

  void _applyRouteLines(List<List<LatLng>> lines) {
    final drawable = [
      for (final line in lines)
        if (line.length >= 2) line,
    ];
    gpxRouteLines = drawable;
    if (drawable.isEmpty) {
      gpxRoutePoints = [];
      return;
    }
    gpxRoutePoints = drawable.reduce((a, b) => a.length >= b.length ? a : b);
  }

  void _updateEstimatedCoords() {
    _segmentMetersCache.clear();
    if (gpxRoutePoints.isEmpty || stopsList.isEmpty) {
      cachedEstimatedCoords = [];
      _stopGpxIndex = null;
      return;
    }
    List<LatLng> estimated = [];
    final Distance distanceCalc = const Distance();
    double totalDistance = 0.0;
    List<double> cumulativeDistances = [0.0];
    for (int i = 0; i < gpxRoutePoints.length - 1; i++) {
      double dist = distanceCalc.as(LengthUnit.Meter, gpxRoutePoints[i], gpxRoutePoints[i + 1]);
      totalDistance += dist;
      cumulativeDistances.add(totalDistance);
    }
    int numStops = stopsList.length;
    double segmentLength = totalDistance / (numStops > 1 ? numStops - 1 : 1);
    for (int i = 0; i < numStops; i++) {
      if (i == 0) { estimated.add(gpxRoutePoints.first); continue; }
      if (i == numStops - 1) { estimated.add(gpxRoutePoints.last); continue; }
      double targetDistance = i * segmentLength;
      for (int j = 0; j < cumulativeDistances.length - 1; j++) {
        if (targetDistance >= cumulativeDistances[j] && targetDistance <= cumulativeDistances[j + 1]) {
          double segmentStartDist = cumulativeDistances[j];
          double segmentEndDist = cumulativeDistances[j + 1];
          double ratio = (segmentEndDist - segmentStartDist) == 0 ? 0 : (targetDistance - segmentStartDist) / (segmentEndDist - segmentStartDist);
          LatLng startPt = gpxRoutePoints[j]; LatLng endPt = gpxRoutePoints[j + 1];
          double lat = startPt.latitude + (endPt.latitude - startPt.latitude) * ratio;
          double lng = startPt.longitude + (endPt.longitude - startPt.longitude) * ratio;
          estimated.add(LatLng(lat, lng)); break;
        }
      }
    }
    while (estimated.length < numStops) { estimated.add(gpxRoutePoints.last); }
    cachedEstimatedCoords = estimated;
    _fillMissingStopCoordinates();
    // 暫時關閉：頭尾站唔再 snap 去路線端點
    // _snapTerminalStopsToRouteEnds();
    _rebuildStopGpxIndex();
  }

  /*
  /// 每條線嘅第一站同最後一站固定放喺紫色路線嘅起點同終點。
  /// 暫時關閉：頭尾站唔再 snap 去路線端點
  void _snapTerminalStopsToRouteEnds() {
    if (gpxRoutePoints.length < 2 || stopsList.length < 2) return;
    final start = gpxRoutePoints.first;
    final end = gpxRoutePoints.last;
    final next = List<BusStop>.from(stopsList);
    next[0] = next[0].copyWith(lat: start.latitude, lng: start.longitude);
    next[next.length - 1] = next[next.length - 1].copyWith(lat: end.latitude, lng: end.longitude);
    stopsList = next;
    _segmentMetersCache.clear();
    _rebuildStopGpxIndex();
  }
  */

  /// 每一站都鎖喺上一站之後：1→2→3→4→5…直到最後一站。唔准跳去更後嘅回程。
  void _rebuildStopGpxIndex() {
    _stopGpxIndex = null;
    final points = gpxRoutePoints;
    final stops = stopsList;
    if (points.length < 2 || stops.length < 2) return;
    final last = points.length - 1;
    final indices = List<int>.filled(stops.length, -1);
    indices[0] = 0;
    indices[stops.length - 1] = last;
    var cursor = 0;
    for (int s = 1; s < stops.length - 1; s++) {
      final stop = stops[s];
      if (stop.lat == 0.0 || stop.lng == 0.0) continue;
      final matched = _matchNextGpxIndex(cursor, LatLng(stop.lat, stop.lng));
      if (matched == null || matched <= cursor || matched >= last) continue;
      indices[s] = matched;
      cursor = matched;
    }
    var prev = 0;
    for (int s = 1; s < indices.length; s++) {
      if (indices[s] < 0) continue;
      if (indices[s] <= indices[prev]) {
        indices[s] = -1;
      } else {
        prev = s;
      }
    }
    for (int s = 1; s < indices.length - 1; s++) {
      if (indices[s] >= 0) continue;
      var left = s - 1;
      while (left > 0 && indices[left] < 0) {
        left--;
      }
      var right = s + 1;
      while (right < indices.length - 1 && indices[right] < 0) {
        right++;
      }
      final gap = right - left;
      final raw = indices[left] + ((indices[right] - indices[left]) * (s - left) / gap).round();
      final lo = indices[left] + 1;
      final hi = indices[right];
      indices[s] = hi <= lo ? hi : raw.clamp(lo, hi);
    }
    for (int s = 1; s < indices.length - 1; s++) {
      if (indices[s] <= indices[s - 1]) {
        indices[s] = (indices[s - 1] + 1).clamp(0, last);
      }
      if (indices[s] >= last) indices[s] = last - 1;
    }
    indices[0] = 0;
    indices[indices.length - 1] = last;
    _stopGpxIndex = indices;
  }

  /// 由上一站之後向前行，貼到呢一站就停，唔再睇更後、更貼嘅回程。
  int? _matchNextGpxIndex(int cursor, LatLng target) {
    const nearMeters = 120.0;
    const leaveMeters = 250.0;
    const distanceCalc = Distance();
    var best = double.infinity;
    var bestI = -1;
    var sinceBest = 0.0;
    for (int i = cursor + 1; i < gpxRoutePoints.length - 1; i++) {
      final d = distanceCalc.as(LengthUnit.Meter, gpxRoutePoints[i], target);
      final step = distanceCalc.as(LengthUnit.Meter, gpxRoutePoints[i - 1], gpxRoutePoints[i]);
      if (d < best) {
        best = d;
        bestI = i;
        sinceBest = 0;
      } else {
        sinceBest += step;
        if (best <= nearMeters && sinceBest >= leaveMeters) break;
      }
    }
    if (bestI < 0) return null;
    for (int i = cursor + 1; i <= bestI; i++) {
      final d = distanceCalc.as(LengthUnit.Meter, gpxRoutePoints[i], target);
      if (d <= best + 45) return i;
    }
    return bestI;
  }

  bool _hasOfficialCoords(BusStop stop) {
    return !_stopsMissingOfficialCoords.contains(stop.seq) &&
        stop.lat != 0.0 &&
        stop.lng != 0.0;
  }

  void _rememberMissingOfficialCoords() {
    _stopsMissingOfficialCoords
      ..clear()
      ..addAll(
        stopsList
            .where((s) => s.lat == 0.0 || s.lng == 0.0)
            .map((s) => s.seq),
      );
  }

  /// 官方冇座標嘅站（任何路線）用前後站沿路線補位。
  /// 頭尾站冇鄰站可夾時，改用路線比例位置，車站圓點同架車先會同一點。
  void _fillMissingStopCoordinates() {
    if (stopsList.isEmpty || _stopsMissingOfficialCoords.isEmpty) return;
    final filled = List<BusStop>.from(stopsList);
    bool changed = false;
    for (int i = 0; i < filled.length; i++) {
      if (!_stopsMissingOfficialCoords.contains(filled[i].seq)) continue;
      final pt = _estimateMissingStop(filled, i);
      if (pt == null) continue;
      filled[i] = filled[i].copyWith(lat: pt.latitude, lng: pt.longitude);
      changed = true;
    }
    if (changed) stopsList = filled;
  }

  LatLng? _estimateMissingStop(List<BusStop> filled, int i) {
    int prev = i - 1;
    while (prev >= 0 && !_hasOfficialCoords(filled[prev])) {
      prev--;
    }
    int next = i + 1;
    while (next < filled.length && !_hasOfficialCoords(filled[next])) {
      next++;
    }
    if (prev >= 0 && next < filled.length) {
      final t = (i - prev) / (next - prev);
      return _pointBetweenStops(filled[prev], filled[next], t);
    }
    if (i < cachedEstimatedCoords.length) {
      final estimated = cachedEstimatedCoords[i];
      if (estimated.latitude != 0.0 && estimated.longitude != 0.0) return estimated;
    }
    if (gpxRoutePoints.length >= 2 && filled.length > 1) {
      final t = i / (filled.length - 1);
      final idx = (t * (gpxRoutePoints.length - 1)).round().clamp(0, gpxRoutePoints.length - 1);
      return gpxRoutePoints[idx];
    }
    if (prev >= 0 && filled[prev].lat != 0.0 && filled[prev].lng != 0.0) {
      return LatLng(filled[prev].lat, filled[prev].lng);
    }
    if (next < filled.length && filled[next].lat != 0.0 && filled[next].lng != 0.0) {
      return LatLng(filled[next].lat, filled[next].lng);
    }
    return null;
  }

  LatLng _pointBetweenStops(BusStop a, BusStop b, double t) {
    final from = LatLng(a.lat, a.lng);
    final to = LatLng(b.lat, b.lng);
    final span = _orderedSpan(a, b) ?? _gpxSpan(from, to);
    if (span != null) {
      final along = _alongIndexed(span[0], span[1], t);
      if (along != null) return along;
    }
    return LatLng(
      from.latitude + (to.latitude - from.latitude) * t,
      from.longitude + (to.longitude - from.longitude) * t,
    );
  }

  List<int>? _orderedSpan(BusStop a, BusStop b) {
    final idx = _stopGpxIndex;
    if (idx == null) return null;
    final ia = stopsList.indexWhere((s) => s.seq == a.seq);
    final ib = stopsList.indexWhere((s) => s.seq == b.seq);
    if (ia < 0 || ib < 0 || ia >= idx.length || ib >= idx.length) return null;
    if (idx[ib] <= idx[ia]) return null;
    return [idx[ia], idx[ib]];
  }

  LatLng? _alongIndexed(int iFrom, int iTo, double t) {
    const distanceCalc = Distance();
    double total = 0;
    final segs = <double>[0];
    for (int i = iFrom; i < iTo; i++) {
      total += distanceCalc.as(LengthUnit.Meter, gpxRoutePoints[i], gpxRoutePoints[i + 1]);
      segs.add(total);
    }
    if (total <= 0) return gpxRoutePoints[iFrom];
    final target = total * t.clamp(0.0, 1.0);
    for (int k = 0; k < segs.length - 1; k++) {
      if (target >= segs[k] && target <= segs[k + 1]) {
        final spanLen = segs[k + 1] - segs[k];
        final r = spanLen == 0 ? 0.0 : (target - segs[k]) / spanLen;
        final p0 = gpxRoutePoints[iFrom + k];
        final p1 = gpxRoutePoints[iFrom + k + 1];
        return LatLng(
          p0.latitude + (p1.latitude - p0.latitude) * r,
          p0.longitude + (p1.longitude - p0.longitude) * r,
        );
      }
    }
    return gpxRoutePoints[iTo];
  }

  /// 路線打圈時，去程同回程會好近。揀最貼嘅點會跳去回程，架車就行相反方向。
  /// 起點同終點都用「差不多一樣近、但係沿路線較早」嗰點，而且終點必須喺起點後面。
  List<int>? _gpxSpan(LatLng from, LatLng to) {
    if (gpxRoutePoints.length < 2) return null;
    const distanceCalc = Distance();
    const slackMeters = 45.0;
    var bestFrom = double.infinity;
    final fromDist = List<double>.filled(gpxRoutePoints.length, 0);
    for (int i = 0; i < gpxRoutePoints.length; i++) {
      final d = distanceCalc.as(LengthUnit.Meter, gpxRoutePoints[i], from);
      fromDist[i] = d;
      if (d < bestFrom) bestFrom = d;
    }
    var iFrom = -1;
    for (int i = 0; i < gpxRoutePoints.length; i++) {
      if (fromDist[i] <= bestFrom + slackMeters) {
        iFrom = i;
        break;
      }
    }
    if (iFrom < 0 || iFrom >= gpxRoutePoints.length - 1) return null;
    var bestTo = double.infinity;
    final toDist = List<double>.filled(gpxRoutePoints.length, double.infinity);
    for (int i = iFrom + 1; i < gpxRoutePoints.length; i++) {
      final d = distanceCalc.as(LengthUnit.Meter, gpxRoutePoints[i], to);
      toDist[i] = d;
      if (d < bestTo) bestTo = d;
    }
    var iTo = -1;
    for (int i = iFrom + 1; i < gpxRoutePoints.length; i++) {
      if (toDist[i] <= bestTo + slackMeters) {
        iTo = i;
        break;
      }
    }
    if (iTo <= iFrom) return null;
    return [iFrom, iTo];
  }

  bool _stopsLoadStillCurrent(int requestId, String route, int dir) {
    return requestId == _stopsRequestId &&
        currentRoute == route &&
        currentDirection == dir;
  }

  List<Map<String, dynamic>> _stopsToCacheJson(List<BusStop> stops) {
    return stops.map((e) {
      final map = e.toJson();
      map['hasAlert'] = false;
      map.remove('alertUrl');
      return map;
    }).toList();
  }

  Future<void> fetchStops({bool keepNavigation = false}) async {
    if (currentRoute.isEmpty) return;
    final requestId = ++_stopsRequestId;
    // Drop any in-flight shape for the previous trip before this load clears
    // the purple line. The matching [fetchGPXRoute] bumps the id again.
    _gpxRequestId++;
    final route = currentRoute;
    final dir = currentDirection;
    // 🌟 採用記憶體中嘅 currentLang 確保同步精準
    final lang = currentLang;
    stopAutoRefresh();
    _etaRequestId++;
    _etaInFlight = false;
    final sameTrip = _etaShownRoute == route && _etaShownDir == dir;
    if (!sameTrip) {
      etaData = null;
      allBusesList = [];
      _legMotion.clear();
      _legClocks.clear();
      _segmentMetersCache.clear();
      _etaShownStopSeq = null;
      _etaMinutesStale = false;
      lastEtaUpdatedAt = null;
      lastEtaFetchFailed = false;
    }
    unawaited(fetchBusETA());
    final keepSeq = selectedStopSeq;
    
    final prefs = await SharedPreferences.getInstance();
    if (!_stopsLoadStillCurrent(requestId, route, dir)) return;
    
    final String cacheKey = '${_stopsCacheKeyPrefix}_${route}_${dir}_$lang';
    final String? cachedData = prefs.getString(cacheKey);
    final bool stopsFresh = cachedData != null && _isDiskCacheFresh(prefs, cacheKey, _stopsDiskTtl);
    bool hasCache = false;

    if (stopsFresh) {
      try {
        stopsList = _stopsFromDiskJson(cachedData);
        if (stopsList.isNotEmpty) {
          _keepSelectedStopIfPossible(keepSeq);
          outboundTerminal = _formatStopName(stopsList.last.name);
          inboundTerminal = _formatStopName(stopsList.first.name);
          _rememberMissingOfficialCoords();
          _fillMissingStopCoordinates();
          hasCache = true;
          notifyListeners(); 
        }
      } catch (e) {
        debugPrint('讀取站點快取失敗: $e');
      }
    }

    isLoadingStops = !hasCache; 
    
    gpxRoutePoints = [];
    gpxRouteLines = [];
    _stopGpxIndex = null;
    cachedEstimatedCoords = [];
    if (!hasCache) {
      stopsList = [];
      allBusesList = [];
      selectedStopSeq = null;
    }
    
    alightingStopSeq = null;
    errorMessage = null;

    await _restoreTrackingState();
    if (!_stopsLoadStillCurrent(requestId, route, dir)) return;
    if (!hasCache) notifyListeners();

    final result = await BusApiService.fetchStops(route, dir, lang: lang);

    if (result['success'] == true) {
      final fetchedStops = result['stops'] as List<BusStop>;
      if (fetchedStops.isNotEmpty) {
        try {
          await _writeDiskCache(prefs, cacheKey, jsonEncode(_stopsToCacheJson(fetchedStops)));
        } catch (e) {
          debugPrint('寫入站點快取失敗: $e');
        }
      }
      if (!_stopsLoadStillCurrent(requestId, route, dir)) return;

      stopsList = fetchedStops;
      if (stopsList.isNotEmpty) {
        _keepSelectedStopIfPossible(keepSeq);
        outboundTerminal = _formatStopName(stopsList.last.name);
        inboundTerminal = _formatStopName(stopsList.first.name);
        _rememberMissingOfficialCoords();
        _fillMissingStopCoordinates();
      }
      isLoadingStops = false;
      notifyListeners();

      unawaited(fetchGPXRoute()); 
    } else {
      if (!_stopsLoadStillCurrent(requestId, route, dir)) return;
      isLoadingStops = false;
      if (!hasCache && cachedData != null) {
        try {
          stopsList = _stopsFromDiskJson(cachedData);
          if (stopsList.isNotEmpty) {
            _keepSelectedStopIfPossible(keepSeq);
            outboundTerminal = _formatStopName(stopsList.last.name);
            inboundTerminal = _formatStopName(stopsList.first.name);
            _rememberMissingOfficialCoords();
            _fillMissingStopCoordinates();
            hasCache = true;
          }
        } catch (e) {
          debugPrint('讀取過期站點快取失敗: $e');
        }
      }
      if (!hasCache) {
        errorMessage = result['message'];
      }
      notifyListeners();
    }
  }

  bool checkAlightingAlarm(LatLng? userLocation) {
    if (alightingStopSeq == null || userLocation == null || stopsList.isEmpty) return false;

    int stopIdx = stopsList.indexWhere((s) => s.seq == alightingStopSeq);
    if (stopIdx == -1) return false;

    double lat = stopsList[stopIdx].lat;
    double lng = stopsList[stopIdx].lng;

    // 暫時關閉：頭尾站唔再 snap 去路線端點
    // if (gpxRoutePoints.isNotEmpty) {
    //   if (stopIdx == 0) {
    //     lat = gpxRoutePoints.first.latitude;
    //     lng = gpxRoutePoints.first.longitude;
    //   } else if (stopIdx == stopsList.length - 1) {
    //     lat = gpxRoutePoints.last.latitude;
    //     lng = gpxRoutePoints.last.longitude;
    //   }
    // }

    if ((lat == 0.0 || lng == 0.0 || lat < 10) && cachedEstimatedCoords.isNotEmpty && stopIdx < cachedEstimatedCoords.length) {
      lat = cachedEstimatedCoords[stopIdx].latitude;
      lng = cachedEstimatedCoords[stopIdx].longitude;
    }

    if (lat != 0.0 && lng != 0.0) {
      final Distance distanceCalc = const Distance();
      double dist = distanceCalc.as(LengthUnit.Meter, userLocation, LatLng(lat, lng));

      if (dist <= 300) {
        pendingAlarmTitle = tr?.call('alight_ready_title') ?? '📍 準備下車！';
        
        // 🌟 同樣拆開寫
        String rawBody = tr?.call('alight_ready_body') ?? '您距離第 @stop 站已不足 300 公尺，請準備下車。';
        pendingAlarmBody = rawBody
            .replaceAll('@stop', alightingStopSeq.toString())
            .replaceAll('@route', currentRoute);

        NotificationService.showAlarm(pendingAlarmTitle!, pendingAlarmBody!);
        alightingStopSeq = null; 
        notifyListeners();
        return true;
      }
    }
    return false;
  }

  Future<void> fetchBusETA({bool isAutoRefresh = false}) async {
    if (currentRoute.isEmpty) return;
    if (_etaInFlight && isAutoRefresh) return;

    final requestId = ++_etaRequestId;
    final route = currentRoute;
    final dir = currentDirection;
    final seq = selectedStopSeq;
    _etaInFlight = true;
    if (!isAutoRefresh && etaData == null) {
      isLoadingETA = true;
    }
    if (!isAutoRefresh) {
      notifyListeners();
    }

    try {
      final lang = currentLang;
      final result = await BusApiService.fetchBusETA(
        route,
        dir,
        targetStopSeq: seq,
        lang: lang,
      );
      if (requestId != _etaRequestId || currentRoute != route) return;

      isLoadingETA = false;
      // A stop change invalidates this payload even when no newer fetch has
      // bumped [_etaRequestId] yet. Applying it would paint the old minutes
      // onto the stop the rider just selected.
      if (seq != null && selectedStopSeq != seq) return;
      if (result['success'] == true) {
        if (result['realtimeFlagKnown'] == true) {
          OpenDataConfig.instance.applyEtaFlag(result['realtimeAvailable'] == true);
        }
        etaData = result['etaData'];
        timetableDetails = result['timetableDetails'];
        _etaShownRoute = route;
        _etaShownDir = dir;
        _etaShownStopSeq = seq ?? selectedStopSeq;
        _etaMinutesStale = false;
        lastEtaUpdatedAt = nowProvider();
        lastEtaFetchFailed = false;
        errorMessage = null;

        if (showLiveArrivals) {
          allBusesList = result['allBuses'];
          _rememberBusFixes(allBusesList);
          advanceBusMotion();
        } else {
          allBusesList = [];
          _legMotion.clear();
          _legClocks.clear();
        }

        await _syncBoardingLiveEta(fetchedStopSeq: seq);
        if (!isAutoRefresh || _autoRefreshTimer == null) startAutoRefresh();
        unawaited(OpenDataConfig.instance.ensureLoaded());
      } else {
        lastEtaFetchFailed = true;
        if (stopsList.isEmpty) {
          errorMessage = result['message'];
        }
        if (_autoRefreshTimer == null) startAutoRefresh();
      }
    } catch (_) {
      if (requestId == _etaRequestId && currentRoute == route) {
        isLoadingETA = false;
        lastEtaFetchFailed = true;
        if (_autoRefreshTimer == null) startAutoRefresh();
      }
    } finally {
      if (requestId == _etaRequestId) _etaInFlight = false;
      notifyListeners();
    }
  }

  void _keepSelectedStopIfPossible(int? previousSeq) {
    if (stopsList.isEmpty) {
      selectedStopSeq = null;
      return;
    }
    if (previousSeq != null && stopsList.any((s) => s.seq == previousSeq)) {
      selectedStopSeq = previousSeq;
    } else {
      selectedStopSeq = stopsList[0].seq;
    }
  }

  String _formatStopName(String raw) {
    final cleanName = raw.replaceAll(RegExp(r'^[A-Z0-9/_\-\s]+'), '').trim();
    return cleanName.isNotEmpty ? cleanName : raw;
  }

  Map<String, dynamic>? findNearestStop(LatLng userLatLng) {
    if (stopsList.isEmpty) return null;
    double minDistance = double.infinity; int? nearestSeq; String? nearestName;
    final Distance distanceCalc = const Distance();

    for (int i = 0; i < stopsList.length; i++) {
      var stop = stopsList[i]; double lat = stop.lat; double lng = stop.lng;
      // 暫時關閉：頭尾站唔再 snap 去路線端點
      // if (gpxRoutePoints.isNotEmpty) {
      //   if (i == 0) { lat = gpxRoutePoints.first.latitude; lng = gpxRoutePoints.first.longitude; }
      //   else if (i == stopsList.length - 1) { lat = gpxRoutePoints.last.latitude; lng = gpxRoutePoints.last.longitude; }
      // }
      if ((lat == 0.0 || lng == 0.0 || lat < 10) && cachedEstimatedCoords.isNotEmpty && i < cachedEstimatedCoords.length) {
        lat = cachedEstimatedCoords[i].latitude; lng = cachedEstimatedCoords[i].longitude;
      }
      if (lat != 0.0 && lng != 0.0) {
        double dist = distanceCalc.as(LengthUnit.Meter, userLatLng, LatLng(lat, lng));
        if (dist < minDistance) { minDistance = dist; nearestSeq = stop.seq; nearestName = stop.name; }
      }
    }
    if (nearestSeq != null) return {'seq': nearestSeq, 'name': nearestName, 'distance': minDistance.toInt()};
    return null;
  }

  BusStop? get selectedStop {
    if (selectedStopSeq == null || stopsList.isEmpty) return null;
    for (final s in stopsList) {
      if (s.seq == selectedStopSeq) return s;
    }
    return null;
  }

  /// Resolves a stop's map coordinate, falling back to [cachedEstimatedCoords]
  /// when official lat/lng are missing.
  LatLng? resolveStopCoordinate(BusStop stop) {
    final index = stopsList.indexWhere((s) => s.seq == stop.seq);
    double lat = stop.lat;
    double lng = stop.lng;
    if ((lat == 0.0 || lng == 0.0 || lat < 10) &&
        index >= 0 &&
        cachedEstimatedCoords.isNotEmpty &&
        index < cachedEstimatedCoords.length) {
      lat = cachedEstimatedCoords[index].latitude;
      lng = cachedEstimatedCoords[index].longitude;
    }
    if (lat != 0.0 && lng != 0.0) return LatLng(lat, lng);
    return null;
  }

  LatLng? getSelectedStopCoordinate() {
    final stop = selectedStop;
    if (stop == null) return null;
    return resolveStopCoordinate(stop);
  }

  /// 地圖圖示：呢個車速或以下當停低，唔沿路線推前。
  static const double _mapIconStopKmh = 5;

  /// 地圖幾密取一次樣。位置係跟時間同車速計出嚟，
  /// 所以格數密就會沿路線滑，而唔係半秒跳一格。
  static const Duration mapMotionFrame = Duration(milliseconds: 32);

  /// 兩次 `/bus-eta` 之間用穩陣車速沿路線滑，唔好全速衝。
  /// 全速推一個輪詢會衝過下一個粗定位，再被拉停就好似一頓一頓。
  static const double mapCruiseFactor = 0.8;

  /// 以 [mapCruiseFactor] 滑幾多秒。大約一個輪詢，期間車速保持不變。
  static const double mapCruiseSeconds = 10;

  /// 輪詢過咗、下一包又未到，就由巡航車速平滑收到停，唔好中途斷崖減速。
  static const double mapTaperSeconds = 8;

  /// 由呢個定位再推前，最遠幾多米。快車都唔好衝離報稱位置太遠。
  /// 另外 [_legCap] 仍然唔會衝過下一站。
  /// 收近上限時會平滑減到 0，唔好撞到個帽就企定。
  /// 時間參考（ETA／路段）唔受呢個 90 米限制，但一樣唔會衝過下一站。
  static const double mapPredictMaxMeters = 90;

  /// 離 [mapPredictMaxMeters] 幾多米開始收慢。
  static const double mapSpeedSoftCapMeters = 30;

  /// 新定位喺圖示前面時，補返個差距至少用幾多秒。
  /// 補位由 0 加速開始，所以巡航速度唔會被一下打斷。
  static const double mapCatchUpMinSeconds = 10;

  /// 補差距嘅平均速度（米／秒）。大差距會拉長時間，唔好一秒衝完。
  static const double mapCatchUpAverageMps = 3.5;

  /// 車速推算同時間參考點幾多比重。1 代表完全跟 ETA／路段時間。
  /// 時間參考唔會拉後，亦唔會喺 atStop 時同站序爭。
  static const double mapEtaBlend = 0.65;

  /// 分鐘數一跳，新步伐只採納呢個比例，並且單次變化唔超過 [mapEtaPaceMaxStep]。
  static const double mapEtaPaceSlew = 0.35;
  static const double mapEtaPaceMaxStep = 0.25;

  /// 剩餘時間短過呢個，就唔再靠 ETA 帶位（分鐘數太粗，容易衝去站）。
  static const double mapEtaMinRemainingSeconds = 20;

  /// 離下一站近過呢個，就交返畀車速同到站判斷。
  static const double mapEtaMinGapMeters = 25;

  /// ETA 反推嘅步速上限（米／秒，大約 80km/h）。
  static const double mapEtaMaxMps = 22;

  /// 行完一整段之後，新樣本佔路段時間幾多。
  static const double mapSegmentLearnRate = 0.35;

  /// 用「ETA 就係下一站」反推路段時間時，新樣本佔幾多。
  /// 分鐘數係整數，所以比重低過實際行完一段。
  static const double mapSegmentEtaLearnRate = 0.2;

  /// 路段時間短過或者長過呢個範圍就唔記。
  static const double mapSegmentSecondsMin = 20;
  static const double mapSegmentSecondsMax = 20 * 60;

  /// 站序退後幾多站，先當可能係新一轉（而唔係同一轉入面嘅雜訊）。
  static const int mapTripResetStopDrop = 1;

  /// 站序退後要維持約兩個輪詢，或者再收到一個唔同嘅樣本，先至放低
  /// 「唔准退」嘅下限。單一次雜訊唔會將架車拉返轉頭。
  static const Duration mapTripResetHold = Duration(
    seconds: etaAutoRefreshSeconds * 2,
  );

  /// 跟最新定位沿路線行。車速 0（或 5km/h 或以下）就停低，
  /// 除非去所選站嘅 ETA（或者學到嘅路段時間）仲話架車應該向前。
  /// 郁緊就用 [mapCruiseFactor] 滑 [mapCruiseSeconds]，之後平滑收到停，
  /// 再同時間參考按 [mapEtaBlend] 混合。新定位喺前面就慢慢補上，唔好一秒衝過去。
  /// 同一轉嘅路線進度只會向前：新位置如果喺而家顯示位置後面，就由而家嘅位置繼續滑，唔好倒車，亦唔好企定。
  /// 到站（atStop）跟站序擺位，唔好用 ETA 比例同站序爭。
  /// 車由清單消失再出現、轉線或者轉方向（[fetchStops] 會清走進度），
  /// 又或者站序退後並且維持 [mapTripResetHold]，先至重新擺位。
  /// [now] 畀測試固定個鐘；平時用而家。
  double _speedExtra(double speedKmh, double ageSeconds) {
    return speedEnvelopeMeters(
      speedKmh: speedKmh,
      ageSeconds: ageSeconds,
      cruiseFactor: mapCruiseFactor,
      cruiseSeconds: mapCruiseSeconds,
      taperSeconds: mapTaperSeconds,
      maxMeters: mapPredictMaxMeters,
      softCapMeters: mapSpeedSoftCapMeters,
    );
  }

  bool advanceBusMotion([DateTime? now]) {
    final clock = now ?? DateTime.now();
    final live = <String>{};
    var changed = false;
    for (final bus in allBusesList) {
      final key = bus.busLicense;
      final prev = _legMotion[key];
      if (bus.currentStopSeq <= 0) {
        if (prev != null) live.add(key);
        continue;
      }
      if (bus.atStop) {
        final terminal = _advanceTerminalArrival(bus, clock, live);
        if (terminal != null) {
          if (terminal) changed = true;
          continue;
        }
        final parked = _placeAtStop(bus, clock, prev);
        if (parked == null) {
          if (prev != null) live.add(key);
          continue;
        }
        _noteArrived(plate: key, stopSeq: bus.currentStopSeq, now: clock);
        live.add(key);
        _legMotion[key] = parked.motion;
        if (parked.moved) changed = true;
        continue;
      }
      final index = stopsList.indexWhere((s) => s.seq == bus.currentStopSeq);
      if (index == -1 || index + 1 >= stopsList.length) {
        if (prev != null) live.add(key);
        continue;
      }
      final here = stopsList[index];
      final next = stopsList[index + 1];
      if (here.lat == 0.0 ||
          here.lng == 0.0 ||
          next.lat == 0.0 ||
          next.lng == 0.0) {
        if (prev != null) live.add(key);
        continue;
      }
      live.add(key);
      final length = _segmentMeters(here, next);
      final cap = _legCap(
        length,
        nextIsTerminal: index + 1 == stopsList.length - 1,
      );
      final stepped = _stepLeg(
        bus: bus,
        now: clock,
        from: here,
        to: next,
        motionStopSeq: bus.currentStopSeq,
        cap: cap,
        prev: prev,
      );
      _legMotion[key] = stepped.motion;
      if (stepped.moved) changed = true;
    }
    final before = _legMotion.length;
    _legMotion.removeWhere((key, _) => !live.contains(key));
    _legClocks.removeWhere((key, _) => !live.contains(key));
    if (_legMotion.length != before) changed = true;
    return changed;
  }

  /// 去總站嘅車要行到紫色線終點，先算視覺上已到站。
  /// 回傳 null 代表唔係總站；true 代表個位置有郁；false 代表已經喺終點。
  bool? _advanceTerminalArrival(Bus bus, DateTime now, Set<String> live) {
    final index = stopsList.indexWhere((s) => s.seq == bus.currentStopSeq);
    if (index != stopsList.length - 1 || index <= 0) return null;
    final here = stopsList[index - 1];
    final next = stopsList[index];
    if (here.lat == 0.0 ||
        here.lng == 0.0 ||
        next.lat == 0.0 ||
        next.lng == 0.0)
      return null;
    live.add(bus.busLicense);
    final length = _segmentMeters(here, next);
    final stepped = _stepLeg(
      bus: bus,
      now: now,
      from: here,
      to: next,
      motionStopSeq: here.seq,
      cap: length,
      prev: _legMotion[bus.busLicense],
    );
    _legMotion[bus.busLicense] = stepped.motion;
    return stepped.moved;
  }

  /// 下一站未由資料話已到之前，圖示唔好衝過個站。
  double _legCap(double length, {required bool nextIsTerminal}) {
    if (nextIsTerminal) return length;
    return length > 40 ? length - 25 : length * 0.85;
  }

  /// 新一次定位：投影到呢段路線。同一段路線就由而家嘅位置繼續滑，
  /// 前面嘅差距用 [catchUpMeters] 慢慢補，唔好一秒衝完。
  /// 定位如果喺後面，就由而家嘅位置繼續向前，唔好滑返轉頭，亦唔好企定。
  /// 轉咗站先用約 1 秒沿路線滑去新位置。
  /// 之後車速 > 5km/h 就按 [mapCruiseFactor] 滑，窗過咗就平滑收到停。
  /// 另外用去所選站嘅 ETA（或者學到嘅路段時間）做軟參考，
  /// 同車速推算按 [mapEtaBlend] 混合。車速 0 但時間參考仲喺前面，都會慢慢滑。
  /// 分鐘數變咗先更新步伐，而且只採納一部分，避免整分鐘一跳圖示就衝。
  /// [acceptBehind] 只用於確認咗係新一轉，要即刻擺去新位置，唔沿路線倒車。
  ({_BusLegMotion motion, bool moved}) _stepLeg({
    required Bus bus,
    required DateTime now,
    required BusStop from,
    required BusStop to,
    required int motionStopSeq,
    required double cap,
    required _BusLegMotion? prev,
    bool acceptBehind = false,
  }) {
    const stopKmh = _mapIconStopKmh;
    const easeSeconds = 1.0;

    if (acceptBehind) {
      _legClocks.remove(bus.busLicense);
    }

    final legIndex = _indexOfSeq(motionStopSeq);
    final fresh = prev == null || !prev.matchesFix(bus);

    if (!acceptBehind && prev != null && !fresh && prev.holdingBack) {
      final decision = _judgeRetreat(
        prev: prev,
        reportedIndex: prev.reportedStopIndex,
        now: now,
        sampleChanged: false,
      );
      if (decision.reset) {
        return _stepLeg(
          bus: bus,
          now: now,
          from: from,
          to: to,
          motionStopSeq: motionStopSeq,
          cap: cap,
          prev: null,
          acceptBehind: true,
        );
      }
      return (motion: prev, moved: false);
    }

    final double fixLat;
    final double fixLng;
    final double fixSpeed;
    final int fixStopSeq;
    final bool fixAtStop;
    final DateTime fixAt;
    var gpsMeters = 0.0;

    if (!fresh) {
      final held = prev;
      gpsMeters = held.gpsMeters;
      fixLat = held.fixLat;
      fixLng = held.fixLng;
      fixSpeed = held.fixSpeed;
      fixStopSeq = held.fixStopSeq;
      fixAtStop = held.fixAtStop;
      fixAt = held.fixAt;
    } else {
      final raw = _metersAlong(from, to, bus.lat, bus.lng);
      gpsMeters = raw > cap ? cap : (raw < 0 ? 0.0 : raw);
      fixLat = bus.lat;
      fixLng = bus.lng;
      fixSpeed = bus.speed;
      fixStopSeq = bus.currentStopSeq;
      fixAtStop = bus.atStop;
      fixAt = now;
      if (!acceptBehind && prev != null) {
        final projected = legIndex < 0
            ? gpsMeters
            : _routeMeters(legIndex, gpsMeters);
        final behind = prev.floorRouteMeters - projected;
        if (behind > 0.5) {
          final reportedIndex = _indexOfSeq(bus.currentStopSeq);
          final decision = _judgeRetreat(
            prev: prev,
            reportedIndex: reportedIndex,
            now: now,
            sampleChanged: true,
          );
          if (decision.reset) {
            return _stepLeg(
              bus: bus,
              now: now,
              from: from,
              to: to,
              motionStopSeq: motionStopSeq,
              cap: cap,
              prev: null,
              acceptBehind: true,
            );
          }
          // 站序真係退後先停低。同一段路線只係定位慢過圖示，就繼續向前滑。
          if (decision.streak > 0) {
            final held = _heldBack(
              prev: prev,
              bus: bus,
              now: now,
              reportedIndex: reportedIndex,
              streak: decision.streak,
              since: decision.since,
            );
            return (motion: held, moved: _motionMoved(prev, held));
          }
        }
      }
    }

    final length = _segmentMeters(from, to);
    final liveMinutes = _liveEtaMinutes(bus);
    final hadPace = prev != null && prev.etaImpliedMps > 0;
    final haveLive = liveMinutes != null;
    final sameLeg = prev != null && prev.stopSeq == motionStopSeq;
    // 同一段、分鐘數冇變，就沿用舊步伐。GPS 微移唔好重計，
    // 否則整分鐘 ETA 會令圖示一下加快或者停低。
    // 換站、ETA 消失或者先至有 ETA，先重新計。
    final minutesChanged = prev != null && prev.etaMinutes != liveMinutes;
    final retarget =
        prev == null ||
        !sameLeg ||
        minutesChanged ||
        (hadPace && !haveLive) ||
        (!hadPace && haveLive);
    final alongMeters = !fresh ? prev.traveledMeters : gpsMeters;
    final pace = _paceAnchor(
      bus: bus,
      fromIndex: legIndex,
      from: from,
      to: to,
      length: length,
      alongMeters: alongMeters,
      now: now,
      retarget: retarget,
      sameLeg: sameLeg,
      prev: prev,
      learnFromSnapshot: fresh,
    );

    final target = _pointAtMeters(from, to, gpsMeters);
    final bool easedIn;
    final double easeFromLat;
    final double easeFromLng;
    final double easeToLat;
    final double easeToLng;
    final double easeFromMeters;
    if (!fresh) {
      final held = prev;
      easedIn = held.easedIn;
      easeFromLat = held.easeFromLat;
      easeFromLng = held.easeFromLng;
      easeToLat = held.easeToLat;
      easeToLng = held.easeToLng;
      easeFromMeters = held.easeFromMeters;
    } else if (sameLeg && !acceptBehind) {
      // 同一段唔好用一秒 smoothstep 追新定位，中間會衝完再停。
      easedIn = false;
      easeFromLat = prev.renderLat;
      easeFromLng = prev.renderLng;
      easeToLat = target.latitude;
      easeToLng = target.longitude;
      easeFromMeters = prev.traveledMeters;
    } else if (prev == null || _renderNear(prev, target)) {
      easedIn = false;
      easeFromLat = target.latitude;
      easeFromLng = target.longitude;
      easeToLat = target.latitude;
      easeToLng = target.longitude;
      easeFromMeters = gpsMeters;
    } else {
      easedIn = true;
      easeFromLat = prev.renderLat;
      easeFromLng = prev.renderLng;
      easeToLat = target.latitude;
      easeToLng = target.longitude;
      easeFromMeters = prev.stopSeq == motionStopSeq
          ? prev.traveledMeters
          : gpsMeters;
    }

    final ageMs = now.difference(fixAt).inMilliseconds;
    final age = ageMs <= 0 ? 0.0 : ageMs / 1000.0;
    final stopped = fixSpeed <= stopKmh;

    final double traveled;
    final double renderLat;
    final double renderLng;
    var glideOrigin = gpsMeters;
    var curveAtFix = gpsMeters;
    final bool alongRoute = (easeFromMeters - gpsMeters).abs() >= 0.5;

    if (easedIn && age < easeSeconds) {
      // 同一段路線就沿紫色線滑過去，唔好拉直線切彎。
      // smoothstep 令補正開頭同收尾慢少少，中間仍然貼住新定位。
      final t = age / easeSeconds;
      final s = _smoothStep(t);
      if (alongRoute) {
        var meters = easeFromMeters + (gpsMeters - easeFromMeters) * s;
        // 補正只可以向前滑。目標如果喺起點後面，就留喺起點。
        if (meters < easeFromMeters) meters = easeFromMeters;
        if (meters > cap) meters = cap;
        if (meters < 0) meters = 0;
        traveled = meters;
        final point = _pointAtMeters(from, to, traveled);
        renderLat = point.latitude;
        renderLng = point.longitude;
      } else {
        renderLat = easeFromLat + (easeToLat - easeFromLat) * s;
        renderLng = easeFromLng + (easeToLng - easeFromLng) * s;
        traveled = easeFromMeters + (gpsMeters - easeFromMeters) * s;
      }
    } else if (easedIn) {
      // 轉站嗰下補完位之後，先用巡航車速。時間參考可以繼續向前，但唔會拉後。
      final delay = easeSeconds;
      var predict = age - delay;
      if (predict < 0) predict = 0;
      final speedExtra = stopped ? 0.0 : _speedExtra(fixSpeed, predict);
      final learnedMeters = pace.mps > 0
          ? null
          : _learnedReferenceMeters(
              plate: bus.busLicense,
              fromSeq: from.seq,
              toSeq: to.seq,
              length: length,
              gpsMeters: gpsMeters,
              now: now,
            );
      final timeMeters = _timeReferenceMeters(
        impliedMps: pace.mps,
        anchorAt: pace.at,
        anchorMeters: pace.meters,
        now: now,
        learnedMeters: learnedMeters,
      );
      var meters = blendLegMeters(
        gpsMeters: gpsMeters,
        speedMeters: gpsMeters + speedExtra,
        timeMeters: timeMeters,
        blend: mapEtaBlend,
        cap: cap,
      );
      if (prev != null &&
          prev.stopSeq == motionStopSeq &&
          meters < prev.traveledMeters) {
        meters = prev.traveledMeters;
      }
      traveled = meters;
      final point = _pointAtMeters(from, to, traveled);
      renderLat = point.latitude;
      renderLng = point.longitude;
    } else {
      // 由而家嘅圖示位置跟模型向前滑。模型跳前就慢慢補，模型喺後面就繼續行，唔好企定。
      double modelAt(double ageSeconds) {
        final extra = stopped ? 0.0 : _speedExtra(fixSpeed, ageSeconds);
        final at = ageSeconds <= 0
            ? fixAt
            : fixAt.add(Duration(microseconds: (ageSeconds * 1000000).round()));
        final learned = pace.mps > 0
            ? null
            : _learnedReferenceMeters(
                plate: bus.busLicense,
                fromSeq: from.seq,
                toSeq: to.seq,
                length: length,
                gpsMeters: gpsMeters,
                now: at,
              );
        final timeMeters = _timeReferenceMeters(
          impliedMps: pace.mps,
          anchorAt: pace.at,
          anchorMeters: pace.meters,
          now: at,
          learnedMeters: learned,
        );
        return blendLegMeters(
          gpsMeters: gpsMeters,
          speedMeters: gpsMeters + extra,
          timeMeters: timeMeters,
          blend: mapEtaBlend,
          cap: cap,
        );
      }

      if (!fresh && prev != null) {
        glideOrigin = prev.glideOriginMeters;
        curveAtFix = prev.curveAtFixMeters;
      } else {
        curveAtFix = modelAt(0);
        glideOrigin = prev != null && sameLeg ? prev.traveledMeters : curveAtFix;
      }
      final curveNow = modelAt(age);
      final double approachBrakeZone =
          bus.atStop ? 0.0 : math.min(55.0, cap * 0.25);
      var meters = glideMeters(
        origin: glideOrigin,
        curveAtFix: curveAtFix,
        curveNow: curveNow,
        ageSeconds: age,
        catchUpMinSeconds: mapCatchUpMinSeconds,
        catchUpAverageMps: mapCatchUpAverageMps,
        cap: cap,
        brakeZoneMeters: approachBrakeZone,
      );
      if (prev != null && sameLeg && meters < prev.traveledMeters) {
        meters = prev.traveledMeters;
      }
      traveled = meters;
      final point = _pointAtMeters(from, to, traveled);
      renderLat = point.latitude;
      renderLng = point.longitude;
    }

    final clamped = traveled > cap ? cap : (traveled < 0 ? 0.0 : traveled);
    final previous = prev;
    final targetRoute = legIndex < 0
        ? gpsMeters
        : _routeMeters(legIndex, gpsMeters);
    final chordEase =
        easedIn && age < easeSeconds && !alongRoute && previous != null;
    final double displayedRoute;
    if (previous != null &&
        chordEase &&
        targetRoute >= previous.floorRouteMeters) {
      final s = _smoothStep(age / easeSeconds);
      displayedRoute =
          previous.floorRouteMeters +
          (targetRoute - previous.floorRouteMeters) * s;
    } else if (legIndex < 0) {
      displayedRoute = clamped;
    } else {
      displayedRoute = _routeMeters(legIndex, clamped);
    }
    final floor = previous == null
        ? displayedRoute
        : math.max(previous.floorRouteMeters, displayedRoute);
    var floorStop = legIndex < 0 ? 0 : legIndex;
    if (prev != null &&
        legIndex >= 0 &&
        displayedRoute + 1 < _routeMeters(legIndex, 0)) {
      floorStop = prev.floorStopIndex;
    }
    if (legIndex >= 0 &&
        legIndex + 1 < stopsList.length &&
        bus.atStop &&
        bus.currentStopSeq == to.seq &&
        clamped >= _segmentMeters(from, to) - 12) {
      floorStop = legIndex + 1;
    }
    final motion = _BusLegMotion(
      stopSeq: motionStopSeq,
      traveledMeters: clamped,
      at: now,
      speedKmh: fixSpeed,
      fixLat: fixLat,
      fixLng: fixLng,
      fixSpeed: fixSpeed,
      fixStopSeq: fixStopSeq,
      fixAtStop: fixAtStop,
      fixAt: fixAt,
      gpsMeters: gpsMeters,
      renderLat: renderLat,
      renderLng: renderLng,
      easeFromLat: easeFromLat,
      easeFromLng: easeFromLng,
      easeToLat: easeToLat,
      easeToLng: easeToLng,
      easeFromMeters: easeFromMeters,
      easedIn: easedIn,
      glideOriginMeters: glideOrigin,
      curveAtFixMeters: curveAtFix,
      floorRouteMeters: floor,
      floorStopIndex: floorStop,
      retreatStreak: 0,
      retreatSince: null,
      holdingBack: false,
      reportedStopIndex: _indexOfSeq(bus.currentStopSeq),
      etaImpliedMps: pace.mps,
      etaAnchorAt: pace.at,
      etaAnchorMeters: pace.meters,
      etaMinutes: liveMinutes,
    );
    _noteOnLeg(
      plate: bus.busLicense,
      fromSeq: from.seq,
      toSeq: to.seq,
      now: now,
      prev: prev,
      fraction: length <= 0 ? 0 : gpsMeters / length,
    );
    return (motion: motion, moved: _motionMoved(prev, motion));
  }

  /// 所選站嘅 ETA 先可以用來帶地圖。切站之後分鐘會變 stale，這裡當冇。
  int? _mapEtaStopSeq() {
    if (_etaMinutesStale || selectedStopSeq == null) return null;
    if (_etaShownStopSeq != null && _etaShownStopSeq != selectedStopSeq) {
      return null;
    }
    return selectedStopSeq;
  }

  int? _liveEtaMinutes(Bus bus) {
    if (_mapEtaStopSeq() == null) return null;
    final minutes = bus.etaMinutes;
    if (minutes == null || minutes < 1) return null;
    return minutes;
  }

  /// 由而家呢段去到 ETA 嗰站。去唔到就唔用呢個 ETA。
  List<MapLegHop>? _hopsUntilEta(int fromIndex, int etaStopSeq) {
    if (fromIndex < 0 || fromIndex >= stopsList.length) return null;
    final hops = <MapLegHop>[];
    for (var i = fromIndex; i < stopsList.length - 1; i++) {
      final a = stopsList[i];
      final b = stopsList[i + 1];
      if (a.lat == 0.0 || a.lng == 0.0 || b.lat == 0.0 || b.lng == 0.0) {
        return null;
      }
      hops.add(
        MapLegHop(
          fromSeq: a.seq,
          toSeq: b.seq,
          meters: _segmentMeters(a, b),
          learnedSeconds: _learnedSegmentSeconds(a.seq, b.seq),
        ),
      );
      if (b.seq == etaStopSeq) return hops;
    }
    return null;
  }

  /// 時間參考錨在呢個定位。定位冇變就沿用舊步伐，避免分鐘一跳圖示就彈。
  ({double mps, DateTime? at, double meters}) _paceAnchor({
    required Bus bus,
    required int fromIndex,
    required BusStop from,
    required BusStop to,
    required double length,
    required double alongMeters,
    required DateTime now,
    required bool retarget,
    required bool sameLeg,
    required _BusLegMotion? prev,
    required bool learnFromSnapshot,
  }) {
    if (!retarget && prev != null) {
      return (mps: prev.etaImpliedMps, at: prev.etaAnchorAt, meters: prev.etaAnchorMeters);
    }
    final minutes = _liveEtaMinutes(bus);
    final etaStop = _mapEtaStopSeq();
    if (minutes == null || etaStop == null) {
      return (mps: 0.0, at: null, meters: alongMeters);
    }
    final hops = _hopsUntilEta(fromIndex, etaStop);
    if (hops == null) {
      return (mps: 0.0, at: null, meters: alongMeters);
    }
    final remaining = etaRemainingOnLeg(
      etaMinutes: minutes,
      hops: hops,
      gpsMeters: alongMeters,
      minGapMeters: mapEtaMinGapMeters,
      minRemainingSeconds: mapEtaMinRemainingSeconds,
    );
    final gap = length - alongMeters;
    final mps = remaining == null
        ? 0.0
        : (etaPaceMps(
                gapMeters: gap < 0 ? 0 : gap,
                remainingSeconds: remaining,
                maxMps: mapEtaMaxMps,
                minGapMeters: mapEtaMinGapMeters,
                minRemainingSeconds: mapEtaMinRemainingSeconds,
              ) ??
              0.0);
    if (learnFromSnapshot && mps > 0 && etaStop == to.seq && length > 1) {
      final fraction = alongMeters / length;
      if (fraction > 0.08 && fraction < 0.88) {
        _learnSegmentSeconds(
          from.seq,
          to.seq,
          minutes * 60.0 / (1 - fraction),
          rate: mapSegmentEtaLearnRate,
        );
      }
    }
    var adopted = mps;
    var anchorMeters = alongMeters;
    // 同一段先平滑咁改步伐，並且由舊時間參考嘅位置繼續，唔好拉後再停。
    if (sameLeg &&
        prev != null &&
        prev.etaImpliedMps > 0 &&
        adopted > 0 &&
        prev.etaAnchorAt != null) {
      adopted = slewPaceMps(
        previous: prev.etaImpliedMps,
        target: adopted,
        slew: mapEtaPaceSlew,
        maxStep: mapEtaPaceMaxStep,
      );
      final ageMs = now.difference(prev.etaAnchorAt!).inMilliseconds;
      final age = ageMs <= 0 ? 0.0 : ageMs / 1000.0;
      final projected = prev.etaAnchorMeters + prev.etaImpliedMps * age;
      if (projected > anchorMeters) anchorMeters = projected;
    }
    return (mps: adopted, at: adopted > 0 ? now : null, meters: anchorMeters);
  }

  double? _timeReferenceMeters({
    required double impliedMps,
    required DateTime? anchorAt,
    required double anchorMeters,
    required DateTime now,
    required double? learnedMeters,
  }) {
    if (impliedMps > 0 && anchorAt != null) {
      final ageMs = now.difference(anchorAt).inMilliseconds;
      final age = ageMs <= 0 ? 0.0 : ageMs / 1000.0;
      return anchorMeters + impliedMps * age;
    }
    return learnedMeters;
  }

  double? _learnedReferenceMeters({
    required String plate,
    required int fromSeq,
    required int toSeq,
    required double length,
    required double gpsMeters,
    required DateTime now,
  }) {
    final clock = _legClocks[plate];
    if (clock == null || !clock.startKnown) return null;
    if (clock.fromSeq != fromSeq || clock.toSeq != toSeq) return null;
    final learned = _learnedSegmentSeconds(fromSeq, toSeq);
    if (learned == null) return null;
    final elapsedMs = now.difference(clock.startedAt).inMilliseconds;
    final elapsed = elapsedMs <= 0 ? 0.0 : elapsedMs / 1000.0;
    return learnedLegMeters(
      legMeters: length,
      gpsMeters: gpsMeters,
      elapsedSeconds: elapsed,
      learnedSeconds: learned,
    );
  }

  void _learnSegmentSeconds(
    int fromSeq,
    int toSeq,
    double seconds, {
    required double rate,
  }) {
    if (seconds < mapSegmentSecondsMin || seconds > mapSegmentSecondsMax) {
      return;
    }
    if (rate <= 0) return;
    final key = '$currentRoute|$currentDirection|$fromSeq|$toSeq';
    final prev = _segmentSeconds[key];
    _segmentSeconds[key] = prev == null
        ? seconds
        : prev + (seconds - prev) * rate;
  }

  double? _learnedSegmentSeconds(int fromSeq, int toSeq) {
    return _segmentSeconds['$currentRoute|$currentDirection|$fromSeq|$toSeq'];
  }

  /// 見到車離開本站，或者一出現已經喺段頭，先記低開始時間。
  void _noteOnLeg({
    required String plate,
    required int fromSeq,
    required int toSeq,
    required DateTime now,
    required _BusLegMotion? prev,
    required double fraction,
  }) {
    final existing = _legClocks[plate];
    if (existing != null &&
        existing.fromSeq == fromSeq &&
        existing.toSeq == toSeq) {
      return;
    }
    final nearStart = fraction < 0.12;
    final departed =
        prev != null &&
        !prev.holdingBack &&
        prev.fixAtStop &&
        prev.fixStopSeq == fromSeq &&
        fraction < 0.35;
    _legClocks[plate] = _LegClock(
      fromSeq: fromSeq,
      toSeq: toSeq,
      startedAt: now,
      startKnown: nearStart || departed,
    );
  }

  /// 車報到呢一站。起點知道先更新路段時間，然後清走個鐘。
  void _noteArrived({
    required String plate,
    required int stopSeq,
    required DateTime now,
  }) {
    final clock = _legClocks[plate];
    if (clock == null || clock.toSeq != stopSeq) return;
    if (clock.startKnown) {
      final elapsedMs = now.difference(clock.startedAt).inMilliseconds;
      final seconds = elapsedMs <= 0 ? 0.0 : elapsedMs / 1000.0;
      _learnSegmentSeconds(
        clock.fromSeq,
        clock.toSeq,
        seconds,
        rate: mapSegmentLearnRate,
      );
    }
    _legClocks.remove(plate);
  }

  /// 唔係總站、但資料話到站。如果個站喺而家顯示位置後面，就保持位置；
  /// 確認係新一轉先至擺去個站。
  ({_BusLegMotion motion, bool moved})? _placeAtStop(
    Bus bus,
    DateTime now,
    _BusLegMotion? prev,
  ) {
    final index = _indexOfSeq(bus.currentStopSeq);
    if (index < 0) return null;
    final stop = stopsList[index];
    if (stop.lat == 0.0 || stop.lng == 0.0) return null;
    final stopRoute = _routeMeters(index, 0);
    if (prev != null && stopRoute + 0.5 < prev.floorRouteMeters) {
      final decision = _judgeRetreat(
        prev: prev,
        reportedIndex: index,
        now: now,
        sampleChanged: !prev.matchesFix(bus),
      );
      if (decision.reset) {
        final parked = _parkedAtStop(bus: bus, now: now, index: index);
        return (motion: parked, moved: _motionMoved(prev, parked));
      }
      if (prev.holdingBack &&
          prev.matchesFix(bus) &&
          decision.streak == prev.retreatStreak) {
        return (motion: prev, moved: false);
      }
      final held = _heldBack(
        prev: prev,
        bus: bus,
        now: now,
        reportedIndex: index,
        streak: decision.streak,
        since: decision.since,
      );
      return (motion: held, moved: _motionMoved(prev, held));
    }
    final parked = _parkedAtStop(bus: bus, now: now, index: index);
    return (motion: parked, moved: _motionMoved(prev, parked));
  }

  /// 站序退後先唔算新一轉。第二個唔同樣本，或者維持 [mapTripResetHold]，先至重置。
  ({bool reset, int streak, DateTime? since}) _judgeRetreat({
    required _BusLegMotion prev,
    required int reportedIndex,
    required DateTime now,
    required bool sampleChanged,
  }) {
    if (reportedIndex < 0 ||
        reportedIndex > prev.floorStopIndex - mapTripResetStopDrop) {
      return (reset: false, streak: 0, since: null);
    }
    final since = prev.retreatSince ?? now;
    final streak = sampleChanged
        ? prev.retreatStreak + 1
        : (prev.retreatStreak < 1 ? 1 : prev.retreatStreak);
    if (streak >= 2 || now.difference(since) >= mapTripResetHold) {
      return (reset: true, streak: 0, since: null);
    }
    return (reset: false, streak: streak, since: since);
  }

  _BusLegMotion _heldBack({
    required _BusLegMotion prev,
    required Bus bus,
    required DateTime now,
    required int reportedIndex,
    required int streak,
    required DateTime? since,
  }) {
    return _BusLegMotion(
      stopSeq: prev.stopSeq,
      traveledMeters: prev.traveledMeters,
      at: now,
      speedKmh: bus.speed,
      fixLat: bus.lat,
      fixLng: bus.lng,
      fixSpeed: bus.speed,
      fixStopSeq: bus.currentStopSeq,
      fixAtStop: bus.atStop,
      fixAt: now,
      gpsMeters: prev.gpsMeters,
      renderLat: prev.renderLat,
      renderLng: prev.renderLng,
      easeFromLat: prev.renderLat,
      easeFromLng: prev.renderLng,
      easeToLat: prev.renderLat,
      easeToLng: prev.renderLng,
      easeFromMeters: prev.traveledMeters,
      easedIn: false,
      floorRouteMeters: prev.floorRouteMeters,
      floorStopIndex: prev.floorStopIndex,
      retreatStreak: streak,
      retreatSince: since,
      holdingBack: true,
      reportedStopIndex: reportedIndex,
    );
  }

  _BusLegMotion _parkedAtStop({
    required Bus bus,
    required DateTime now,
    required int index,
  }) {
    final stop = stopsList[index];
    final route = _routeMeters(index, 0);
    return _BusLegMotion(
      stopSeq: stop.seq,
      traveledMeters: 0,
      at: now,
      speedKmh: bus.speed,
      fixLat: bus.lat,
      fixLng: bus.lng,
      fixSpeed: bus.speed,
      fixStopSeq: bus.currentStopSeq,
      fixAtStop: bus.atStop,
      fixAt: now,
      gpsMeters: 0,
      renderLat: stop.lat,
      renderLng: stop.lng,
      easeFromLat: stop.lat,
      easeFromLng: stop.lng,
      easeToLat: stop.lat,
      easeToLng: stop.lng,
      easeFromMeters: 0,
      easedIn: false,
      floorRouteMeters: route,
      floorStopIndex: index,
      retreatStreak: 0,
      retreatSince: null,
      holdingBack: false,
      reportedStopIndex: index,
    );
  }

  int _indexOfSeq(int seq) => stopsList.indexWhere((s) => s.seq == seq);

  /// 由路線起點計到呢一站，再加呢段入面行咗幾多米。
  double _routeMeters(int stopIndex, double alongLeg) {
    final along = alongLeg < 0 ? 0.0 : alongLeg;
    if (stopIndex <= 0 || stopsList.length < 2) return along;
    final last = stopIndex < stopsList.length
        ? stopIndex
        : stopsList.length - 1;
    var total = 0.0;
    for (var i = 0; i < last; i++) {
      final a = stopsList[i];
      final b = stopsList[i + 1];
      if (a.lat == 0.0 || a.lng == 0.0 || b.lat == 0.0 || b.lng == 0.0)
        continue;
      total += _segmentMeters(a, b);
    }
    return total + along;
  }

  bool _renderNear(_BusLegMotion prev, LatLng target) {
    return const Distance().as(
          LengthUnit.Meter,
          LatLng(prev.renderLat, prev.renderLng),
          target,
        ) <
        2;
  }

  bool _motionMoved(_BusLegMotion? prev, _BusLegMotion next) {
    if (prev == null) return true;
    if (prev.fixSpeed != next.fixSpeed ||
        prev.fixAtStop != next.fixAtStop ||
        prev.fixStopSeq != next.fixStopSeq ||
        prev.holdingBack != next.holdingBack) {
      return true;
    }
    // 細過一格車速嘅步進都要畫。門檻太高，密取樣會當成冇郁。
    const minMeters = 0.02;
    if ((prev.traveledMeters - next.traveledMeters).abs() >= minMeters)
      return true;
    final meters = const Distance().as(
      LengthUnit.Meter,
      LatLng(prev.renderLat, prev.renderLng),
      LatLng(next.renderLat, next.renderLng),
    );
    return meters >= minMeters;
  }

  double _smoothStep(double t) {
    final x = t < 0 ? 0.0 : (t > 1 ? 1.0 : t);
    return x * x * (3 - 2 * x);
  }

  LatLng _pointAtMeters(BusStop from, BusStop to, double meters) {
    final length = _segmentMeters(from, to);
    var t = length <= 0 ? 0.0 : meters / length;
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    return _pointBetweenStops(from, to, t);
  }

  double _metersAlong(BusStop from, BusStop to, double lat, double lng) {
    final length = _segmentMeters(from, to);
    if (lat == 0.0 || lng == 0.0) return 0;
    final span = _orderedSpan(from, to);
    final meters = span == null
        ? const Distance().as(
            LengthUnit.Meter,
            LatLng(from.lat, from.lng),
            LatLng(lat, lng),
          )
        : _projectMeters(span[0], span[1], lat, lng);
    if (meters < 0) return 0;
    if (meters > length) return length;
    return meters;
  }

  bool hasVisuallyArrived(Bus bus) {
    if (!bus.atStop) return false;
    final index = stopsList.indexWhere((s) => s.seq == bus.currentStopSeq);
    if (index != stopsList.length - 1 || stopsList.length < 2) {
      final motion = _legMotion[bus.busLicense];
      // 圖示仲喺呢個站前面，就唔好當已經退返去個站。
      if (index >= 0 &&
          motion != null &&
          motion.floorRouteMeters > _routeMeters(index, 0) + 12) {
        return false;
      }
      return true;
    }
    final here = stopsList[index - 1];
    final motion = _legMotion[bus.busLicense];
    if (motion == null || motion.stopSeq != here.seq) return false;
    final length = _segmentMeters(here, stopsList[index]);
    return motion.traveledMeters >= length - 12;
  }

  /// 圖示實際用緊嘅車速。有路線動畫就用嗰個定位嘅速度，並喺埋站減速區平滑收慢。
  double displaySpeedKmh(Bus bus) {
    final motion = _legMotion[bus.busLicense];
    var speed =
        motion != null &&
            motion.fixStopSeq == bus.currentStopSeq &&
            motion.fixAtStop == bus.atStop
        ? motion.fixSpeed
        : bus.speed;
    if (speed <= _mapIconStopKmh) return 0;

    if (!bus.atStop && motion != null && stopsList.length >= 2) {
      final index = stopsList.indexWhere((s) => s.seq == motion.stopSeq);
      if (index >= 0 && index + 1 < stopsList.length) {
        final here = stopsList[index];
        final next = stopsList[index + 1];
        if (here.lat != 0.0 && next.lat != 0.0) {
          final length = _segmentMeters(here, next);
          final cap = _legCap(
            length,
            nextIsTerminal: index + 1 == stopsList.length - 1,
          );
          final remainingToCap = (cap - motion.traveledMeters).clamp(0.0, length);
          speed = approachBrakingSpeedKmh(
            rawSpeedKmh: speed,
            remainingToCapMeters: remainingToCap,
            segmentLengthMeters: length,
          );
        }
      }
    }
    if (speed <= _mapIconStopKmh) return 0;
    return speed;
  }

  double _segmentMeters(BusStop a, BusStop b) {
    final key =
        '$currentRoute|$currentDirection|${gpxRoutePoints.length}|${a.seq}|${b.seq}|${a.lat}|${a.lng}|${b.lat}|${b.lng}';
    final cached = _segmentMetersCache[key];
    if (cached != null) return cached;
    final from = LatLng(a.lat, a.lng);
    final to = LatLng(b.lat, b.lng);
    const distanceCalc = Distance();
    final ordered = _orderedSpan(a, b);
    final along = ordered != null
        ? _indexedMeters(ordered[0], ordered[1])
        : (gpxRoutePoints.length >= 2 ? _gpxMetersBetween(from, to) : null);
    var meters = along ?? distanceCalc.as(LengthUnit.Meter, from, to);
    if (meters < 1) meters = 1;
    _segmentMetersCache[key] = meters;
    return meters;
  }

  double? _indexedMeters(int iFrom, int iTo) {
    if (iTo <= iFrom) return null;
    const distanceCalc = Distance();
    double total = 0;
    for (int i = iFrom; i < iTo; i++) {
      total += distanceCalc.as(
        LengthUnit.Meter,
        gpxRoutePoints[i],
        gpxRoutePoints[i + 1],
      );
    }
    return total > 0 ? total : null;
  }

  /// 將 GPS 投到呢段路線上面最近嘅一點，而唔係最近嘅轉角。
  /// 路線點疏嘅時候，貼轉角會將架車拉去站或者彎位。
  double _projectMeters(int iFrom, int iTo, double lat, double lng) {
    const distanceCalc = Distance();
    final point = LatLng(lat, lng);
    var best = double.infinity;
    var bestAt = 0.0;
    var walked = 0.0;
    for (int i = iFrom; i < iTo; i++) {
      final a = gpxRoutePoints[i];
      final b = gpxRoutePoints[i + 1];
      final segLen = distanceCalc.as(LengthUnit.Meter, a, b);
      final t = _segmentFraction(a, b, point);
      final proj = LatLng(
        a.latitude + (b.latitude - a.latitude) * t,
        a.longitude + (b.longitude - a.longitude) * t,
      );
      final d = distanceCalc.as(LengthUnit.Meter, proj, point);
      if (d < best) {
        best = d;
        bestAt = walked + segLen * t;
      }
      walked += segLen;
    }
    return bestAt;
  }

  double _segmentFraction(LatLng a, LatLng b, LatLng p) {
    final lat0 = ((a.latitude + b.latitude) / 2) * math.pi / 180;
    final cosLat = math.cos(lat0);
    final ax = a.longitude * cosLat;
    final bx = b.longitude * cosLat;
    final px = p.longitude * cosLat;
    final dx = bx - ax;
    final dy = b.latitude - a.latitude;
    final len2 = dx * dx + dy * dy;
    if (len2 == 0) return 0;
    var t = ((px - ax) * dx + (p.latitude - a.latitude) * dy) / len2;
    if (t < 0) return 0;
    if (t > 1) return 1;
    return t;
  }

  double? _gpxMetersBetween(LatLng from, LatLng to) {
    final span = _gpxSpan(from, to);
    if (span == null) return null;
    const distanceCalc = Distance();
    double total = 0;
    for (int i = span[0]; i < span[1]; i++) {
      total += distanceCalc.as(
        LengthUnit.Meter,
        gpxRoutePoints[i],
        gpxRoutePoints[i + 1],
      );
    }
    return total > 0 ? total : null;
  }

  LatLng? snapBusToStop(Bus bus) {
    final motion = _legMotion[bus.busLicense];
    if (motion != null && motion.renderLat != 0.0 && motion.renderLng != 0.0) {
      return LatLng(motion.renderLat, motion.renderLng);
    }
    final index = bus.currentStopSeq > 0
        ? stopsList.indexWhere((s) => s.seq == bus.currentStopSeq)
        : -1;
    if (bus.atStop &&
        index == stopsList.length - 1 &&
        index > 0 &&
        !hasVisuallyArrived(bus)) {
      final here = stopsList[index - 1];
      final next = stopsList[index];
      if (here.lat != 0.0 &&
          here.lng != 0.0 &&
          next.lat != 0.0 &&
          next.lng != 0.0) {
        final length = _segmentMeters(here, next);
        final motion = _legMotion[bus.busLicense];
        if (motion != null && motion.stopSeq == here.seq) {
          return LatLng(motion.renderLat, motion.renderLng);
        }
        final traveled = _metersAlong(here, next, bus.lat, bus.lng);
        final t = (traveled / length).clamp(0.0, 1.0);
        return _pointBetweenStops(here, next, t);
      }
    }
    if (!bus.atStop && index != -1 && index + 1 < stopsList.length) {
      final here = stopsList[index];
      final next = stopsList[index + 1];
      if (here.lat != 0.0 &&
          here.lng != 0.0 &&
          next.lat != 0.0 &&
          next.lng != 0.0) {
        final length = _segmentMeters(here, next);
        final motion = _legMotion[bus.busLicense];
        if (motion != null && motion.stopSeq == bus.currentStopSeq) {
          return LatLng(motion.renderLat, motion.renderLng);
        }
        final cap = _legCap(
          length,
          nextIsTerminal: index + 1 == stopsList.length - 1,
        );
        var traveled = _metersAlong(here, next, bus.lat, bus.lng);
        if (traveled > cap) traveled = cap;
        if (traveled < 0) traveled = 0;
        return _pointAtMeters(here, next, traveled);
      }
    }
    if (bus.atStop && index != -1) {
      final stop = stopsList[index];
      if (stop.lat != 0.0 && stop.lng != 0.0) return LatLng(stop.lat, stop.lng);
    }
    if (bus.lat != 0.0 && bus.lng != 0.0) {
      return LatLng(bus.lat, bus.lng);
    }
    if (index != -1) {
      final stop = stopsList[index];
      if (stop.lat != 0.0 && stop.lng != 0.0) {
        return LatLng(stop.lat, stop.lng);
      }
      if (index < cachedEstimatedCoords.length) {
        final estimated = cachedEstimatedCoords[index];
        if (estimated.latitude != 0.0 && estimated.longitude != 0.0)
          return estimated;
      }
    }
    return _nearestDrawnPoint(index);
  }

  LatLng? _nearestDrawnPoint(int preferIndex) {
    if (stopsList.isNotEmpty) {
      final start = preferIndex >= 0 ? preferIndex : 0;
      for (int distance = 0; distance < stopsList.length; distance++) {
        final candidates = distance == 0
            ? [start]
            : [start - distance, start + distance];
        for (final j in candidates) {
          if (j < 0 || j >= stopsList.length) continue;
          final stop = stopsList[j];
          if (stop.lat != 0.0 && stop.lng != 0.0) {
            return LatLng(stop.lat, stop.lng);
          }
        }
      }
    }
    if (gpxRoutePoints.isNotEmpty) return gpxRoutePoints.first;
    return null;
  }
}

class _LegClock {
  final int fromSeq;
  final int toSeq;
  final DateTime startedAt;
  final bool startKnown;

  const _LegClock({
    required this.fromSeq,
    required this.toSeq,
    required this.startedAt,
    required this.startKnown,
  });
}

class _BusLegMotion {
  final int stopSeq;
  final double traveledMeters;
  final DateTime at;
  final double speedKmh;
  final double fixLat;
  final double fixLng;
  final double fixSpeed;
  final int fixStopSeq;
  final bool fixAtStop;
  final DateTime fixAt;
  final double gpsMeters;
  final double renderLat;
  final double renderLng;
  final double easeFromLat;
  final double easeFromLng;
  final double easeToLat;
  final double easeToLng;
  final double easeFromMeters;
  final bool easedIn;

  /// 呢轉顯示過最前嘅路線距離（由起點計，米）。唔會因為新定位退後而降低。
  final double floorRouteMeters;

  /// [floorRouteMeters] 所在嘅站序（stopsList 下標，唔係站 seq）。
  final int floorStopIndex;

  /// 連續幾多個唔同嘅樣本話架車退咗站。
  final int retreatStreak;

  /// 第一個退站樣本嘅時間。維持到 [BusController.mapTripResetHold] 先當新一轉。
  final DateTime? retreatSince;

  /// 站序退後、未確認新一轉之前，停喺而家嘅位置。
  final bool holdingBack;
  final int reportedStopIndex;

  /// ETA 反推、由 [etaAnchorMeters] 計起嘅步速。0 代表呢個定位冇時間參考。
  final double etaImpliedMps;
  final DateTime? etaAnchorAt;
  final double etaAnchorMeters;

  /// 呢個定位入面，圖示開始滑嗰陣嘅路段米數。
  final double glideOriginMeters;

  /// 呢個定位入面，模型喺起點嘅路段米數。之後只加模型向前嘅部分。
  final double curveAtFixMeters;

  /// 計 [etaImpliedMps] 嗰陣嘅整分鐘 ETA。分鐘冇變就唔重計步伐。
  final int? etaMinutes;

  const _BusLegMotion({
    required this.stopSeq,
    required this.traveledMeters,
    required this.at,
    required this.speedKmh,
    required this.fixLat,
    required this.fixLng,
    required this.fixSpeed,
    required this.fixStopSeq,
    required this.fixAtStop,
    required this.fixAt,
    required this.gpsMeters,
    required this.renderLat,
    required this.renderLng,
    required this.easeFromLat,
    required this.easeFromLng,
    required this.easeToLat,
    required this.easeToLng,
    required this.easeFromMeters,
    required this.easedIn,
    required this.floorRouteMeters,
    required this.floorStopIndex,
    required this.retreatStreak,
    required this.retreatSince,
    required this.holdingBack,
    required this.reportedStopIndex,
    this.etaImpliedMps = 0,
    this.etaAnchorAt,
    this.etaAnchorMeters = 0,
    this.glideOriginMeters = 0,
    this.curveAtFixMeters = 0,
    this.etaMinutes,
  });

  bool matchesFix(Bus bus) {
    return fixLat == bus.lat &&
        fixLng == bus.lng &&
        fixSpeed == bus.speed &&
        fixStopSeq == bus.currentStopSeq &&
        fixAtStop == bus.atStop;
  }
}
