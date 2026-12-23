import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';
import '../../constants/feature_flags.dart';
import '../../constants/map_tiles.dart';
import '../../controllers/bus_controller.dart';
import '../../controllers/location_controller.dart';
import '../../controllers/navigation_controller.dart';
import '../../controllers/language_controller.dart';
import '../../models/bus.dart';
import '../../models/bus_stop.dart';
import '../../models/nearby_stop.dart';
import '../../services/bus_api_service.dart';
import '../../utils/bus_marker_bearing.dart';
import '../../utils/easy_read_access.dart';
import '../../utils/easy_read_arrival.dart';
import '../../utils/map_route_congestion.dart';
import '../../utils/stop_arrival_summary.dart';
import '../../models/itinerary.dart';
import '../../services/gps_service.dart';
import '../../utils/route_result_helper.dart'; // 🌟 引入共用工具
import '../widgets/map_basemap.dart';
import '../widgets/map_route_progress_strip.dart';
import '../widgets/map_stop_info_card.dart';
import '../widgets/map_tile_attribution.dart';
import '../widgets/routing_bottom_sheet.dart';
import '../widgets/route_liquid_glass_nav.dart';
import '../widgets/fit_marquee_text.dart';
import '../widgets/stop_alarm_helper.dart';
import '../widgets/stop_warning_helper.dart';
import '../widgets/timetable_dialog.dart';

/// 只重畫巴士圖示。跟車速沿路線密取樣，唔好成個地圖連頂欄一齊重建。
class _TickingBusLayer extends StatefulWidget {
  const _TickingBusLayer({
    required this.controller,
    required this.buildMarkers,
    this.onMotionTick,
  });

  final BusController controller;
  final List<Marker> Function() buildMarkers;
  final VoidCallback? onMotionTick;

  @override
  State<_TickingBusLayer> createState() => _TickingBusLayerState();
}

class _TickingBusLayerState extends State<_TickingBusLayer>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _paintedAt = Duration.zero;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
  }

  void _onTick(Duration elapsed) {
    if (elapsed - _paintedAt < BusController.mapMotionFrame) return;
    _paintedAt = elapsed;
    if (!mounted) return;
    if (widget.controller.advanceBusMotion()) {
      setState(() {});
      widget.onMotionTick?.call();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MarkerLayer(markers: widget.buildMarkers());
  }
}

class MapScreen extends StatefulWidget {
  const MapScreen({
    super.key,
    this.onClose,
    this.autoOpenSelectedStopCard = true,
  });

  final VoidCallback? onClose;

  /// When true, opens the selected stop info card immediately if a stop is
  /// already selected upon entering the map.
  final bool autoOpenSelectedStopCard;

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  static const double _normalLabelMinZoom = 15.5;
  static const double _easyReadLabelMinZoom = 16.0;
  static const Distance _distanceCalc = Distance();

  final MapController _mapController = MapController();
  late BusController _busCtrl;
  late NavigationController _navCtrl;
  bool _mapReady = false;
  int _fittedPolySig = 0;
  Timer? _tileKickTimer;
  double? _labelZoom;
  double? _labelRotation;
  String? _openBusLicense;
  bool? _lastCameraEasyRead;
  MapTileCredit _tileCredit =
      kIsWeb ? MapTileCredit.mierune : MapTileCredit.openFreeMap;

  static const double _nearbyMinZoom = 14.5;

  bool _stopCardDismissed = false;
  String? _followedBusLicense;
  DateTime? _lastFollowMoveAt;
  LatLng? _lastFollowTarget;
  bool _showWalkRadius = false;
  bool _showProgressStrip = false;
  bool _showTrafficColors = false;
  bool _showNearbyStops = false;
  List<NearbyStopInfo> _nearbyStops = const [];
  bool _loadingNearbyStops = false;
  String _lastNearbyKey = '';
  Timer? _nearbyDebounceTimer;
  String _lastTransferKey = '';
  List<TransferRouteInfo> _transferRoutes = const [];
  bool _loadingTransfers = false;
  int _alertCycleIndex = 0;
  String _lastRouteDirKey = '';
  final Map<String, dynamic> _stopWarningCache = {};

  @override
  void initState() {
    super.initState();
    _busCtrl = context.read<BusController>();
    _navCtrl = context.read<NavigationController>();
    _stopCardDismissed = !widget.autoOpenSelectedStopCard;
    _lastRouteDirKey = '${_busCtrl.currentRoute}_${_busCtrl.currentDirection}';
    _busCtrl.addListener(_onBusStateChanged);
    _navCtrl.addListener(_onNavChanged);
  }

  void _onBusStateChanged() {
    if (!mounted) return;

    final routeDirKey = '${_busCtrl.currentRoute}_${_busCtrl.currentDirection}';
    if (routeDirKey != _lastRouteDirKey) {
      _lastRouteDirKey = routeDirKey;
      _alertCycleIndex = 0;
      _openBusLicense = null;
      _followedBusLicense = null;
      _lastFollowTarget = null;
      _lastTransferKey = '';
      _transferRoutes = const [];
      _loadingTransfers = false;
      _lastNearbyKey = '';
      _stopCardDismissed = !widget.autoOpenSelectedStopCard;
      if (_showNearbyStops) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_showNearbyStops) return;
          final locCtrl = context.read<LocationController>();
          final center = locCtrl.userLocation ??
              (_mapReady
                  ? _mapController.camera.center
                  : const LatLng(22.1987, 113.5439));
          _scheduleNearbyRefresh(
            center: center,
            excludeRoute: _busCtrl.currentRoute,
            immediate: true,
          );
        });
      }
    }

    if (_followedBusLicense != null) {
      final targetBus = _findFollowedBus();
      if (targetBus == null ||
          !_busCtrl.showLiveArrivals ||
          _busCtrl.snapBusToStop(targetBus) == null) {
        setState(() {
          _followedBusLicense = null;
          _lastFollowTarget = null;
        });
      } else {
        _syncFollowedBusCamera(force: false);
      }
    }

    if (_busCtrl.pendingAlarmTitle != null && mounted) {
      final title = _busCtrl.pendingAlarmTitle!;
      final body = _busCtrl.pendingAlarmBody ?? '';

      _busCtrl.clearPendingAlarm();
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final langCtrl = context.read<LanguageController>();

      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: isDark ? const Color(0xFF2A2A2A) : Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Row(
            children: [
              const Icon(Icons.notifications_active,
                  color: Colors.amber, size: 28),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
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
            body,
            style: TextStyle(
              color: isDark ? Colors.white70 : Colors.black87,
              fontSize: 15,
              height: 1.4,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(
                langCtrl.tr('received'),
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

  @override
  void dispose() {
    _tileKickTimer?.cancel();
    _nearbyDebounceTimer?.cancel();
    _busCtrl.removeListener(_onBusStateChanged);
    _navCtrl.removeListener(_onNavChanged);
    super.dispose();
  }

  void _onNavChanged() {
    if (!_mapReady || !mounted) return;
    if (_navCtrl.otpNavigationPolylines.isNotEmpty ||
        _navCtrl.isDrawingNavRoute ||
        _navCtrl.isPlanningRoute) {
      if (_followedBusLicense != null) {
        setState(() {
          _followedBusLicense = null;
          _lastFollowTarget = null;
        });
      }
    }
    final sig = _polylineSignature(_navCtrl);
    if (sig == 0 || sig == _fittedPolySig) return;
    _fittedPolySig = sig;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refreshMapCamera(fitRoute: true);
    });
  }

  int _polylineSignature(NavigationController nav) {
    if (nav.otpNavigationPolylines.isEmpty) return 0;
    final first = nav.otpNavigationPolylines.first.points;
    final last = nav.otpNavigationPolylines.last.points;
    return Object.hash(
      nav.otpNavigationPolylines.length,
      first.isEmpty ? 0 : first.first.latitude,
      last.isEmpty ? 0 : last.last.longitude,
    );
  }

  void _onMapReady() {
    _mapReady = true;
    _scheduleTileKicks();
  }

  /// TileLayer often skips the first layout (0-size / sheet still closing).
  /// A camera event is required before basemap tiles actually download.
  void _scheduleTileKicks() {
    _tileKickTimer?.cancel();
    void kick({required bool fitRoute}) {
      if (mounted) _refreshMapCamera(fitRoute: fitRoute);
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => kick(fitRoute: true));
    _tileKickTimer = Timer(const Duration(milliseconds: 320), () {
      kick(fitRoute: true);
    });
  }

  void _refreshMapCamera({required bool fitRoute}) {
    if (!_mapReady || !mounted) return;
    _lastCameraEasyRead = EasyReadAccess.enabled(context, listen: false);
    try {
      if (fitRoute) {
        final nav = context.read<NavigationController>();
        final busCtrl = context.read<BusController>();
        final pts = <LatLng>[
          for (final line in nav.otpNavigationPolylines) ...line.points,
        ];
        if (pts.length >= 2) {
          _fittedPolySig = _polylineSignature(nav);
          _mapController.fitCamera(
            CameraFit.bounds(
              bounds: LatLngBounds.fromPoints(pts),
              padding: const EdgeInsets.all(56),
              maxZoom: 16,
            ),
          );
          return;
        }
        if (_lastCameraEasyRead == true) {
          final routePts = _routeFitPoints(busCtrl);
          if (routePts.length >= 2) {
            final cardOpen = _isStopCardVisible(
              busCtrl: busCtrl,
              shouldHideOriginalRoute: false,
            );
            _mapController.fitCamera(
              CameraFit.bounds(
                bounds: LatLngBounds.fromPoints(routePts),
                padding: EdgeInsets.fromLTRB(
                  72,
                  72,
                  72,
                  cardOpen ? 310 : 112,
                ),
                maxZoom: 15,
              ),
            );
            return;
          }
        }
        final selected = busCtrl.getSelectedStopCoordinate();
        if (selected != null) {
          _moveCameraToStop(
            selected,
            zoom: 16.5,
            cardVisible: _isStopCardVisible(
              busCtrl: busCtrl,
              shouldHideOriginalRoute: false,
            ),
            easyRead: _lastCameraEasyRead == true,
          );
          return;
        }
        if (busCtrl.stopsList.isNotEmpty) {
          final validStop = busCtrl.stopsList.firstWhere(
            (s) => s.lat != 0.0 && s.lng != 0.0,
            orElse: () => busCtrl.stopsList.first,
          );
          if (validStop.lat != 0.0 && validStop.lng != 0.0) {
            _nudgeCamera(LatLng(validStop.lat, validStop.lng), 14.5);
            return;
          }
        }
      }
      final cam = _mapController.camera;
      _nudgeCamera(cam.center, cam.zoom);
    } catch (_) {
      // MapController not attached yet.
    }
  }

  /// Stops plus the drawn route, so Easy Read can frame the whole line.
  List<LatLng> _routeFitPoints(BusController busCtrl) {
    return <LatLng>[
      for (final line in busCtrl.gpxRouteLines)
        ...line.where((point) => point.latitude != 0 && point.longitude != 0),
      for (final stop in busCtrl.stopsList)
        if (stop.lat != 0.0 && stop.lng != 0.0) LatLng(stop.lat, stop.lng),
    ];
  }

  /// move() is a no-op when center+zoom are unchanged, so tiles stay blank.
  void _nudgeCamera(LatLng center, double zoom) {
    _mapController.move(center, zoom);
    _mapController.move(center, zoom + 0.02);
    _mapController.move(center, zoom);
  }

  /// Centers [coord] in the visible map area above the stop card when open.
  void _moveCameraToStop(
    LatLng coord, {
    required double zoom,
    required bool cardVisible,
    required bool easyRead,
  }) {
    if (!_mapReady) return;
    LatLng target = coord;
    if (cardVisible) {
      try {
        final projected = _mapController.camera.project(coord, zoom);
        final verticalOffset = easyRead ? 115.0 : 90.0;
        target = _mapController.camera.unproject(
          math.Point<double>(projected.x, projected.y + verticalOffset),
          zoom,
        );
      } catch (_) {
        target = coord;
      }
    }
    _nudgeCamera(target, zoom);
  }

  void _moveToSelectedStop(BusController busCtrl, {bool? cardVisible}) {
    final coord = busCtrl.getSelectedStopCoordinate();
    if (coord != null) {
      final easyRead = EasyReadAccess.enabled(context, listen: false);
      final showCard = cardVisible ?? !_stopCardDismissed;
      _moveCameraToStop(
        coord,
        zoom: 16.5,
        cardVisible: showCard,
        easyRead: easyRead,
      );
    }
  }

  bool _isStopCardVisible({
    required BusController busCtrl,
    required bool shouldHideOriginalRoute,
  }) {
    if (shouldHideOriginalRoute || _stopCardDismissed) return false;
    if (busCtrl.currentRoute.isEmpty) return false;
    return busCtrl.selectedStop != null;
  }

  Bus? _findFollowedBus() {
    final plate = _followedBusLicense;
    if (plate == null) return null;
    for (final bus in _busCtrl.allBusesList) {
      if (bus.busLicense == plate) return bus;
    }
    return null;
  }

  void _startOrToggleFollowBus(Bus bus) {
    final plate = bus.busLicense;
    if (_followedBusLicense == plate) {
      setState(() {
        _followedBusLicense = null;
        _lastFollowTarget = null;
      });
      return;
    }
    setState(() {
      _followedBusLicense = plate;
      _stopCardDismissed = true;
      _lastFollowMoveAt = null;
      _lastFollowTarget = null;
    });
    _syncFollowedBusCamera(force: true);
  }

  void _syncFollowedBusCamera({required bool force}) {
    if (!_mapReady || !mounted || _followedBusLicense == null) return;
    final bus = _findFollowedBus();
    if (bus == null) {
      setState(() {
        _followedBusLicense = null;
        _lastFollowTarget = null;
      });
      return;
    }
    final loc = _busCtrl.snapBusToStop(bus);
    if (loc == null) return;

    final now = DateTime.now();
    if (!force && _lastFollowMoveAt != null) {
      if (now.difference(_lastFollowMoveAt!).inMilliseconds < 220) return;
    }
    if (!force && _lastFollowTarget != null) {
      if (_distanceCalc.as(LengthUnit.Meter, _lastFollowTarget!, loc) < 2.0) {
        return;
      }
    }
    _lastFollowMoveAt = now;
    _lastFollowTarget = loc;
    try {
      final zoom = math.max(_mapController.camera.zoom, 15.5);
      _mapController.move(loc, zoom);
    } catch (_) {
      // MapController not attached yet.
    }
  }

  bool _isUserPanSource(MapEventSource source) {
    return source == MapEventSource.dragStart ||
        source == MapEventSource.onDrag ||
        source == MapEventSource.multiFingerGestureStart ||
        source == MapEventSource.onMultiFinger ||
        source == MapEventSource.flingAnimationController;
  }

  void _openRoutingHistory(NavigationController navCtrl) {
    final parentContext = context;
    final langCtrl = parentContext.read<LanguageController>();
    if (navCtrl.routingHistory.isEmpty) {
      ScaffoldMessenger.of(parentContext).showSnackBar(
        RouteLiquidGlassNavStyle.snackBar(
          context: parentContext,
          content: Text(langCtrl.tr('no_nav_history')),
        ),
      );
      return;
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;

    showModalBottomSheet(
      context: parentContext,
      isScrollControlled: true,
      backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return FractionallySizedBox(
          heightFactor: 0.75,
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.only(top: 16.0, left: 16.0, right: 16.0),
              child: Column(
                children: [
                  Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 20),
                    decoration: BoxDecoration(
                      color: Colors.grey[700],
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  Text(
                    langCtrl.tr('nav_history'),
                    style: const TextStyle(
                      color: Colors.amber,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Expanded(
                    child: ListView.separated(
                      itemCount: navCtrl.routingHistory.length,
                      separatorBuilder: (ctx, i) => Divider(
                        color: isDark
                            ? const Color(0xFF333333)
                            : Colors.grey[300],
                        height: 1,
                      ),
                      itemBuilder: (ctx, i) {
                        final item = navCtrl.routingHistory[i];
                        return ListTile(
                          leading: const Icon(Icons.history, color: Colors.grey),
                          title: Text(
                            '${langCtrl.tr('go_to_dest')}${item['destination']}',
                            style: TextStyle(
                              color: isDark ? Colors.white : Colors.black,
                              fontSize: 15,
                            ),
                          ),
                          subtitle: Text(
                            '${(item['itineraries'] as List).length}${langCtrl.tr('route_plan_count')}',
                            style: const TextStyle(
                              color: Colors.grey,
                              fontSize: 12,
                            ),
                          ),
                          trailing: const Icon(
                            Icons.chevron_right,
                            color: Colors.grey,
                          ),
                          onTap: () {
                            Navigator.pop(sheetContext);
                            navCtrl.setPlanningRoute(true);
                            Future.delayed(
                              const Duration(milliseconds: 350),
                              () {
                                if (parentContext.mounted) {
                                  List<Itinerary> itins =
                                      item['itineraries'] as List<Itinerary>;
                                  // 🌟 呼叫共用工具
                                  RouteResultHelper.showOTPResultBottomSheet(
                                    parentContext,
                                    itins,
                                    item['destination'].toString(),
                                    navCtrl,
                                    langCtrl,
                                  );
                                }
                              },
                            );
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  void _openRoutingPanel(LanguageController langCtrl) {
    final busCtrl = context.read<BusController>();
    if (busCtrl.isSimpleMode) return;
    final navCtrl = context.read<NavigationController>();
    final locCtrl = context.read<LocationController>();
    final parentContext = context;

    bool wasRouteCalculated = false;
    navCtrl.setPlanningRoute(true);

    showModalBottomSheet(
      context: parentContext,
      isScrollControlled: true,
      backgroundColor: Theme.of(parentContext).brightness == Brightness.dark
          ? const Color(0xFF1E1E1E)
          : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(sheetContext).viewInsets.bottom,
        ),
        child: RoutingBottomSheet(
          userLocation: locCtrl.isFollowingUser ? locCtrl.userLocation : null,
          isLocationActive: locCtrl.isFollowingUser,
          customMapStart: busCtrl.customMapStart,
          customMapEnd: busCtrl.customMapEnd,
          onPickOnMap: () {
            Navigator.pop(sheetContext);
            busCtrl.startPickingMapStart();
            navCtrl.clearNavigation();
            navCtrl.setPlanningRoute(true);
          },
          onPickEndOnMap: () {
            Navigator.pop(sheetContext);
            busCtrl.startPickingMapEnd();
            navCtrl.clearNavigation();
            navCtrl.setPlanningRoute(true);
          },
          onRouteCalculated: (itineraries, destination, onlyGhostsLeft) {
            wasRouteCalculated = true;
            Navigator.pop(sheetContext);
            busCtrl.clearCustomMapPoints();
            if (itineraries.isNotEmpty) {
              if (onlyGhostsLeft) {
                ScaffoldMessenger.of(parentContext).showSnackBar(
                  RouteLiquidGlassNavStyle.snackBar(
                    context: parentContext,
                    content: Text(langCtrl.tr('warning_offline')),
                    backgroundColor: Colors.redAccent,
                  ),
                );
              }
              navCtrl.addHistory(itineraries, destination, onlyGhostsLeft);
              Future.delayed(const Duration(milliseconds: 350), () {
                // 🌟 呼叫共用工具
                if (mounted) {
                  RouteResultHelper.showOTPResultBottomSheet(
                    context,
                    itineraries,
                    destination,
                    navCtrl,
                    langCtrl,
                  );
                }
              });
            } else {
              ScaffoldMessenger.of(context).showSnackBar(
                RouteLiquidGlassNavStyle.snackBar(
                  context: context,
                  content: Text(langCtrl.tr('calc_route_failed')),
                ),
              );
              navCtrl.setPlanningRoute(false);
            }
          },
        ),
      ),
    ).whenComplete(() {
      if (!busCtrl.isPickingMapStart &&
          !busCtrl.isPickingMapEnd &&
          !wasRouteCalculated) {
        busCtrl.clearCustomMapPoints();
        navCtrl.setPlanningRoute(false);
      }
    });
  }

  void _handleClose(BuildContext context) {
    final navCtrl = context.read<NavigationController>();
    final busCtrl = context.read<BusController>();
    final isNavigating = navCtrl.otpNavigationPolylines.isNotEmpty ||
        navCtrl.isDrawingNavRoute;
    // Transfer / multi-leg nav: X → 車站 for the selected route tab.
    if (isNavigating && navCtrl.navBusRoutes.isNotEmpty) {
      navCtrl.closeNavMapToStationPage(busCtrl: busCtrl);
      return;
    }
    widget.onClose?.call();
  }

  void _selectStopFromMap(BusStop stop, BusController busCtrl) {
    setState(() {
      _stopCardDismissed = false;
      _openBusLicense = null;
      _followedBusLicense = null;
      _lastFollowTarget = null;
    });
    busCtrl.selectStop(stop.seq);
    busCtrl.fetchBusETA();
    _moveToSelectedStop(busCtrl, cardVisible: true);
  }

  void _jumpToNextAffectedStop(
    List<BusStop> alertStops,
    BusController busCtrl,
  ) {
    if (alertStops.isEmpty) return;
    final target = alertStops[_alertCycleIndex % alertStops.length];
    _alertCycleIndex = (_alertCycleIndex + 1) % alertStops.length;
    _selectStopFromMap(target, busCtrl);
  }

  @override
  Widget build(BuildContext context) {
    final busCtrl = context.watch<BusController>();
    final locCtrl = context.watch<LocationController>();
    final navCtrl = context.watch<NavigationController>();
    final langCtrl = context.watch<LanguageController>();
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final String legPrefixText = langCtrl.currentLanguage == 'en'
        ? 'Leg'
        : (langCtrl.currentLanguage == 'pt' ? 'Etapa' : '第');
    final String legSuffixText = langCtrl.currentLanguage == 'en'
        ? ':'
        : (langCtrl.currentLanguage == 'pt' ? ':' : '程:');
    final String boardPointText = langCtrl.currentLanguage == 'en'
        ? 'Boarding:'
        : (langCtrl.currentLanguage == 'pt' ? 'Embarque:' : '上車點:');
    final String alightPointText = langCtrl.currentLanguage == 'en'
        ? 'Alighting:'
        : (langCtrl.currentLanguage == 'pt' ? 'Saída:' : '落車點:');
    final String stopWordText = langCtrl.currentLanguage == 'en'
        ? 'Stop'
        : (langCtrl.currentLanguage == 'pt' ? 'Paragem' : '站');

    String currentTerminal = busCtrl.currentDirection == 0
        ? busCtrl.outboundTerminal
        : busCtrl.inboundTerminal;
    if (busCtrl.stopsList.isNotEmpty) {
      currentTerminal = busCtrl.stopsList.last
          .getLocalizedName(langCtrl.currentLanguage)
          .replaceAll(RegExp(r'[\(（].*?[\)）]'), '')
          .trim();
    }

    final bool isNavigating = navCtrl.otpNavigationPolylines.isNotEmpty ||
        navCtrl.isDrawingNavRoute;
    final bool isPicking = busCtrl.isPickingMapStart || busCtrl.isPickingMapEnd;
    final bool shouldHideOriginalRoute =
        isNavigating || isPicking || navCtrl.isPlanningRoute;

    LatLng mapCenter = const LatLng(22.1987, 113.5439);
    double initialZoom = 14.5;
    final easyRead = EasyReadAccess.enabled(context);
    if (_mapReady && _lastCameraEasyRead != easyRead) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refreshMapCamera(fitRoute: true);
      });
    }
    if (!shouldHideOriginalRoute) {
      final routePts = _routeFitPoints(busCtrl);
      if (easyRead && routePts.length >= 2) {
        var lat = 0.0;
        var lng = 0.0;
        for (final point in routePts) {
          lat += point.latitude;
          lng += point.longitude;
        }
        mapCenter = LatLng(lat / routePts.length, lng / routePts.length);
        initialZoom = 13;
      } else {
        final selected = busCtrl.getSelectedStopCoordinate();
        if (selected != null) {
          mapCenter = selected;
          initialZoom = 16.5;
        } else if (locCtrl.isFollowingUser && locCtrl.userLocation != null) {
          mapCenter = locCtrl.userLocation!;
        } else if (busCtrl.stopsList.isNotEmpty) {
          final firstValid = busCtrl.stopsList.firstWhere(
            (s) => s.lat != 0.0 && s.lng != 0.0,
            orElse: () => busCtrl.stopsList.first,
          );
          if (firstValid.lat != 0.0) {
            mapCenter = LatLng(firstValid.lat, firstValid.lng);
          }
        }
      }
    } else if (locCtrl.isFollowingUser && locCtrl.userLocation != null) {
      mapCenter = locCtrl.userLocation!;
    }

    int? nearestStopSeq;
    if (!shouldHideOriginalRoute && locCtrl.userLocation != null) {
      nearestStopSeq =
          busCtrl.findNearestStop(locCtrl.userLocation!)?['seq'] as int?;
    }

    final List<BusStop> alertStops = (!shouldHideOriginalRoute &&
            busCtrl.showRouteNotices)
        ? busCtrl.stopsList.where((s) => s.hasAlert).toList()
        : const [];

    final List<Marker> stopMarkers = [];
    if (!shouldHideOriginalRoute) {
      stopMarkers.addAll(
        busCtrl.stopsList.where((s) => s.lat != 0.0).map((stop) {
          final isSelected = stop.seq == busCtrl.selectedStopSeq;
          final hasAlert = busCtrl.showRouteNotices && stop.hasAlert;
          final isNearest = nearestStopSeq != null && stop.seq == nearestStopSeq;
          final double pinSize = isSelected ? 32 : 26;
          final double markerBox = pinSize + 12;

          return Marker(
            point: LatLng(stop.lat, stop.lng),
            width: markerBox,
            height: markerBox,
            alignment: Alignment.center,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => _selectStopFromMap(stop, busCtrl),
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.center,
                children: [
                  if (isNearest)
                    Container(
                      key: ValueKey('stop-nearest-ring-${stop.seq}'),
                      width: pinSize + 8,
                      height: pinSize + 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.green.withValues(alpha: 0.85),
                          width: 2.5,
                        ),
                      ),
                    ),
                  Container(
                    key: ValueKey('stop-pin-${stop.seq}'),
                    width: pinSize,
                    height: pinSize,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: isSelected
                          ? Colors.amber
                          : (hasAlert ? Colors.red.shade50 : Colors.white),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: hasAlert
                            ? Colors.redAccent
                            : const Color.fromARGB(255, 114, 0, 162),
                        width: 2.5,
                      ),
                      boxShadow: const [
                        BoxShadow(color: Colors.black45, blurRadius: 2),
                      ],
                    ),
                    child: Text(
                      '${stop.seq}',
                      style: TextStyle(
                        color: Colors.black,
                        fontSize: isSelected ? 13 : 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  if (hasAlert)
                    Positioned(
                      right: 1,
                      top: 1,
                      child: Container(
                        key: ValueKey('stop-alert-badge-${stop.seq}'),
                        width: 14,
                        height: 14,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: Colors.redAccent,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 1.2),
                        ),
                        child: const Icon(
                          Icons.priority_high,
                          color: Colors.white,
                          size: 9,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        }),
      );
    }

    final double effectiveZoom = _labelZoom ?? initialZoom;
    final List<Marker> stopLabelMarkers = shouldHideOriginalRoute
        ? const []
        : _buildStopNameLabelMarkers(
            busCtrl: busCtrl,
            langCtrl: langCtrl,
            isDark: isDark,
            easyRead: easyRead,
            effectiveZoom: effectiveZoom,
            nearestStopSeq: nearestStopSeq,
          );

    final showLiveArrivals = busCtrl.showLiveArrivals;
    final List<ColoredRouteSegment> congestionSegments = buildCongestionSegments(
      enabled: _showTrafficColors && !shouldHideOriginalRoute && showLiveArrivals,
      isDataStale: busCtrl.isEtaStale || busCtrl.lastEtaFetchFailed,
      routeLines: busCtrl.gpxRouteLines,
      stops: busCtrl.stopsList,
      buses: busCtrl.allBusesList,
    );
    final List<Marker> nearbyMarkers = _buildNearbyStopMarkers(
      busCtrl: busCtrl,
      langCtrl: langCtrl,
      isDark: isDark,
      easyRead: easyRead,
      shouldHideOriginalRoute: shouldHideOriginalRoute,
      effectiveZoom: effectiveZoom,
    );

    var actualMapBusCount = 0;
    if (!shouldHideOriginalRoute && showLiveArrivals) {
      for (final bus in busCtrl.allBusesList) {
        if (busCtrl.snapBusToStop(bus) != null) actualMapBusCount++;
      }
    }

    final List<Marker> extraMarkers = [];
    if (locCtrl.userLocation != null && locCtrl.isFollowingUser) {
      extraMarkers.add(
        Marker(
          point: locCtrl.userLocation!,
          width: 48,
          height: 48,
          child: Transform.rotate(
            angle: locCtrl.userHeading * (math.pi / 180),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned(
                  top: 0,
                  child: Icon(
                    Icons.navigation,
                    color: Colors.blueAccent.shade700,
                    size: 28,
                  ),
                ),
                Container(
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    color: Colors.blueAccent,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 3),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (busCtrl.customMapStart != null) {
      extraMarkers.add(
        Marker(
          point: busCtrl.customMapStart!,
          width: 45,
          height: 45,
          child: const Column(
            children: [Icon(Icons.location_on, color: Colors.green, size: 36)],
          ),
        ),
      );
    }
    if (busCtrl.customMapEnd != null) {
      extraMarkers.add(
        Marker(
          point: busCtrl.customMapEnd!,
          width: 45,
          height: 45,
          child: const Column(
            children: [
              Icon(Icons.location_on, color: Colors.redAccent, size: 36),
            ],
          ),
        ),
      );
    }

    if (navCtrl.navStartPt != null && isNavigating) {
      extraMarkers.add(
        Marker(
          point: navCtrl.navStartPt!,
          width: 28,
          height: 28,
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.green,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 2.5),
            ),
            child: const Text(
              'S',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontSize: 16,
              ),
            ),
          ),
        ),
      );
    }
    if (navCtrl.navEndPt != null && isNavigating) {
      extraMarkers.add(
        Marker(
          point: navCtrl.navEndPt!,
          width: 28,
          height: 28,
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.redAccent,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 2.5),
            ),
            child: const Text(
              'E',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontSize: 16,
              ),
            ),
          ),
        ),
      );
    }

    if (isNavigating &&
        navCtrl.navBusLegsInfo.isNotEmpty &&
        navCtrl.activeBusLegIndex < navCtrl.navBusLegsInfo.length) {
      final RouteLeg currentLeg =
          navCtrl.navBusLegsInfo[navCtrl.activeBusLegIndex];
      extraMarkers.add(
        Marker(
          point: LatLng(currentLeg.fromLat, currentLeg.fromLon),
          width: 34,
          height: 34,
          child: GestureDetector(
            onTap: () {
              ScaffoldMessenger.of(context).showSnackBar(
                RouteLiquidGlassNavStyle.snackBar(
                  context: context,
                  content: Text(
                    currentLeg.boardingStopSeq != null
                        ? '🟢 $boardPointText $stopWordText ${currentLeg.boardingStopSeq} (${currentLeg.fromName})'
                        : '🟢 $boardPointText ${currentLeg.fromName}',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  backgroundColor: Colors.green.shade700,
                ),
              );
            },
            child: Container(
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Colors.green.shade700,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 2.5),
                boxShadow: const [
                  BoxShadow(color: Colors.black45, blurRadius: 4),
                ],
              ),
              child: Text(
                context.read<LanguageController>().tr('badge_board'),
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 12,
                ),
              ),
            ),
          ),
        ),
      );
      extraMarkers.add(
        Marker(
          point: LatLng(currentLeg.toLat, currentLeg.toLon),
          width: 34,
          height: 34,
          child: GestureDetector(
            onTap: () {
              ScaffoldMessenger.of(context).showSnackBar(
                RouteLiquidGlassNavStyle.snackBar(
                  context: context,
                  content: Text(
                    currentLeg.alightStopSeq != null
                        ? '🔴 $alightPointText $stopWordText ${currentLeg.alightStopSeq} (${currentLeg.toName})'
                        : '🔴 $alightPointText ${currentLeg.toName}',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  backgroundColor: Colors.red.shade700,
                ),
              );
            },
            child: Container(
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Colors.red.shade700,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 2.5),
                boxShadow: const [
                  BoxShadow(color: Colors.black45, blurRadius: 4),
                ],
              ),
              child: Text(
                context.read<LanguageController>().tr('badge_alight'),
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 12,
                ),
              ),
            ),
          ),
        ),
      );
    }

    final List<Color> busColors = [
      Colors.orange,
      Colors.greenAccent,
      Colors.purpleAccent,
    ];

    String stopsDisplay =
        '${langCtrl.tr('stops_count')}${busCtrl.stopsList.length}';
    if (isNavigating &&
        navCtrl.navBusLegsInfo.isNotEmpty &&
        navCtrl.activeBusLegIndex < navCtrl.navBusLegsInfo.length) {
      final RouteLeg currentLeg =
          navCtrl.navBusLegsInfo[navCtrl.activeBusLegIndex];
      if (currentLeg.boardingStopSeq != null &&
          currentLeg.alightStopSeq != null) {
        final boardSeq = currentLeg.boardingStopSeq!;
        final alightSeq = currentLeg.alightStopSeq!;
        final rideCount = alightSeq >= boardSeq
            ? alightSeq - boardSeq
            : (busCtrl.stopsList.isNotEmpty
                ? busCtrl.stopsList.length - boardSeq + alightSeq
                : (boardSeq - alightSeq).abs());
        stopsDisplay = '${langCtrl.tr('ride_stops_count')}$rideCount';
      }
    }

    final selectedStop = busCtrl.selectedStop;
    final showStopCard = _isStopCardVisible(
      busCtrl: busCtrl,
      shouldHideOriginalRoute: shouldHideOriginalRoute,
    );
    if (showStopCard && selectedStop != null) {
      _ensureTransferRoutesLoaded(selectedStop, busCtrl, langCtrl);
    }
    final StopArrivalSummary? stopSummary = showStopCard
        ? buildStopArrivalSummary(
            busCtrl,
            langCtrl.tr,
            easyRead: easyRead,
            maxBuses: 3,
          )
        : null;
    final WalkingDistanceEstimate? walkingDistance =
        (showStopCard && selectedStop != null && locCtrl.userLocation != null)
            ? _walkingEstimateForStop(locCtrl.userLocation!, selectedStop, busCtrl)
            : null;
    final followedBus = showLiveArrivals && !shouldHideOriginalRoute
        ? _findFollowedBus()
        : null;
    final showTrafficLegend = _showTrafficColors &&
        !shouldHideOriginalRoute &&
        showLiveArrivals &&
        !busCtrl.isEtaStale &&
        !busCtrl.lastEtaFetchFailed;
    final showNearbyZoomHint = _showNearbyStops &&
        !shouldHideOriginalRoute &&
        effectiveZoom < _nearbyMinZoom;

    return PopScope(
      canPop: widget.onClose == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleClose(context);
      },
      child: Scaffold(
        backgroundColor: isDark ? Colors.black : const Color(0xFFF5F5F7),
        body: Column(
          children: [
            if (widget.onClose != null &&
                (isPicking || busCtrl.currentRoute.isEmpty))
              SafeArea(
                bottom: false,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: IconButton(
                    icon: Icon(
                      Icons.close,
                      color: isDark ? Colors.white : Colors.black,
                    ),
                    onPressed: () => _handleClose(context),
                  ),
                ),
              ),
            if (!isPicking && busCtrl.currentRoute.isNotEmpty)
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ClipRect(
                    child: BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 15.0, sigmaY: 15.0),
                      child: Container(
                        height:
                            MediaQuery.of(context).padding.top + kToolbarHeight,
                        color: isDark
                            ? Colors.black.withValues(alpha: 0.65)
                            : Colors.white.withValues(alpha: 0.7),
                        padding: EdgeInsets.only(
                          top: MediaQuery.of(context).padding.top,
                          left: 16,
                          right: 8,
                        ),
                        alignment: Alignment.center,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  Text(
                                    '${busCtrl.currentRoute} ${langCtrl.tr('direction_to')}',
                                    style: const TextStyle(
                                      color: Colors.amber,
                                      fontSize: 18,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                  Expanded(
                                    child: FitMarqueeText(
                                      ' $currentTerminal',
                                      style: const TextStyle(
                                        color: Colors.amber,
                                        fontSize: 18,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  icon: Icon(
                                    Icons.swap_calls,
                                    color: isDark ? Colors.white : Colors.black,
                                  ),
                                  onPressed: () {
                                    setState(() {
                                      _followedBusLicense = null;
                                      _openBusLicense = null;
                                    });
                                    busCtrl.toggleDirection();
                                    busCtrl.fetchStops();
                                    navCtrl.clearNavigation();
                                  },
                                ),
                                IconButton(
                                  icon: const Icon(
                                    Icons.refresh,
                                    color: Colors.amber,
                                  ),
                                  onPressed: () => busCtrl.fetchBusETA(),
                                ),
                                if (widget.onClose != null)
                                  IconButton(
                                    icon: Icon(
                                      Icons.close,
                                      color:
                                          isDark ? Colors.white : Colors.black,
                                    ),
                                    onPressed: () => _handleClose(context),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Divider(
                    height: 1,
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.1)
                        : Colors.black.withValues(alpha: 0.1),
                  ),
                ],
              ),
            if (navCtrl.navBusRoutes.isNotEmpty && isNavigating)
              Container(
                height: 40,
                color: isDark ? const Color(0xFF2A2A2A) : Colors.grey[200],
                child: ListView.builder(
                  scrollDirection: Axis.horizontal,
                  itemCount: navCtrl.navBusRoutes.length,
                  itemBuilder: (context, index) {
                    final routeName = navCtrl.navBusRoutes[index];
                    final isActive = navCtrl.activeBusLegIndex == index;
                    final tabColor = busColors[index % busColors.length];
                    return InkWell(
                      onTap: () {
                        navCtrl.setActiveBusLeg(index);
                        busCtrl.setRoute(routeName);
                        busCtrl.fetchStops(keepNavigation: true);
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        decoration: BoxDecoration(
                          color: isActive
                              ? tabColor.withValues(alpha: 0.2)
                              : Colors.transparent,
                          border: Border(
                            bottom: BorderSide(
                              color: isActive ? tabColor : Colors.transparent,
                              width: 3,
                            ),
                          ),
                        ),
                        alignment: Alignment.center,
                        child: Row(
                          children: [
                            Icon(
                              Icons.directions_bus,
                              size: 16,
                              color: isActive ? tabColor : Colors.grey,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '$legPrefixText ${index + 1} $legSuffixText $routeName',
                              style: TextStyle(
                                color: isActive ? tabColor : Colors.grey,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            Expanded(
              child: Stack(
                children: [
                  FlutterMap(
                    mapController: _mapController,
                    options: MapOptions(
                      initialCenter: mapCenter,
                      initialZoom: initialZoom,
                      backgroundColor: const Color(0xFFF8F4F0),
                      onMapReady: _onMapReady,
                      onMapEvent: (event) {
                        if (!_mapReady) return;
                        var needsRebuild = false;
                        if (_followedBusLicense != null &&
                            _isUserPanSource(event.source)) {
                          _followedBusLicense = null;
                          _lastFollowTarget = null;
                          needsRebuild = true;
                        }
                        final zoom = _mapController.camera.zoom;
                        final rotation = _mapController.camera.rotation;
                        if (zoom != _labelZoom || rotation != _labelRotation) {
                          _labelZoom = zoom;
                          _labelRotation = rotation;
                          needsRebuild = true;
                        }
                        if (_showNearbyStops &&
                            !shouldHideOriginalRoute &&
                            zoom >= _nearbyMinZoom &&
                            locCtrl.userLocation == null &&
                            (_isUserPanSource(event.source) ||
                                event is MapEventMoveEnd)) {
                          _scheduleNearbyRefresh(
                            center: _mapController.camera.center,
                            excludeRoute: busCtrl.currentRoute,
                          );
                        }
                        if (needsRebuild && mounted) setState(() {});
                      },
                      onTap: (tapPosition, point) {
                        if (_openBusLicense != null || !_stopCardDismissed) {
                          setState(() {
                            _openBusLicense = null;
                            _stopCardDismissed = true;
                          });
                        }
                        if (busCtrl.isPickingMapStart) {
                          busCtrl.setCustomMapStart(point);
                          _openRoutingPanel(langCtrl);
                        } else if (busCtrl.isPickingMapEnd) {
                          busCtrl.setCustomMapEnd(point);
                          _openRoutingPanel(langCtrl);
                        }
                      },
                    ),
                    children: [
                      MapBasemap(
                        onCredit: (credit) {
                          if (!mounted || _tileCredit == credit) return;
                          setState(() => _tileCredit = credit);
                        },
                      ),
                      if (isDark)
                        const IgnorePointer(
                          child: SizedBox.expand(
                            child: ColoredBox(color: Color(0x73000000)),
                          ),
                        ),
                      if (_showWalkRadius && locCtrl.userLocation != null)
                        CircleLayer(
                          circles: [
                            CircleMarker(
                              point: locCtrl.userLocation!,
                              radius: 500,
                              useRadiusInMeter: true,
                              color: Colors.blueAccent.withValues(alpha: 0.06),
                              borderColor:
                                  Colors.blueAccent.withValues(alpha: 0.35),
                              borderStrokeWidth: 1.5,
                            ),
                            CircleMarker(
                              point: locCtrl.userLocation!,
                              radius: 300,
                              useRadiusInMeter: true,
                              color: Colors.blueAccent.withValues(alpha: 0.11),
                              borderColor:
                                  Colors.blueAccent.withValues(alpha: 0.55),
                              borderStrokeWidth: 1.5,
                            ),
                          ],
                        ),
                      if (FeatureFlags.showRouteTrajectory)
                        PolylineLayer(
                          polylines: [
                            if (navCtrl.otpNavigationPolylines.isNotEmpty)
                              ...navCtrl.otpNavigationPolylines
                            else if (!shouldHideOriginalRoute) ...[
                              for (final line in busCtrl.gpxRouteLines)
                                if (line.length >= 2)
                                  Polyline(
                                    points: line,
                                    strokeWidth: 5.0,
                                    color:
                                        const Color.fromARGB(255, 114, 0, 162),
                                  ),
                              for (final seg in congestionSegments)
                                Polyline(
                                  points: seg.points,
                                  strokeWidth: 5.5,
                                  color: seg.color,
                                ),
                            ],
                          ],
                        ),
                      if (nearbyMarkers.isNotEmpty)
                        MarkerLayer(markers: nearbyMarkers),
                      MarkerLayer(markers: stopMarkers),
                      if (stopLabelMarkers.isNotEmpty)
                        MarkerLayer(markers: stopLabelMarkers),
                      _TickingBusLayer(
                        controller: busCtrl,
                        onMotionTick: () => _syncFollowedBusCamera(force: false),
                        buildMarkers: () => _busMarkers(
                          easyRead: easyRead,
                          langCtrl: langCtrl,
                          shouldHideOriginalRoute: shouldHideOriginalRoute,
                        ),
                      ),
                      MarkerLayer(markers: extraMarkers),
                    ],
                  ),
                  Positioned(
                    top: isPicking ? 72 : 8,
                    left: 8,
                    child: MapTileAttribution(credit: _tileCredit),
                  ),
                  if (!isPicking &&
                      (alertStops.isNotEmpty ||
                          followedBus != null ||
                          showTrafficLegend ||
                          showNearbyZoomHint))
                    Positioned(
                      top: 34,
                      left: 12,
                      right: 60,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (alertStops.isNotEmpty)
                            _buildAffectedStopsBanner(
                              alertStops: alertStops,
                              busCtrl: busCtrl,
                              langCtrl: langCtrl,
                              easyRead: easyRead,
                            ),
                          if (alertStops.isNotEmpty && followedBus != null)
                            const SizedBox(height: 6),
                          if (followedBus != null)
                            _buildFollowingBanner(
                              bus: followedBus,
                              busCtrl: busCtrl,
                              langCtrl: langCtrl,
                              isDark: isDark,
                              easyRead: easyRead,
                            ),
                          if (showTrafficLegend) ...[
                            if (alertStops.isNotEmpty || followedBus != null)
                              const SizedBox(height: 6),
                            _buildTrafficLegendPill(
                              langCtrl: langCtrl,
                              isDark: isDark,
                              easyRead: easyRead,
                            ),
                          ],
                          if (showNearbyZoomHint) ...[
                            if (alertStops.isNotEmpty ||
                                followedBus != null ||
                                showTrafficLegend)
                              const SizedBox(height: 6),
                            _buildNearbyZoomHintPill(
                              langCtrl: langCtrl,
                              isDark: isDark,
                              easyRead: easyRead,
                            ),
                          ],
                        ],
                      ),
                    ),
                  if (busCtrl.isPickingMapStart || busCtrl.isPickingMapEnd)
                    Positioned(
                      top: 16,
                      left: 16,
                      right: 16,
                      child: Material(
                        color: busCtrl.isPickingMapStart
                            ? Colors.amber
                            : Colors.redAccent,
                        borderRadius: BorderRadius.circular(8),
                        elevation: 8,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 12,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.touch_app,
                                color: busCtrl.isPickingMapStart
                                    ? Colors.black
                                    : Colors.white,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  busCtrl.isPickingMapStart
                                      ? langCtrl.tr('tap_map_start')
                                      : langCtrl.tr('tap_map_end'),
                                  style: TextStyle(
                                    color: busCtrl.isPickingMapStart
                                        ? Colors.black
                                        : Colors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              InkWell(
                                onTap: () {
                                  busCtrl.cancelMapPicking();
                                  _openRoutingPanel(langCtrl);
                                },
                                child: Icon(
                                  Icons.close,
                                  color: busCtrl.isPickingMapStart
                                      ? Colors.black
                                      : Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  if (navCtrl.isDrawingNavRoute)
                    Container(
                      color: Colors.black54,
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const CircularProgressIndicator(color: Colors.amber),
                            const SizedBox(height: 12),
                            Text(
                              langCtrl.tr('drawing_route'),
                              style: const TextStyle(color: Colors.white),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (busCtrl.isLoadingStops)
                    Container(
                      color: Colors.black54,
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const CircularProgressIndicator(color: Colors.amber),
                            const SizedBox(height: 12),
                            Text(
                              langCtrl.tr('loading_data'),
                              style: const TextStyle(color: Colors.white),
                            ),
                          ],
                        ),
                      ),
                    ),
                  // Bottom-docked controls: FABs + optional stop card + status bar.
                  // Sitting inside one bottom Column prevents any overlap with
                  // the floating nav bar or each other across screen sizes.
                  Positioned(
                    bottom: MediaQuery.paddingOf(context).bottom,
                    left: 0,
                    right: 0,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              if (!isPicking &&
                                  navCtrl.routingHistory.isNotEmpty &&
                                  !busCtrl.isSimpleMode)
                                FloatingActionButton(
                                  heroTag: 'history_fab',
                                  backgroundColor: isDark
                                      ? const Color(0xFF2A2A2A)
                                      : Colors.white,
                                  onPressed: () => _openRoutingHistory(navCtrl),
                                  child: const Icon(
                                    Icons.history,
                                    color: Colors.amber,
                                  ),
                                )
                              else
                                const SizedBox.shrink(),
                              Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (!shouldHideOriginalRoute &&
                                      showLiveArrivals) ...[
                                    FloatingActionButton.small(
                                      key: const ValueKey('traffic-colors-fab'),
                                      heroTag: 'traffic_colors_fab',
                                      tooltip:
                                          langCtrl.tr('map_traffic_toggle'),
                                      backgroundColor: _showTrafficColors
                                          ? Colors.orange.shade700
                                          : (isDark
                                              ? const Color(0xFF2A2A2A)
                                              : Colors.white),
                                      onPressed: () {
                                        setState(() {
                                          _showTrafficColors =
                                              !_showTrafficColors;
                                        });
                                      },
                                      child: Icon(
                                        Icons.traffic,
                                        color: _showTrafficColors
                                            ? Colors.white
                                            : Colors.orange.shade700,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  if (!shouldHideOriginalRoute) ...[
                                    FloatingActionButton.small(
                                      key: const ValueKey('nearby-stops-fab'),
                                      heroTag: 'nearby_stops_fab',
                                      tooltip: langCtrl
                                          .tr('map_nearby_stops_toggle'),
                                      backgroundColor: _showNearbyStops
                                          ? Colors.teal
                                          : (isDark
                                              ? const Color(0xFF2A2A2A)
                                              : Colors.white),
                                      onPressed: () {
                                        final next = !_showNearbyStops;
                                        setState(() {
                                          _showNearbyStops = next;
                                          if (!next) {
                                            _nearbyStops = const [];
                                            _loadingNearbyStops = false;
                                            _lastNearbyKey = '';
                                          }
                                        });
                                        if (next) {
                                          final center = locCtrl.userLocation ??
                                              (_mapReady
                                                  ? _mapController.camera.center
                                                  : mapCenter);
                                          _scheduleNearbyRefresh(
                                            center: center,
                                            excludeRoute: busCtrl.currentRoute,
                                            immediate: true,
                                          );
                                        }
                                      },
                                      child: _showNearbyStops &&
                                              _loadingNearbyStops
                                          ? const SizedBox(
                                              width: 16,
                                              height: 16,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Colors.white,
                                              ),
                                            )
                                          : Icon(
                                              Icons.transfer_within_a_station,
                                              color: _showNearbyStops
                                                  ? Colors.white
                                                  : Colors.teal,
                                            ),
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  if (!shouldHideOriginalRoute &&
                                      busCtrl.stopsList.length >= 2) ...[
                                    FloatingActionButton.small(
                                      key: const ValueKey('progress-strip-fab'),
                                      heroTag: 'progress_strip_fab',
                                      tooltip:
                                          langCtrl.tr('map_progress_toggle'),
                                      backgroundColor: _showProgressStrip
                                          ? Colors.amber
                                          : (isDark
                                              ? const Color(0xFF2A2A2A)
                                              : Colors.white),
                                      onPressed: () {
                                        setState(() {
                                          _showProgressStrip =
                                              !_showProgressStrip;
                                        });
                                      },
                                      child: Icon(
                                        Icons.linear_scale,
                                        color: _showProgressStrip
                                            ? Colors.black
                                            : Colors.amber,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  if (locCtrl.userLocation != null &&
                                      !isPicking &&
                                      (!navCtrl.isPlanningRoute ||
                                          isNavigating)) ...[
                                    FloatingActionButton.small(
                                      key: const ValueKey('walk-radius-fab'),
                                      heroTag: 'walk_radius_fab',
                                      tooltip:
                                          langCtrl.tr('map_walk_radius_toggle'),
                                      backgroundColor: _showWalkRadius
                                          ? Colors.blueAccent
                                          : (isDark
                                              ? const Color(0xFF2A2A2A)
                                              : Colors.white),
                                      onPressed: () {
                                        setState(() {
                                          _showWalkRadius = !_showWalkRadius;
                                        });
                                      },
                                      child: Icon(
                                        Icons.radar,
                                        color: _showWalkRadius
                                            ? Colors.white
                                            : Colors.blueAccent,
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                  ],
                                  if (!shouldHideOriginalRoute &&
                                      busCtrl.selectedStopSeq != null) ...[
                                    FloatingActionButton(
                                      heroTag: 'go_to_stop_fab',
                                      backgroundColor: Colors.white,
                                      onPressed: () {
                                        setState(() {
                                          _stopCardDismissed = false;
                                          _openBusLicense = null;
                                        });
                                        _moveToSelectedStop(
                                          busCtrl,
                                          cardVisible: true,
                                        );
                                      },
                                      child: const Icon(
                                        Icons.pin_drop,
                                        color: Color.fromARGB(255, 114, 0, 162),
                                      ),
                                    ),
                                    if (!isPicking &&
                                        (!navCtrl.isPlanningRoute ||
                                            isNavigating))
                                      const SizedBox(height: 10),
                                  ],
                                  if (!isPicking &&
                                      (!navCtrl.isPlanningRoute ||
                                          isNavigating))
                                    FloatingActionButton(
                                      heroTag: 'gps_fab',
                                      backgroundColor: locCtrl.isFollowingUser
                                          ? Colors.green
                                          : Colors.amber,
                                      onPressed: () =>
                                          GpsService.toggleGpsAndAutoSelectStop(
                                        context,
                                        busCtrl,
                                        locCtrl,
                                      ),
                                      child: locCtrl.isLocating
                                          ? const CircularProgressIndicator(
                                              color: Colors.black,
                                            )
                                          : Icon(
                                              locCtrl.isFollowingUser
                                                  ? Icons.explore
                                                  : Icons.my_location,
                                              color: locCtrl.isFollowingUser
                                                  ? Colors.white
                                                  : Colors.black,
                                            ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        if (showStopCard &&
                            selectedStop != null &&
                            stopSummary != null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                            child: MapStopInfoCard(
                              stop: selectedStop,
                              busCtrl: busCtrl,
                              langCtrl: langCtrl,
                              summary: stopSummary,
                              isDark: isDark,
                              easyRead: easyRead,
                              isNearestStop: nearestStopSeq != null &&
                                  selectedStop.seq == nearestStopSeq,
                              walkingDistance: walkingDistance,
                              transferRoutes: _transferRoutes,
                              isLoadingTransfers: _loadingTransfers,
                              onSelectTransferRoute: (item) => _switchToRoute(
                                item.route,
                                item.dir,
                                item.seq,
                                busCtrl,
                              ),
                              onClose: () {
                                setState(() => _stopCardDismissed = true);
                              },
                              onRefresh: () => busCtrl.fetchBusETA(),
                              onToggleBoarding: () =>
                                  StopAlarmHelper.toggleBoardingAlarm(
                                context,
                                stop: selectedStop,
                                busCtrl: busCtrl,
                                langCtrl: langCtrl,
                              ),
                              onToggleAlighting: () =>
                                  StopAlarmHelper.toggleAlightingAlarm(
                                context,
                                stop: selectedStop,
                                busCtrl: busCtrl,
                                locCtrl: locCtrl,
                                langCtrl: langCtrl,
                                isDark: isDark,
                              ),
                              onToggleFavorite: () =>
                                  busCtrl.toggleFavorite(busCtrl.currentRoute),
                              onOpenTimetable: () {
                                if (!FeatureFlags.showTimetable) return;
                                unawaited(
                                  TimetableDialog.show(
                                    context,
                                    route: busCtrl.currentRoute,
                                    direction: busCtrl.currentDirection,
                                  ),
                                );
                              },
                              onOpenWarning: () =>
                                  StopWarningHelper.openStopWarning(
                                context,
                                stop: selectedStop,
                                busCtrl: busCtrl,
                                cache: _stopWarningCache,
                              ),
                            ),
                          ),
                        if (_showProgressStrip &&
                            !shouldHideOriginalRoute &&
                            !isPicking &&
                            busCtrl.stopsList.length >= 2)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                            child: MapRouteProgressStrip(
                              stops: busCtrl.stopsList,
                              buses: busCtrl.allBusesList,
                              selectedStopSeq: busCtrl.selectedStopSeq,
                              boardingStopSeq: busCtrl.boardingStopSeq,
                              alightingStopSeq: busCtrl.alightingStopSeq,
                              showLiveArrivals: showLiveArrivals,
                              showRouteNotices: busCtrl.showRouteNotices,
                              isDark: isDark,
                              easyRead: easyRead,
                              langCode: langCtrl.currentLanguage,
                              onSelectStop: (stop) =>
                                  _selectStopFromMap(stop, busCtrl),
                              onCollapse: () {
                                setState(() => _showProgressStrip = false);
                              },
                            ),
                          ),
                        if (!isPicking &&
                            (!navCtrl.isPlanningRoute || isNavigating))
                          _buildBottomInfoBar(
                            busCtrl: busCtrl,
                            langCtrl: langCtrl,
                            isDark: isDark,
                            showLiveArrivals: showLiveArrivals,
                            stopsDisplay: stopsDisplay,
                            actualMapBusCount: actualMapBusCount,
                          ),
                      ],
                    ),
                  ),
                  Positioned(
                    top: 60,
                    right: 16,
                    child: StreamBuilder(
                      stream: _mapController.mapEventStream,
                      builder: (context, snapshot) {
                        final double rotation = _mapController.camera.rotation;
                        if (rotation == 0.0) return const SizedBox.shrink();

                        return Material(
                          elevation: 4,
                          shape: const CircleBorder(),
                          color:
                              isDark ? const Color(0xFF2A2A2A) : Colors.white,
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: () {
                              _mapController.rotate(0.0);
                            },
                            child: Container(
                              padding: const EdgeInsets.all(8),
                              child: Transform.rotate(
                                angle: -rotation * (math.pi / 180),
                                child: const Icon(
                                  Icons.navigation,
                                  color: Color.fromARGB(255, 255, 68, 68),
                                  size: 24,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  WalkingDistanceEstimate? _walkingEstimateForStop(
    LatLng userLocation,
    BusStop stop,
    BusController busCtrl,
  ) {
    final coord = busCtrl.resolveStopCoordinate(stop);
    if (coord == null) return null;
    return computeWalkingDistance(userLocation, coord);
  }

  Widget _buildAffectedStopsBanner({
    required List<BusStop> alertStops,
    required BusController busCtrl,
    required LanguageController langCtrl,
    required bool easyRead,
  }) {
    return Material(
      key: const ValueKey('map-affected-stops-banner'),
      color: Colors.red.shade700.withValues(alpha: 0.92),
      borderRadius: BorderRadius.circular(20),
      elevation: 4,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _jumpToNextAffectedStop(alertStops, busCtrl),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: easyRead ? 14 : 10,
            vertical: easyRead ? 8 : 5,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.warning_amber_rounded,
                color: Colors.white,
                size: 16,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  langCtrl
                      .tr('map_affected_stops')
                      .replaceAll('@count', '${alertStops.length}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: easyRead ? 14 : 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFollowingBanner({
    required Bus bus,
    required BusController busCtrl,
    required LanguageController langCtrl,
    required bool isDark,
    required bool easyRead,
  }) {
    final relation = computeBusToSelectedStop(busCtrl, bus);
    final statusLine = _formatBusRelationLine(relation, langCtrl.tr);
    return Material(
      key: const ValueKey('map-following-banner'),
      color: isDark
          ? const Color(0xE6222226)
          : Colors.white.withValues(alpha: 0.95),
      borderRadius: BorderRadius.circular(14),
      elevation: 5,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.amber, width: 1.5),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.gps_fixed, color: Colors.amber, size: 16),
            const SizedBox(width: 6),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    langCtrl
                        .tr('map_following_banner')
                        .replaceAll('@plate', bus.busLicense),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isDark ? Colors.white : Colors.black87,
                      fontSize: easyRead ? 14 : 12,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  if (statusLine.isNotEmpty)
                    Text(
                      statusLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: isDark
                            ? Colors.amber.shade200
                            : Colors.orange.shade800,
                        fontSize: easyRead ? 13 : 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            InkWell(
              key: const ValueKey('map-stop-follow-btn'),
              onTap: () {
                setState(() {
                  _followedBusLicense = null;
                  _lastFollowTarget = null;
                });
              },
              borderRadius: BorderRadius.circular(10),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.amber.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  langCtrl.tr('map_stop_following'),
                  style: TextStyle(
                    color: isDark ? Colors.amber : Colors.orange.shade900,
                    fontSize: easyRead ? 13 : 11,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _scheduleNearbyRefresh({
    required LatLng center,
    required String excludeRoute,
    bool immediate = false,
  }) {
    final key =
        '${(center.latitude * 1000).round()}_${(center.longitude * 1000).round()}_${excludeRoute.toUpperCase()}';
    if (!immediate && key == _lastNearbyKey) return;
    _nearbyDebounceTimer?.cancel();
    if (immediate) {
      unawaited(
        _refreshNearbyStops(
          center: center,
          excludeRoute: excludeRoute,
          key: key,
        ),
      );
    } else {
      _nearbyDebounceTimer = Timer(const Duration(milliseconds: 350), () {
        if (!mounted || !_showNearbyStops) return;
        unawaited(
          _refreshNearbyStops(
            center: center,
            excludeRoute: excludeRoute,
            key: key,
          ),
        );
      });
    }
  }

  Future<void> _refreshNearbyStops({
    required LatLng center,
    required String excludeRoute,
    required String key,
  }) async {
    _lastNearbyKey = key;
    if (mounted) {
      setState(() => _loadingNearbyStops = true);
    }
    final list = await BusApiService.fetchNearbyStops(
      lat: center.latitude,
      lng: center.longitude,
      radius: 500,
      excludeRoute: excludeRoute,
    );
    if (!mounted || !_showNearbyStops || _lastNearbyKey != key) return;
    setState(() {
      _nearbyStops = list;
      _loadingNearbyStops = false;
    });
  }

  void _ensureTransferRoutesLoaded(
    BusStop stop,
    BusController busCtrl,
    LanguageController langCtrl,
  ) {
    final cleanCode = stop.code.trim().toUpperCase();
    if (cleanCode.isEmpty) {
      if (_lastTransferKey.isNotEmpty || _transferRoutes.isNotEmpty) {
        _lastTransferKey = '';
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          setState(() {
            _transferRoutes = const [];
            _loadingTransfers = false;
          });
        });
      }
      return;
    }
    final key =
        '$cleanCode|${busCtrl.currentRoute.toUpperCase()}|${langCtrl.currentLanguage}';
    if (key == _lastTransferKey) return;
    _lastTransferKey = key;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || _lastTransferKey != key) return;
      setState(() {
        _loadingTransfers = true;
        _transferRoutes = const [];
      });
      final routes = await BusApiService.fetchStopRoutes(
        cleanCode,
        includeEta: true,
        lang: langCtrl.currentLanguage,
        excludeRoute: busCtrl.currentRoute,
      );
      if (!mounted || _lastTransferKey != key) return;
      setState(() {
        _transferRoutes = routes;
        _loadingTransfers = false;
      });
    });
  }

  void _switchToRoute(
    String route,
    int dir,
    int? targetSeq,
    BusController busCtrl,
  ) {
    final cleanRoute = route.trim().toUpperCase();
    if (cleanRoute.isEmpty) return;
    setState(() {
      _followedBusLicense = null;
      _openBusLicense = null;
      _lastFollowTarget = null;
      _stopCardDismissed = false;
      _lastTransferKey = '';
      _transferRoutes = const [];
      _loadingTransfers = false;
      _lastNearbyKey = '';
    });
    busCtrl.currentDirection = dir;
    busCtrl.setRoute(cleanRoute);
    if (targetSeq != null && targetSeq > 0) {
      busCtrl.selectedStopSeq = targetSeq;
    }
    _navCtrl.clearNavigation();
    unawaited(busCtrl.fetchStops());
  }

  List<Marker> _buildNearbyStopMarkers({
    required BusController busCtrl,
    required LanguageController langCtrl,
    required bool isDark,
    required bool easyRead,
    required bool shouldHideOriginalRoute,
    required double effectiveZoom,
  }) {
    if (!_showNearbyStops ||
        shouldHideOriginalRoute ||
        effectiveZoom < _nearbyMinZoom ||
        _nearbyStops.isEmpty) {
      return const [];
    }

    final currentCodes = busCtrl.stopsList
        .map((s) => s.code.trim().toUpperCase())
        .where((c) => c.isNotEmpty)
        .toSet();
    final double pinSize = easyRead ? 26 : 22;

    return _nearbyStops
        .where((s) => !currentCodes.contains(s.code.trim().toUpperCase()))
        .map((stop) {
          return Marker(
            point: LatLng(stop.lat, stop.lng),
            width: pinSize + 8,
            height: pinSize + 8,
            alignment: Alignment.center,
            child: GestureDetector(
              key: ValueKey('nearby-stop-${stop.code}'),
              onTap: () => _showNearbyStopSheet(
                stop,
                busCtrl,
                langCtrl,
                isDark,
                easyRead,
              ),
              child: Container(
                width: pinSize,
                height: pinSize,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Colors.teal.shade600,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 2),
                  boxShadow: const [
                    BoxShadow(color: Colors.black38, blurRadius: 3),
                  ],
                ),
                child: Icon(
                  Icons.directions_bus,
                  color: Colors.white,
                  size: easyRead ? 14 : 12,
                ),
              ),
            ),
          );
        })
        .toList(growable: false);
  }

  void _showNearbyStopSheet(
    NearbyStopInfo stop,
    BusController busCtrl,
    LanguageController langCtrl,
    bool isDark,
    bool easyRead,
  ) {
    final tr = langCtrl.tr;
    final localizedName = stop.getLocalizedName(langCtrl.currentLanguage);
    showModalBottomSheet(
      context: context,
      backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            key: const ValueKey('nearby-stop-sheet'),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade600,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.teal.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        stop.code,
                        style: TextStyle(
                          color: isDark ? Colors.tealAccent : Colors.teal.shade800,
                          fontSize: easyRead ? 13 : 11.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        localizedName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isDark ? Colors.white : Colors.black87,
                          fontSize: easyRead ? 18 : 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    Text(
                      '${stop.distance}m',
                      style: TextStyle(
                        color: isDark ? Colors.white60 : Colors.black54,
                        fontSize: easyRead ? 13 : 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '${tr('map_nearby_stop_routes')} · ${tr('map_switch_route_hint')}',
                  style: TextStyle(
                    color: isDark ? Colors.white60 : Colors.black54,
                    fontSize: easyRead ? 13 : 11.5,
                  ),
                ),
                const SizedBox(height: 12),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 240),
                  child: SingleChildScrollView(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: stop.routes.map((item) {
                        return ActionChip(
                          key: ValueKey('nearby-route-${item.route}-${item.dir}'),
                          avatar: const Icon(
                            Icons.directions_bus,
                            size: 16,
                            color: Colors.amber,
                          ),
                          backgroundColor: isDark
                              ? const Color(0xFF2C2C30)
                              : const Color(0xFFF3F4F6),
                          label: Text(
                            item.direction.isNotEmpty
                                ? '${item.route} → ${item.direction}'
                                : item.route,
                            style: TextStyle(
                              color: isDark ? Colors.white : Colors.black87,
                              fontSize: easyRead ? 14 : 12.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          onPressed: () {
                            Navigator.pop(sheetCtx);
                            _switchToRoute(
                              item.route,
                              item.dir,
                              item.seq,
                              busCtrl,
                            );
                          },
                        );
                      }).toList(growable: false),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildTrafficLegendPill({
    required LanguageController langCtrl,
    required bool isDark,
    required bool easyRead,
  }) {
    final tr = langCtrl.tr;
    final textColor = isDark ? Colors.white : Colors.black87;
    return Material(
      key: const ValueKey('map-traffic-legend'),
      color: isDark
          ? const Color(0xD91E1E22)
          : Colors.white.withValues(alpha: 0.92),
      borderRadius: BorderRadius.circular(14),
      elevation: 3,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: easyRead ? 12 : 9,
          vertical: easyRead ? 6 : 4,
        ),
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 2,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.traffic, size: 13, color: Colors.orange),
                const SizedBox(width: 4),
                Text(
                  tr('map_traffic_legend'),
                  style: TextStyle(
                    color: textColor,
                    fontSize: easyRead ? 12 : 10.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            _legendDot(const Color(0xFF22C55E), '≥18', textColor, easyRead),
            _legendDot(
              Colors.orangeAccent,
              tr('map_traffic_slow'),
              textColor,
              easyRead,
            ),
            _legendDot(
              Colors.redAccent,
              tr('map_traffic_congested'),
              textColor,
              easyRead,
            ),
          ],
        ),
      ),
    );
  }

  Widget _legendDot(Color color, String label, Color textColor, bool easyRead) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 3),
        Text(
          label,
          style: TextStyle(
            color: textColor,
            fontSize: easyRead ? 11.5 : 10,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }

  Widget _buildNearbyZoomHintPill({
    required LanguageController langCtrl,
    required bool isDark,
    required bool easyRead,
  }) {
    return Material(
      key: const ValueKey('map-nearby-zoom-hint'),
      color: isDark
          ? const Color(0xD91E1E22)
          : Colors.white.withValues(alpha: 0.92),
      borderRadius: BorderRadius.circular(14),
      elevation: 3,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: easyRead ? 12 : 9,
          vertical: easyRead ? 6 : 4,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.zoom_in, size: 14, color: Colors.teal),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                langCtrl.tr('map_nearby_zoom_hint'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: isDark ? Colors.white : Colors.black87,
                  fontSize: easyRead ? 12.5 : 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomInfoBar({
    required BusController busCtrl,
    required LanguageController langCtrl,
    required bool isDark,
    required bool showLiveArrivals,
    required String stopsDisplay,
    required int actualMapBusCount,
  }) {
    final tr = langCtrl.tr;
    final age = busCtrl.etaAgeSeconds;
    final failed = busCtrl.lastEtaFetchFailed;
    final stale = busCtrl.isEtaStale;

    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 15.0, sigmaY: 15.0),
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: isDark
                  ? [
                      Colors.black.withValues(alpha: 0.7),
                      Colors.black.withValues(alpha: 0.5),
                    ]
                  : [
                      Colors.white.withValues(alpha: 0.6),
                      Colors.white.withValues(alpha: 0.4),
                    ],
            ),
            border: Border(
              top: BorderSide(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.15)
                    : Colors.white.withValues(alpha: 0.8),
                width: 1.0,
              ),
            ),
          ),
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showLiveArrivals) ...[
                Wrap(
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 14,
                  runSpacing: 2,
                  children: [
                    Text(
                      stopsDisplay,
                      style: TextStyle(
                        color: isDark ? Colors.white : Colors.black87,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    Text(
                      '${tr('operating_buses')}${busCtrl.allBusesList.length}${tr('map_showing')}$actualMapBusCount)',
                      style: const TextStyle(
                        color: Colors.amber,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (busCtrl.stopsList.isEmpty && !busCtrl.isLoadingStops)
                      InkWell(
                        onTap: () => busCtrl.fetchStops(),
                        child: Text(
                          tr('click_retry'),
                          style: const TextStyle(
                            color: Colors.amber,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                _buildBottomFreshnessLine(
                  busCtrl: busCtrl,
                  tr: tr,
                  isDark: isDark,
                  age: age,
                  failed: failed,
                  stale: stale,
                ),
              ] else
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      stopsDisplay,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: isDark ? Colors.white : Colors.black87,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      tr('realtime_pending'),
                      textAlign: TextAlign.center,
                      softWrap: true,
                      style: TextStyle(
                        color: isDark ? Colors.grey[300] : Colors.grey[800],
                        fontSize: 13,
                        height: 1.35,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (busCtrl.stopsList.isEmpty && !busCtrl.isLoadingStops)
                      InkWell(
                        onTap: () => busCtrl.fetchStops(),
                        child: Text(
                          tr('click_retry'),
                          style: const TextStyle(
                            color: Colors.amber,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomFreshnessLine({
    required BusController busCtrl,
    required String Function(String) tr,
    required bool isDark,
    required int? age,
    required bool failed,
    required bool stale,
  }) {
    final Color color;
    final String text;
    if (failed) {
      color = Colors.redAccent;
      text = age != null
          ? tr('map_refresh_failed_stale').replaceAll('@secs', '$age')
          : tr('map_refresh_failed');
    } else if (stale && age != null) {
      color = isDark ? Colors.orangeAccent : Colors.orange.shade800;
      text = tr('map_data_stale').replaceAll('@secs', '$age');
    } else if (age != null) {
      color = isDark ? Colors.white60 : Colors.black54;
      text =
          '${tr('map_updated_ago').replaceAll('@secs', '$age')} · ${tr('map_next_refresh').replaceAll('@secs', '${busCtrl.countdownSeconds}')}';
    } else {
      color = isDark ? Colors.white60 : Colors.black54;
      text = tr('map_next_refresh')
          .replaceAll('@secs', '${busCtrl.countdownSeconds}');
    }

    return Row(
      key: const ValueKey('map-freshness-bar'),
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (failed || stale) ...[
          Icon(
            failed ? Icons.cloud_off : Icons.warning_amber_rounded,
            size: 13,
            color: color,
          ),
          const SizedBox(width: 4),
        ],
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: color,
              fontSize: 11,
              fontWeight: (failed || stale) ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
        if (failed || stale) ...[
          const SizedBox(width: 8),
          InkWell(
            key: const ValueKey('map-freshness-retry'),
            onTap: () => busCtrl.fetchBusETA(),
            child: Text(
              tr('map_retry'),
              style: const TextStyle(
                color: Colors.amber,
                fontSize: 11,
                fontWeight: FontWeight.w800,
                decoration: TextDecoration.underline,
              ),
            ),
          ),
        ],
      ],
    );
  }

  /// Builds zoom-aware, rotation-upright stop name labels with greedy
  /// screen-space collision avoidance so labels never crowd the map or buses.
  List<Marker> _buildStopNameLabelMarkers({
    required BusController busCtrl,
    required LanguageController langCtrl,
    required bool isDark,
    required bool easyRead,
    required double effectiveZoom,
    required int? nearestStopSeq,
  }) {
    final validStops = busCtrl.stopsList
        .where((s) => s.lat != 0.0 && s.lng != 0.0)
        .toList();
    if (validStops.isEmpty) return const [];

    final selectedSeq = busCtrl.selectedStopSeq;
    final minZoom = easyRead ? _easyReadLabelMinZoom : _normalLabelMinZoom;
    final showAllAtZoom = effectiveZoom >= minZoom;

    final candidates = <BusStop>[];
    if (!showAllAtZoom) {
      for (final stop in validStops) {
        if (stop.seq == selectedSeq) candidates.add(stop);
      }
    } else {
      candidates.addAll(validStops);
    }
    if (candidates.isEmpty) return const [];

    int priorityOf(BusStop s) {
      if (s.seq == selectedSeq) return 0;
      if ((busCtrl.showRouteNotices && s.hasAlert) ||
          (nearestStopSeq != null && s.seq == nearestStopSeq)) {
        return 1;
      }
      if (selectedSeq != null && (s.seq - selectedSeq).abs() <= 3) return 2;
      return 3;
    }

    candidates.sort((a, b) {
      final pa = priorityOf(a);
      final pb = priorityOf(b);
      if (pa != pb) return pa.compareTo(pb);
      return a.seq.compareTo(b.seq);
    });

    final occupied = <Rect>[];
    if (_mapReady && busCtrl.showLiveArrivals) {
      try {
        for (final bus in busCtrl.allBusesList) {
          final loc = busCtrl.snapBusToStop(bus);
          if (loc == null) continue;
          final pt = _mapController.camera.latLngToScreenPoint(loc);
          occupied.add(
            Rect.fromCenter(
              center: Offset(pt.x, pt.y),
              width: easyRead ? 64 : 48,
              height: easyRead ? 64 : 48,
            ),
          );
        }
      } catch (_) {
        // Ignore if camera is not yet laid out.
      }
    }

    final maxLabelWidth = easyRead ? 152.0 : 122.0;
    final labelHeight = easyRead ? 26.0 : 21.0;
    final markers = <Marker>[];

    for (final stop in candidates) {
      final isSelected = stop.seq == selectedSeq;
      final name = stop.getLocalizedName(langCtrl.currentLanguage).trim();
      if (name.isEmpty) continue;

      final pinSize = isSelected ? 32.0 : 26.0;
      final markerHeight = pinSize + labelHeight * 2 + 12;

      if (_mapReady && !isSelected) {
        try {
          final pt = _mapController.camera
              .latLngToScreenPoint(LatLng(stop.lat, stop.lng));
          final rect = Rect.fromCenter(
            center: Offset(pt.x, pt.y + pinSize / 2 + labelHeight / 2 + 4),
            width: maxLabelWidth + 6,
            height: labelHeight + 6,
          );
          if (occupied.any((box) => box.overlaps(rect))) {
            continue;
          }
          occupied.add(rect);
        } catch (_) {
          // Allow rendering if screen projection isn't ready yet.
        }
      } else if (_mapReady && isSelected) {
        try {
          final pt = _mapController.camera
              .latLngToScreenPoint(LatLng(stop.lat, stop.lng));
          occupied.add(
            Rect.fromCenter(
              center: Offset(pt.x, pt.y + pinSize / 2 + labelHeight / 2 + 4),
              width: maxLabelWidth + 8,
              height: labelHeight + 8,
            ),
          );
        } catch (_) {}
      }

      final hasAlert = busCtrl.showRouteNotices && stop.hasAlert;
      markers.add(
        Marker(
          point: LatLng(stop.lat, stop.lng),
          width: maxLabelWidth,
          height: markerHeight,
          alignment: Alignment.center,
          rotate: true,
          child: IgnorePointer(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Container(
                key: ValueKey('stop-label-${stop.seq}'),
                padding: EdgeInsets.symmetric(
                  horizontal: easyRead ? 7 : 6,
                  vertical: easyRead ? 3 : 2,
                ),
                decoration: BoxDecoration(
                  color: isSelected
                      ? (isDark
                          ? const Color(0xEB222018)
                          : const Color(0xF5FFF8E1))
                      : (isDark
                          ? const Color(0xD91A1A1D)
                          : const Color(0xEBFFFFFF)),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: hasAlert
                        ? Colors.redAccent
                        : (isSelected
                            ? Colors.amber
                            : (isDark ? Colors.white24 : Colors.black26)),
                    width: isSelected ? 1.4 : 0.9,
                  ),
                  boxShadow: const [
                    BoxShadow(color: Colors.black26, blurRadius: 2),
                  ],
                ),
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: isDark ? Colors.white : Colors.black87,
                    fontSize: easyRead ? 12.5 : 10.5,
                    fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                    height: 1.15,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return markers;
  }

  String _formatBusRelationLine(
    BusToStopRelation? relation,
    String Function(String) tr,
  ) {
    if (relation == null) return '';
    if (relation.hasPassed) return tr('map_bus_passed_selected');
    if (relation.atSelectedStop) return tr('map_bus_at_selected');
    if (relation.estimatedMinutes != null) {
      return tr('map_bus_to_selected_stops_mins')
          .replaceAll('@stops', '${relation.stopsAway}')
          .replaceAll('@mins', '${relation.estimatedMinutes}');
    }
    return tr('map_bus_to_selected_stops')
        .replaceAll('@stops', '${relation.stopsAway}');
  }

  ({double width, double height}) _measureBusTab({
    required String plate,
    required String middle,
    required String speed,
    required String nearLine,
    required String toSelectedLine,
    required String followLabel,
    required bool atStop,
    required bool easyRead,
  }) {
    final lines = <({String text, TextStyle style})>[
      (text: plate, style: _BusPin.plateStyle(easyRead)),
      if (middle.isNotEmpty)
        (text: middle, style: _BusPin.middleStyle(easyRead, atStop)),
      (text: speed, style: _BusPin.speedStyle(easyRead)),
      if (nearLine.isNotEmpty)
        (text: nearLine, style: _BusPin.detailStyle(easyRead)),
      if (toSelectedLine.isNotEmpty)
        (text: toSelectedLine, style: _BusPin.selectedInfoStyle(easyRead)),
    ];
    var width = 0.0;
    var height = 0.0;
    for (final line in lines) {
      final painter = TextPainter(
        text: TextSpan(text: line.text, style: line.style),
        textDirection: TextDirection.ltr,
        // The tab paints with no text scaling, so 1.35 does not stack on the
        // Easy Read font sizes.
        textScaler: TextScaler.noScaling,
        maxLines: 3,
      )..layout(maxWidth: _BusPin.tabTextMaxWidth);
      if (painter.width > width) width = painter.width;
      height += painter.height;
      painter.dispose();
    }
    final followPainter = TextPainter(
      text: TextSpan(text: followLabel, style: _BusPin.followStyle(easyRead)),
      textDirection: TextDirection.ltr,
      textScaler: TextScaler.noScaling,
      maxLines: 1,
    )..layout(maxWidth: _BusPin.tabTextMaxWidth);
    final followBtnWidth = followPainter.width + (easyRead ? 46.0 : 40.0);
    if (followBtnWidth > width) width = followBtnWidth;
    final followBtnHeight = easyRead ? 32.0 : 26.0;
    followPainter.dispose();

    if (lines.length > 1) height += (lines.length - 1) * 2;
    height += 6 + followBtnHeight;
    // Extra slack covers font leading that TextPainter measures short of the
    // painted paragraph, so the tab is not clipped or flexed past its box.
    return (
      width: math.min(width + 24, _BusPin.tabTextMaxWidth + 24),
      height: height + 40,
    );
  }

  List<Marker> _busMarkers({
    required bool easyRead,
    required LanguageController langCtrl,
    required bool shouldHideOriginalRoute,
  }) {
    if (shouldHideOriginalRoute || !_busCtrl.showLiveArrivals) return const [];
    final drawn = <({Bus bus, LatLng loc, bool atStop})>[];
    for (final bus in _busCtrl.allBusesList) {
      final loc = _busCtrl.snapBusToStop(bus);
      if (loc == null) continue;
      drawn.add((bus: bus, loc: loc, atStop: _busCtrl.hasVisuallyArrived(bus)));
    }
    final mapRotation = _mapReady ? _mapController.camera.rotation : 0.0;
    final isStale = _busCtrl.isEtaStale;
    final markers = <Marker>[];
    for (final item in drawn) {
      final speedLabel = '${_busCtrl.displaySpeedKmh(item.bus).toInt()}km/h';
      final headingName = item.atStop
          ? ''
          : _busHeadingStopName(
              _busCtrl,
              item.bus,
              false,
              langCtrl.currentLanguage,
            );
      final middle = item.atStop
          ? approachingStatus(
              easyRead: easyRead,
              stopsAway: 0,
              estimatedMins: 0,
              tr: langCtrl.tr,
            )
          : headingName.isEmpty
              ? ''
              : '${langCtrl.tr('direction_to')} $headingName';

      final currentStopName = _busCurrentStopName(
        _busCtrl,
        item.bus,
        langCtrl.currentLanguage,
      );
      final nearLine = currentStopName.isEmpty
          ? ''
          : langCtrl.tr('map_bus_near_stop').replaceAll('@stop', currentStopName);
      final relation = computeBusToSelectedStop(_busCtrl, item.bus);
      final toSelectedLine = _formatBusRelationLine(relation, langCtrl.tr);
      final isFollowed = _followedBusLicense == item.bus.busLicense;
      final followLabel = isFollowed
          ? langCtrl.tr('map_stop_following')
          : langCtrl.tr('map_follow_bus');

      final iconColor = item.atStop ? Colors.orangeAccent : Colors.amber;
      final open = _openBusLicense == item.bus.busLicense;
      final tab = _measureBusTab(
        plate: item.bus.busLicense,
        middle: middle,
        speed: speedLabel,
        nearLine: nearLine,
        toSelectedLine: toSelectedLine,
        followLabel: followLabel,
        atStop: item.atStop,
        easyRead: easyRead,
      );
      final bearing =
          _busTravelBearing(_busCtrl, item.bus, item.loc, item.atStop);
      final chevronRadians = bearing == null
          ? null
          : busChevronRadians(
              bearingDegrees: bearing,
              mapRotationDegrees: mapRotation,
            );
      final hit = _BusPin.hitFor(easyRead);
      final tabCenter = busMarkerTabCenter(
        easyRead: easyRead,
        iconSize: hit,
        tabWidth: tab.width,
        tabHeight: tab.height,
        gap: _BusPin.gap,
        chevronRadians: chevronRadians,
      );
      final markerWidth =
          open ? math.max(hit, (tabCenter.dx.abs() + tab.width / 2) * 2) : hit;
      final markerHeight = open
          ? math.max(hit, (tabCenter.dy.abs() + tab.height / 2) * 2)
          : hit;
      markers.add(
        Marker(
          point: item.loc,
          width: markerWidth,
          height: markerHeight,
          alignment: Alignment.center,
          rotate: true,
          child: _BusPin(
            plate: item.bus.busLicense,
            middle: middle,
            speed: speedLabel,
            nearLine: nearLine,
            toSelectedLine: toSelectedLine,
            followLabel: followLabel,
            isFollowed: isFollowed,
            isStale: isStale,
            atStop: item.atStop,
            iconColor: iconColor,
            open: open,
            easyRead: easyRead,
            tabWidth: tab.width,
            tabHeight: tab.height,
            chevronRadians: chevronRadians,
            onTap: () {
              setState(() {
                final willOpen = _openBusLicense != item.bus.busLicense;
                _openBusLicense = willOpen ? item.bus.busLicense : null;
                if (willOpen) {
                  _stopCardDismissed = true;
                }
              });
            },
            onToggleFollow: () => _startOrToggleFollowBus(item.bus),
          ),
        ),
      );
    }
    return markers;
  }

  double? _busTravelBearing(
    BusController busCtrl,
    Bus bus,
    LatLng loc,
    bool atStop,
  ) {
    final index =
        busCtrl.stopsList.indexWhere((s) => s.seq == bus.currentStopSeq);
    if (index < 0) return null;
    final stops = busCtrl.stopsList;
    final route = busCtrl.gpxRoutePoints;
    LatLng? stopAt(int i) {
      if (i < 0 || i >= stops.length) return null;
      final stop = stops[i];
      if (stop.lat == 0.0 || stop.lng == 0.0) return null;
      return LatLng(stop.lat, stop.lng);
    }

    final next = stopAt(index + 1);
    final here = stopAt(index);
    if (next != null && here != null) {
      return busTravelBearingDegrees(
        position: loc,
        nextStop: next,
        route: routeSlice(route, here, next),
      );
    }
    final prev = stopAt(index - 1);
    if (prev != null && here != null) {
      final span = routeSlice(route, prev, here);
      final from = span.length >= 2 ? span[span.length - 2] : prev;
      return busTravelBearingDegrees(
        position: from,
        nextStop: here,
        route: const [],
      );
    }
    return null;
  }
}

String _busCurrentStopName(BusController busCtrl, Bus bus, String lang) {
  if (bus.currentStopSeq <= 0 || busCtrl.stopsList.isEmpty) return '';
  final index =
      busCtrl.stopsList.indexWhere((s) => s.seq == bus.currentStopSeq);
  if (index < 0) return '';
  return busCtrl.stopsList[index]
      .getLocalizedName(lang)
      .replaceAll(RegExp(r'[\(（].*?[\)）]'), '')
      .trim();
}

String _busHeadingStopName(
  BusController busCtrl,
  Bus bus,
  bool arrived,
  String lang,
) {
  if (bus.currentStopSeq <= 0 || busCtrl.stopsList.isEmpty) return '';
  final index =
      busCtrl.stopsList.indexWhere((s) => s.seq == bus.currentStopSeq);
  if (index < 0) return '';
  final target =
      arrived || index + 1 >= busCtrl.stopsList.length ? index : index + 1;
  return busCtrl.stopsList[target]
      .getLocalizedName(lang)
      .replaceAll(RegExp(r'[\(（].*?[\)）]'), '')
      .trim();
}

class _BusPin extends StatelessWidget {
  static const hit = 44.0;
  static const easyScale = 1.3;
  static const gap = 6.0;
  static const tabTextMaxWidth = 200.0;
  static const speedColor = Color.fromARGB(255, 114, 0, 162);

  final String plate;
  final String middle;
  final String speed;
  final String nearLine;
  final String toSelectedLine;
  final String followLabel;
  final bool isFollowed;
  final bool isStale;
  final bool atStop;
  final Color iconColor;
  final bool open;
  final bool easyRead;
  final double tabWidth;
  final double tabHeight;
  final double? chevronRadians;
  final VoidCallback onTap;
  final VoidCallback onToggleFollow;

  const _BusPin({
    required this.plate,
    required this.middle,
    required this.speed,
    required this.nearLine,
    required this.toSelectedLine,
    required this.followLabel,
    required this.isFollowed,
    required this.isStale,
    required this.atStop,
    required this.iconColor,
    required this.open,
    required this.easyRead,
    required this.tabWidth,
    required this.tabHeight,
    required this.chevronRadians,
    required this.onTap,
    required this.onToggleFollow,
  });

  static double hitFor(bool easyRead) => hit * (easyRead ? easyScale : 1);

  static double _font(double base, bool easyRead) =>
      base * (easyRead ? easyScale : 1);

  static TextStyle plateStyle(bool easyRead) => TextStyle(
        fontSize: _font(13, easyRead),
        fontWeight: FontWeight.w800,
        height: 1.15,
        color: Colors.black87,
      );

  static TextStyle middleStyle(bool easyRead, bool atStop) => TextStyle(
        fontSize: _font(12, easyRead),
        fontWeight: FontWeight.w700,
        height: 1.2,
        color: atStop ? Colors.deepOrange : Colors.black87,
      );

  static TextStyle speedStyle(bool easyRead) => TextStyle(
        fontSize: _font(12, easyRead),
        fontWeight: FontWeight.w600,
        height: 1.2,
        color: speedColor,
      );

  static TextStyle detailStyle(bool easyRead) => TextStyle(
        fontSize: _font(11, easyRead),
        fontWeight: FontWeight.w500,
        height: 1.2,
        color: Colors.black54,
      );

  static TextStyle selectedInfoStyle(bool easyRead) => TextStyle(
        fontSize: _font(11, easyRead),
        fontWeight: FontWeight.w700,
        height: 1.2,
        color: Colors.orange.shade800,
      );

  static TextStyle followStyle(bool easyRead) => TextStyle(
        fontSize: _font(11, easyRead),
        fontWeight: FontWeight.w800,
        height: 1.1,
        color: Colors.black87,
      );

  @override
  Widget build(BuildContext context) {
    final iconHit = hitFor(easyRead);
    final tabCenter = busMarkerTabCenter(
      easyRead: easyRead,
      iconSize: iconHit,
      tabWidth: tabWidth,
      tabHeight: tabHeight,
      gap: gap,
      chevronRadians: chevronRadians,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;
        final width = constraints.maxWidth;
        return Stack(
          fit: StackFit.expand,
          children: [
            if (open)
              Positioned(
                left: width / 2 + tabCenter.dx - tabWidth / 2,
                top: height / 2 + tabCenter.dy - tabHeight / 2,
                width: tabWidth,
                height: tabHeight,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {},
                  child: Align(
                    alignment: Alignment.center,
                    child: _tab(context),
                  ),
                ),
              ),
            Positioned(
              left: (width - iconHit) / 2,
              top: (height - iconHit) / 2,
              width: iconHit,
              height: iconHit,
              child: _icon(iconHit),
            ),
          ],
        );
      },
    );
  }

  Widget _tab(BuildContext context) {
    final media = MediaQuery.of(context);
    return MediaQuery(
      data: media.copyWith(textScaler: TextScaler.noScaling),
      child: Container(
        key: ValueKey('bus-tab-$plate'),
        width: tabWidth,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: isFollowed
              ? Border.all(color: Colors.amber, width: 1.8)
              : null,
          boxShadow: const [
            BoxShadow(
              color: Colors.black26,
              blurRadius: 3,
              offset: Offset(0, 1),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(plate, textAlign: TextAlign.center, style: plateStyle(easyRead)),
            if (middle.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                middle,
                textAlign: TextAlign.center,
                softWrap: true,
                style: middleStyle(easyRead, atStop),
              ),
            ],
            const SizedBox(height: 2),
            Text(speed, textAlign: TextAlign.center, style: speedStyle(easyRead)),
            if (nearLine.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                nearLine,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: detailStyle(easyRead),
              ),
            ],
            if (toSelectedLine.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                toSelectedLine,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: selectedInfoStyle(easyRead),
              ),
            ],
            const SizedBox(height: 6),
            GestureDetector(
              key: ValueKey('bus-follow-btn-$plate'),
              onTap: onToggleFollow,
              child: Container(
                height: easyRead ? 30 : 24,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: isFollowed
                      ? Colors.amber
                      : Colors.amber.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.amber.shade700, width: 1),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      isFollowed ? Icons.gps_off : Icons.gps_fixed,
                      size: easyRead ? 15 : 12,
                      color: Colors.black87,
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        followLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: followStyle(easyRead),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _icon(double iconHit) {
    final scale = easyRead ? easyScale : 1.0;
    return Opacity(
      opacity: isStale ? 0.55 : 1.0,
      child: SizedBox(
        key: ValueKey('bus-hit-$plate'),
        width: iconHit,
        height: iconHit,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (isFollowed)
                Container(
                  width: 36 * scale,
                  height: 36 * scale,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.amber.withValues(alpha: 0.25),
                    border: Border.all(color: Colors.amber, width: 2),
                  ),
                ),
              Icon(Icons.directions_bus, size: 30 * scale, color: Colors.white),
              Icon(Icons.directions_bus, size: 26 * scale, color: iconColor),
              if (chevronRadians != null)
                Transform.rotate(
                  key: ValueKey('bus-chevron-$plate'),
                  angle: chevronRadians!,
                  child: SizedBox(
                    width: iconHit,
                    height: iconHit,
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: Icon(
                        Icons.navigation,
                        size: 18 * scale,
                        color: iconColor,
                        shadows: const [
                          Shadow(color: Colors.white, blurRadius: 3),
                          Shadow(color: Colors.black54, blurRadius: 1),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
