import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../services/theme_service.dart';
import 'display_settings.dart';
import 'incident_format.dart';

/// Map pill to step through incidents ("‹ 3 of 7 ›"). Each step moves the map to that
/// incident. When a new report comes in, the map jumps to it and the pager points at it.
class IncidentPager extends StatefulWidget {
  /// Incidents shown on the map (each needs latitude / longitude).
  final List<dynamic> incidents;
  final MapController mapController;

  /// False until the first load finishes, so the starting list isn't treated as "new".
  final bool loaded;
  final double zoom;

  const IncidentPager({
    super.key,
    required this.incidents,
    required this.mapController,
    required this.loaded,
    this.zoom = 16.5,
  });

  @override
  State<IncidentPager> createState() => _IncidentPagerState();
}

class _IncidentPagerState extends State<IncidentPager> {
  int _index = -1;
  Set<String>? _known; // ids seen after the first load

  static String _id(dynamic i) => i is Map ? '${i['Req_ID'] ?? i['id']}' : '';

  static LatLng? _point(dynamic i) {
    if (i is! Map) return null;
    final lat = double.tryParse('${i['latitude'] ?? i['Latitude']}');
    final lng = double.tryParse('${i['longitude'] ?? i['Longitude']}');
    return lat == null || lng == null ? null : LatLng(lat, lng);
  }

  List<dynamic> get _items => widget.incidents.where((i) => _point(i) != null).toList();

  @override
  void initState() {
    super.initState();
    if (widget.loaded) _known = widget.incidents.map(_id).toSet();
  }

  @override
  void didUpdateWidget(IncidentPager old) {
    super.didUpdateWidget(old);
    final ids = widget.incidents.map(_id).toSet();
    if (!widget.loaded) return;
    if (_known == null) {
      _known = ids; // first load: just remember what's already there
      return;
    }
    final items = _items;
    final fresh = items.indexWhere((i) => !_known!.contains(_id(i)));
    _known = ids;
    if (fresh != -1 && DisplaySettings.autoCenterOnIncident.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _go(fresh);
      });
    } else if (_index >= items.length) {
      _index = items.isEmpty ? -1 : items.length - 1;
    }
  }

  void _go(int index) {
    final items = _items;
    if (items.isEmpty) return;
    final i = index % items.length;
    final p = _point(items[i]);
    if (p == null) return;
    setState(() => _index = i < 0 ? i + items.length : i);
    try {
      widget.mapController.move(p, widget.zoom);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    if (items.isEmpty) return const SizedBox.shrink();
    final ts = ThemeService.instance;
    final current = _index >= 0 && _index < items.length ? items[_index] : null;
    final label = current == null
        ? '${items.length} incident${items.length == 1 ? '' : 's'}'
        : '${_index + 1} of ${items.length}';
    final style = current == null ? null : emergencyTypeStyle(current);

    Widget arrow(IconData icon, String tip, VoidCallback onTap) => Tooltip(
          message: tip,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: Padding(padding: const EdgeInsets.all(6), child: Icon(icon, size: 22, color: ts.textPrimary)),
          ),
        );

    return Material(
      color: ts.cardBackground.withValues(alpha: 0.95),
      elevation: 3,
      shape: const StadiumBorder(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            arrow(Icons.chevron_left_rounded, 'Previous incident', () => _go(_index <= 0 ? items.length - 1 : _index - 1)),
            if (style != null) ...[
              Icon(style['icon'] as IconData, size: 16, color: style['color'] as Color),
              const SizedBox(width: 6),
            ],
            InkWell(
              onTap: () => _go(_index < 0 ? 0 : _index),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                child: Text(label, style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: ts.textPrimary)),
              ),
            ),
            arrow(Icons.chevron_right_rounded, 'Next incident', () => _go(_index + 1)),
          ],
        ),
      ),
    );
  }
}
