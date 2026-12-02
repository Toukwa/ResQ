import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../services/theme_service.dart';
import 'display_settings.dart';
import 'edge_marker_layer.dart';
import 'place_lookup.dart';

/// Small map of the incident with nearby named places (gas stations, cafés, barangay
/// halls…) plotted around it, plus a list with distance and direction for each.
/// Tapping a place in the list highlights it on the map.
class NearbyLandmarksCard extends StatefulWidget {
  final LatLng point;
  final Future<PlaceInfo> info;
  final int maxListed;

  /// Custom pin for the incident (e.g. its type icon); a red "!" dot when null.
  final Widget? incidentMarker;
  final double mapHeight;

  const NearbyLandmarksCard({
    super.key,
    required this.point,
    required this.info,
    this.maxListed = 6,
    this.incidentMarker,
    this.mapHeight = 170,
  });

  @override
  State<NearbyLandmarksCard> createState() => _NearbyLandmarksCardState();
}

class _NearbyLandmarksCardState extends State<NearbyLandmarksCard> {
  final _map = MapController();
  int? _picked;

  @override
  Widget build(BuildContext context) {
    final ts = ThemeService.instance;
    return Container(
      decoration: BoxDecoration(
        color: ts.isDark ? const Color(0xFF1E293B) : ThemeService.instance.subtleBackground,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: ts.isDark ? const Color(0xFF334155) : ThemeService.instance.borderColor),
      ),
      clipBehavior: Clip.antiAlias,
      child: FutureBuilder<PlaceInfo>(
        future: widget.info,
        builder: (context, snap) {
          final all = snap.data?.landmarks ?? const <Landmark>[];
          final list = all.take(widget.maxListed).toList();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                child: Row(
                  children: [
                    Icon(Icons.place_rounded, size: 14, color: ts.textSecondary),
                    const SizedBox(width: 4),
                    Text('Nearby landmarks', style: TextStyle(fontSize: 10, color: ts.textSecondary)),
                    const Spacer(),
                    if (snap.connectionState != ConnectionState.done)
                      const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2))
                    else
                      Text('within ${PlaceLookup.distance(350)}', style: TextStyle(fontSize: 10, color: ts.textMuted)),
                  ],
                ),
              ),
              SizedBox(
                height: widget.mapHeight,
                child: FlutterMap(
                  mapController: _map,
                  options: MapOptions(
                    initialCenter: widget.point,
                    initialZoom: 17,
                    interactionOptions: const InteractionOptions(flags: InteractiveFlag.drag | InteractiveFlag.pinchZoom | InteractiveFlag.scrollWheelZoom),
                  ),
                  children: [
                    TileLayer(
                      urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                      userAgentPackageName: 'com.resq.admin.dashboard',
                      tileBuilder: DisplaySettings.mapTileBuilder,
                    ),
                    EdgeMarkerLayer(markers: [
                      for (var i = 0; i < list.length; i++)
                        Marker(
                          point: list[i].point,
                          width: _picked == i ? 34 : 26,
                          height: _picked == i ? 34 : 26,
                          child: Tooltip(
                            message: '${list[i].name} (${list[i].kind})',
                            child: GestureDetector(
                              onTap: () => setState(() => _picked = i),
                              child: Container(
                                decoration: BoxDecoration(
                                  color: list[i].color,
                                  shape: BoxShape.circle,
                                  border: Border.all(color: Colors.white, width: 2),
                                  boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.3), blurRadius: 3)],
                                ),
                                child: Icon(list[i].icon, size: _picked == i ? 18 : 14, color: Colors.white),
                              ),
                            ),
                          ),
                        ),
                      // The incident itself
                      Marker(
                        point: widget.point,
                        width: widget.incidentMarker == null ? 30 : 60,
                        height: widget.incidentMarker == null ? 30 : 60,
                        child: widget.incidentMarker ?? Container(
                          decoration: BoxDecoration(
                            color: const Color(0xFFDC2626),
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 3),
                            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 4)],
                          ),
                          child: const Icon(Icons.priority_high_rounded, size: 16, color: Colors.white),
                        ),
                      ),
                    ]),
                  ],
                ),
              ),
              if (snap.connectionState == ConnectionState.done && list.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text('No named places found nearby.', style: TextStyle(fontSize: 12, color: ts.textSecondary)),
                ),
              for (var i = 0; i < list.length; i++)
                InkWell(
                  onTap: () {
                    setState(() => _picked = i);
                    _map.move(list[i].point, 17.5);
                  },
                  child: Container(
                    color: _picked == i ? list[i].color.withValues(alpha: 0.1) : null,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    child: Row(
                      children: [
                        Icon(list[i].icon, size: 16, color: list[i].color),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text.rich(
                            TextSpan(children: [
                              TextSpan(
                                text: list[i].name,
                                style: TextStyle(fontWeight: FontWeight.bold, color: ts.textPrimary),
                              ),
                              TextSpan(text: '  ${list[i].kind}', style: TextStyle(color: ts.textMuted)),
                            ]),
                            style: const TextStyle(fontSize: 12),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text(
                          '${PlaceLookup.distance(list[i].meters)} ${list[i].direction}',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: ts.textSecondary),
                        ),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 4),
            ],
          );
        },
      ),
    );
  }
}
