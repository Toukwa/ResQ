import 'package:flutter/material.dart';

import 'iriga_address.dart';
import 'place_lookup.dart';

/// Barangay saved on an incident ("barangay" / "Barangay"), matched to the official list.
String? savedBarangay(Map item) => IrigaAddress.match('${item['barangay'] ?? item['Barangay'] ?? ''}');

/// One-line location for an incident: "Brgy. San Roque, Iriga City · near Iriga City Hall (80 m)".
/// Works outside Iriga too ("Brgy. Sta. Cruz, Nabua").
/// Shows the saved barangay straight away, then fills in the looked-up barangay
/// (when none was saved), the street, and the nearest landmark.
class PlaceLabel extends StatelessWidget {
  final Map item;
  final TextStyle? style;
  final int maxLines;
  final bool showStreet;

  const PlaceLabel(this.item, {super.key, this.style, this.maxLines = 1, this.showStreet = false});

  static double? _num(dynamic v) => double.tryParse('${v ?? ''}');

  /// Text for [item] with whatever [info] adds (null while loading).
  static String text(Map item, PlaceInfo? info, {bool showStreet = false, bool showLandmark = true}) {
    // City from the lookup; until then (or offline) assume Iriga, where the saved barangay is from
    final city = info?.city ?? 'Iriga City';
    final outside = !city.toLowerCase().contains('iriga');
    // A saved barangay is an Iriga one, so it only applies when the spot is in Iriga
    final brgy = (outside ? null : savedBarangay(item)) ?? info?.barangay;
    final parts = <String>[
      if (showStreet && info?.street != null) info!.street!,
      if (brgy != null) 'Brgy. $brgy',
      city,
    ];
    final near = !showLandmark || info == null || info.landmarks.isEmpty ? null : info.landmarks.first;
    return '${parts.join(', ')}${near == null ? '' : ' · near ${near.name} (${PlaceLookup.distance(near.meters)})'}';
  }

  @override
  Widget build(BuildContext context) {
    final lat = _num(item['latitude'] ?? item['Latitude']);
    final lng = _num(item['longitude'] ?? item['Longitude']);
    if (lat == null || lng == null) {
      return Text(text(item, null), style: style, maxLines: maxLines, overflow: TextOverflow.ellipsis);
    }
    return FutureBuilder<PlaceInfo>(
      future: PlaceLookup.at(lat, lng),
      builder: (context, snap) => Text(
        text(item, snap.data, showStreet: showStreet),
        style: style,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}
