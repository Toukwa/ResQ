import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import 'iriga_address.dart';

/// A named place near an incident (gas station, café, barangay hall…).
class Landmark {
  final String name;
  final String kind; // plain label, e.g. "Gas station"
  final IconData icon;
  final Color color;
  final LatLng point;
  final double meters;
  final String direction; // "N", "SE"… from the incident to the place

  const Landmark(this.name, this.kind, this.icon, this.color, this.point, this.meters, this.direction);

  /// "Petron Gas Station · 120 m NE"
  String get summary => '$name · ${PlaceLookup.distance(meters)} $direction';
}

/// What's known about where an incident is.
class PlaceInfo {
  final String? barangay;
  final String? street;
  final String? city; // city / town it falls in, e.g. "Iriga City", "Nabua"
  final List<Landmark> landmarks; // nearest first
  const PlaceInfo({this.barangay, this.street, this.city, this.landmarks = const []});
}

/// Looks up the barangay, street and nearby named places for a point, using
/// OpenStreetMap (Nominatim for the address, Overpass for the places).
/// Results are kept per point, so each incident is looked up once.
class PlaceLookup {
  static final _cache = <String, Future<PlaceInfo>>{};
  static const _radius = 350; // metres around the incident

  static Future<PlaceInfo> at(double lat, double lng) {
    final key = '${lat.toStringAsFixed(5)},${lng.toStringAsFixed(5)}';
    return _cache.putIfAbsent(key, () async {
      final results = await Future.wait([_address(lat, lng), _places(lat, lng)]);
      final addr = results[0] as ({String? barangay, String? street, String? city});
      final info = PlaceInfo(
        barangay: addr.barangay,
        street: addr.street,
        city: addr.city,
        landmarks: results[1] as List<Landmark>,
      );
      // Don't keep an empty answer (likely offline); try again next time
      if (info.barangay == null && info.street == null && info.city == null && info.landmarks.isEmpty) _cache.remove(key);
      return info;
    });
  }

  static Future<({String? barangay, String? street, String? city})> _address(double lat, double lng) async {
    try {
      final res = await http
          .get(
            Uri.parse(
              'https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=$lat&lon=$lng&zoom=18&addressdetails=1',
            ),
            headers: {'User-Agent': 'ResQ-Iriga/1.0'},
          )
          .timeout(const Duration(seconds: 8));
      final address = (jsonDecode(res.body) as Map)['address'];
      if (address is! Map) return (barangay: null, street: null, city: null);
      final rawCity = address['city'] ?? address['town'] ?? address['municipality'] ?? address['county'];
      final city = rawCity is String ? rawCity : null;
      final inIriga = city == null || city.toLowerCase().contains('iriga');
      String? barangay;
      for (final k in ['quarter', 'village', 'neighbourhood', 'hamlet', 'suburb']) {
        final name = address[k];
        if (name is! String || name.trim().isEmpty) continue;
        // Iriga: snap to the official list; other towns: use OpenStreetMap's name as is
        barangay = inIriga ? IrigaAddress.match(name) : name.replaceFirst(RegExp(r'^(Barangay|Brgy\.?)\s+', caseSensitive: false), '');
        if (barangay != null) break;
      }
      final street = address['road'] ?? address['pedestrian'] ?? address['footway'] ?? address['residential'];
      return (barangay: barangay, street: street is String ? street : null, city: city);
    } catch (_) {
      return (barangay: null, street: null, city: null);
    }
  }

  static Future<List<Landmark>> _places(double lat, double lng) async {
    const amenities =
        'fuel|cafe|restaurant|fast_food|townhall|school|college|university|hospital|clinic|doctors|pharmacy|'
        'police|fire_station|place_of_worship|bank|marketplace|community_centre|bus_station';
    final around = 'around:$_radius,$lat,$lng';
    final query =
        '[out:json][timeout:10];('
        'nwr($around)[amenity~"^($amenities)\$"][name];'
        'nwr($around)[shop~"^(convenience|supermarket|mall|department_store|hardware|bakery)\$"][name];'
        'nwr($around)[leisure~"^(park|sports_centre|stadium)\$"][name];'
        'nwr($around)[office=government][name];'
        ');out center 60;';
    try {
      final res = await http
          .post(Uri.parse('https://overpass-api.de/api/interpreter'), body: {'data': query})
          .timeout(const Duration(seconds: 12));
      final elements = (jsonDecode(res.body) as Map)['elements'];
      if (elements is! List) return [];
      final here = LatLng(lat, lng);
      const dist = Distance();
      final seen = <String>{};
      final out = <Landmark>[];
      for (final e in elements) {
        if (e is! Map) continue;
        final tags = e['tags'];
        if (tags is! Map) continue;
        final name = '${tags['name'] ?? ''}'.trim();
        final pLat = (e['lat'] ?? e['center']?['lat']) as num?;
        final pLng = (e['lon'] ?? e['center']?['lon']) as num?;
        if (name.isEmpty || pLat == null || pLng == null || !seen.add(name.toLowerCase())) continue;
        final p = LatLng(pLat.toDouble(), pLng.toDouble());
        final style = _style(tags, name);
        out.add(Landmark(name, style.kind, style.icon, style.color, p, dist(here, p), _compass(dist.bearing(here, p))));
      }
      out.sort((a, b) => a.meters.compareTo(b.meters));
      return out;
    } catch (_) {
      return [];
    }
  }

  static ({String kind, IconData icon, Color color}) _style(Map tags, String name) {
    final a = '${tags['amenity'] ?? ''}';
    final n = name.toLowerCase();
    if (a == 'townhall' || n.contains('barangay hall') || tags['office'] == 'government') {
      return (kind: n.contains('barangay') ? 'Barangay hall' : 'Government office', icon: Icons.account_balance_rounded, color: const Color(0xFF7C3AED));
    }
    return switch (a) {
      'fuel' => (kind: 'Gas station', icon: Icons.local_gas_station_rounded, color: const Color(0xFFDC2626)),
      'cafe' => (kind: 'Café', icon: Icons.local_cafe_rounded, color: const Color(0xFF92400E)),
      'restaurant' || 'fast_food' => (kind: 'Restaurant', icon: Icons.restaurant_rounded, color: const Color(0xFFEA580C)),
      'school' || 'college' || 'university' => (kind: 'School', icon: Icons.school_rounded, color: const Color(0xFF2563EB)),
      'hospital' || 'clinic' || 'doctors' => (kind: 'Hospital / clinic', icon: Icons.local_hospital_rounded, color: const Color(0xFFE11D48)),
      'pharmacy' => (kind: 'Pharmacy', icon: Icons.medication_rounded, color: const Color(0xFF059669)),
      'police' => (kind: 'Police', icon: Icons.local_police_rounded, color: const Color(0xFF1D4ED8)),
      'fire_station' => (kind: 'Fire station', icon: Icons.fire_truck_rounded, color: const Color(0xFFB91C1C)),
      'place_of_worship' => (kind: 'Church', icon: Icons.church_rounded, color: const Color(0xFF6B7280)),
      'bank' => (kind: 'Bank', icon: Icons.account_balance_wallet_rounded, color: const Color(0xFF0F766E)),
      'marketplace' => (kind: 'Market', icon: Icons.storefront_rounded, color: const Color(0xFFCA8A04)),
      'community_centre' => (kind: 'Community center', icon: Icons.groups_rounded, color: const Color(0xFF7C3AED)),
      'bus_station' => (kind: 'Terminal', icon: Icons.directions_bus_rounded, color: const Color(0xFF0891B2)),
      _ => tags['leisure'] != null
          ? (kind: 'Park / sports', icon: Icons.park_rounded, color: const Color(0xFF16A34A))
          : (kind: 'Store', icon: Icons.store_rounded, color: const Color(0xFFD97706)),
    };
  }

  static String _compass(double bearing) {
    const dirs = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
    return dirs[(((bearing % 360) + 360) % 360 / 45).round() % 8];
  }

  static String distance(double m) => m < 1000 ? '${(m / 10).round() * 10} m' : '${(m / 1000).toStringAsFixed(1)} km';
}
