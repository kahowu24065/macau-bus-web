import 'dart:ui';

import 'package:flutter/material.dart';

import '../../models/bus.dart';
import '../../models/bus_stop.dart';

/// Compact, collapsible horizontal route progress strip docked at the bottom of [MapScreen].
///
/// Renders every stop in order as a tappable node with distinct colors for:
/// - Selected stop (amber)
/// - Boarding alarm stop (green)
/// - Alighting alarm stop (blue)
/// - Stop with active alert (red border)
/// Live bus positions appear as compact bus badges aligned above their current stop node.
class MapRouteProgressStrip extends StatefulWidget {
  const MapRouteProgressStrip({
    super.key,
    required this.stops,
    required this.buses,
    required this.selectedStopSeq,
    required this.boardingStopSeq,
    required this.alightingStopSeq,
    required this.showLiveArrivals,
    required this.showRouteNotices,
    required this.isDark,
    required this.easyRead,
    required this.langCode,
    required this.onSelectStop,
    required this.onCollapse,
  });

  final List<BusStop> stops;
  final List<Bus> buses;
  final int? selectedStopSeq;
  final int? boardingStopSeq;
  final int? alightingStopSeq;
  final bool showLiveArrivals;
  final bool showRouteNotices;
  final bool isDark;
  final bool easyRead;
  final String langCode;
  final ValueChanged<BusStop> onSelectStop;
  final VoidCallback onCollapse;

  @override
  State<MapRouteProgressStrip> createState() => _MapRouteProgressStripState();
}

class _MapRouteProgressStripState extends State<MapRouteProgressStrip> {
  final ScrollController _scrollController = ScrollController();

  double get _itemWidth => widget.easyRead ? 64.0 : 52.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToSelected(animate: false));
  }

  @override
  void didUpdateWidget(covariant MapRouteProgressStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedStopSeq != widget.selectedStopSeq ||
        oldWidget.stops.length != widget.stops.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToSelected(animate: true));
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToSelected({required bool animate}) {
    if (!mounted || !_scrollController.hasClients) return;
    final seq = widget.selectedStopSeq;
    if (seq == null) return;
    final idx = widget.stops.indexWhere((s) => s.seq == seq);
    if (idx < 0) return;
    final viewport = _scrollController.position.viewportDimension;
    final maxExtent = _scrollController.position.maxScrollExtent;
    final target = ((idx * _itemWidth) - (viewport / 2) + (_itemWidth / 2))
        .clamp(0.0, maxExtent);
    if (animate) {
      _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    } else {
      _scrollController.jumpTo(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.stops.isEmpty) return const SizedBox.shrink();

    final busCountBySeq = <int, int>{};
    if (widget.showLiveArrivals) {
      for (final bus in widget.buses) {
        final seq = bus.currentStopSeq;
        if (seq >= 1) {
          busCountBySeq[seq] = (busCountBySeq[seq] ?? 0) + 1;
        }
      }
    }

    final stripHeight = widget.easyRead ? 74.0 : 62.0;
    final lineColor = widget.isDark
        ? Colors.white.withValues(alpha: 0.22)
        : Colors.black.withValues(alpha: 0.16);

    return ClipRRect(
      key: const ValueKey('map-route-progress-strip'),
      borderRadius: BorderRadius.circular(14),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Container(
          height: stripHeight,
          decoration: BoxDecoration(
            color: widget.isDark
                ? const Color(0xE018181A)
                : const Color(0xEEFFFFFF),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: widget.isDark
                  ? Colors.white.withValues(alpha: 0.16)
                  : Colors.black.withValues(alpha: 0.10),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: ListView.builder(
                  controller: _scrollController,
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  itemCount: widget.stops.length,
                  itemBuilder: (context, index) {
                    final stop = widget.stops[index];
                    final isFirst = index == 0;
                    final isLast = index == widget.stops.length - 1;
                    final isSelected = widget.selectedStopSeq == stop.seq;
                    final isBoarding = widget.boardingStopSeq == stop.seq;
                    final isAlighting = widget.alightingStopSeq == stop.seq;
                    final hasAlert = widget.showRouteNotices && stop.hasAlert;
                    final busCount = busCountBySeq[stop.seq] ?? 0;

                    Color nodeFill;
                    Color nodeText;
                    if (isSelected) {
                      nodeFill = Colors.amber;
                      nodeText = Colors.black;
                    } else if (isBoarding) {
                      nodeFill = Colors.green;
                      nodeText = Colors.white;
                    } else if (isAlighting) {
                      nodeFill = Colors.blueAccent;
                      nodeText = Colors.white;
                    } else {
                      nodeFill = widget.isDark
                          ? const Color(0xFF2C2C30)
                          : const Color(0xFFEAECEF);
                      nodeText = widget.isDark ? Colors.white : Colors.black87;
                    }

                    final nodeSize = isSelected
                        ? (widget.easyRead ? 26.0 : 22.0)
                        : (widget.easyRead ? 22.0 : 18.0);
                    final stopName = stop.getLocalizedName(widget.langCode);

                    return InkWell(
                      key: ValueKey('progress-stop-${stop.seq}'),
                      onTap: () => widget.onSelectStop(stop),
                      child: SizedBox(
                        width: _itemWidth,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            // Top row: live bus badge if >=1 bus at/leaving this stop
                            SizedBox(
                              height: widget.easyRead ? 18 : 15,
                              child: busCount > 0
                                  ? Container(
                                      key: ValueKey('progress-bus-${stop.seq}'),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 4,
                                        vertical: 1,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.amber.shade700,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                            Icons.directions_bus,
                                            size: 10,
                                            color: Colors.black,
                                          ),
                                          if (busCount > 1)
                                            Text(
                                              '$busCount',
                                              style: const TextStyle(
                                                fontSize: 9,
                                                fontWeight: FontWeight.w800,
                                                color: Colors.black,
                                              ),
                                            ),
                                        ],
                                      ),
                                    )
                                  : null,
                            ),
                            // Middle row: connecting track + stop node circle
                            SizedBox(
                              height: widget.easyRead ? 28 : 24,
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Container(
                                          height: 2.5,
                                          color: isFirst
                                              ? Colors.transparent
                                              : lineColor,
                                        ),
                                      ),
                                      Expanded(
                                        child: Container(
                                          height: 2.5,
                                          color: isLast
                                              ? Colors.transparent
                                              : lineColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                  Container(
                                    width: nodeSize,
                                    height: nodeSize,
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: nodeFill,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: hasAlert
                                            ? Colors.redAccent
                                            : (isSelected
                                                ? const Color.fromARGB(
                                                    255, 114, 0, 162)
                                                : Colors.transparent),
                                        width: hasAlert || isSelected ? 2 : 0,
                                      ),
                                    ),
                                    child: Text(
                                      '${stop.seq}',
                                      style: TextStyle(
                                        color: nodeText,
                                        fontSize: widget.easyRead ? 11 : 9.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            // Bottom row: abbreviated stop name
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 2),
                              child: Text(
                                stopName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: widget.easyRead ? 10.5 : 9,
                                  fontWeight: isSelected
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: isSelected
                                      ? (widget.isDark
                                          ? Colors.amber
                                          : const Color.fromARGB(
                                              255, 114, 0, 162))
                                      : (widget.isDark
                                          ? Colors.white70
                                          : Colors.black54),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              IconButton(
                key: const ValueKey('progress-strip-collapse'),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                icon: Icon(
                  Icons.keyboard_arrow_down,
                  size: 18,
                  color: widget.isDark ? Colors.white70 : Colors.black54,
                ),
                onPressed: widget.onCollapse,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
