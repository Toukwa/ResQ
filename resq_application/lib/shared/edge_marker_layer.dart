import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

/// A [MarkerLayer] that also pins every off-screen marker to the map's edge, like a game
/// radar: a small badge with the marker's own icon and an arrow pointing toward it.
/// Tapping a badge moves the map to that marker.
class EdgeMarkerLayer extends StatelessWidget {
  final List<Marker> markers;
  const EdgeMarkerLayer({super.key, required this.markers});

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        MarkerLayer(markers: markers),
        EdgeIndicators(markers: markers),
      ],
    );
  }
}

/// Only the edge badges, for layers that draw their own markers (e.g. AnimatedMarkerLayer).
class EdgeIndicators extends StatelessWidget {
  final List<Marker> markers;
  const EdgeIndicators({super.key, required this.markers});

  static const double _badge = 34;
  static const double _margin = 26;

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final size = camera.nonRotatedSize;
    if (size.width < _margin * 3 || size.height < _margin * 3) return const SizedBox.shrink();
    final center = size.center(Offset.zero);
    final halfW = size.width / 2 - _margin;
    final halfH = size.height / 2 - _margin;

    final badges = <Widget>[];
    for (final m in markers) {
      final p = camera.latLngToScreenOffset(m.point);
      final inside = p.dx >= 0 && p.dx <= size.width && p.dy >= 0 && p.dy <= size.height;
      if (inside) continue;

      // Slide from the centre toward the marker until it meets the inset edge
      final d = p - center;
      if (d.dx == 0 && d.dy == 0) continue;
      final scale = math.min(
        d.dx == 0 ? double.infinity : halfW / d.dx.abs(),
        d.dy == 0 ? double.infinity : halfH / d.dy.abs(),
      );
      final pos = center + d * scale;
      final angle = math.atan2(d.dy, d.dx);

      badges.add(Positioned(
        left: pos.dx - _badge / 2,
        top: pos.dy - _badge / 2,
        child: _EdgeBadge(
          angle: angle,
          onTap: () => _focus(context, m.point),
          child: m.child,
        ),
      ));
    }
    if (badges.isEmpty) return const SizedBox.shrink();
    return SizedBox.fromSize(size: size, child: Stack(clipBehavior: Clip.none, children: badges));
  }

  void _focus(BuildContext context, LatLng point) {
    try {
      final controller = MapController.of(context);
      controller.move(point, MapCamera.of(context).zoom);
    } catch (_) {}
  }
}

class _EdgeBadge extends StatelessWidget {
  final double angle;
  final VoidCallback onTap;
  final Widget child;
  const _EdgeBadge({required this.angle, required this.onTap, required this.child});

  @override
  Widget build(BuildContext context) {
    const s = EdgeIndicators._badge;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: s,
        height: s,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            // Arrow just outside the badge, pointing at the marker
            Transform.translate(
              offset: Offset(math.cos(angle) * (s / 2 + 5), math.sin(angle) * (s / 2 + 5)),
              child: Transform.rotate(
                angle: angle,
                child: Icon(Icons.play_arrow_rounded, size: 16, color: dark ? Colors.white : const Color(0xFF0F172A)),
              ),
            ),
            Container(
              width: s,
              height: s,
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: (dark ? const Color(0xFF1F2937) : const Color(0xFFFBFBFC)).withValues(alpha: 0.92),
                shape: BoxShape.circle,
                boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.3), blurRadius: 4)],
              ),
              // The marker's own look, shrunk; its own taps are off so the badge tap wins
              child: IgnorePointer(child: FittedBox(child: child)),
            ),
          ],
        ),
      ),
    );
  }
}
