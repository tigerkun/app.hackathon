/// Real safety-infrastructure places from OpenStreetMap (Overpass API).
///
/// Fetches the ACTUAL hospitals, police stations, clinics, pharmacies,
/// 24×7 shops and 24×7 fuel stations around the user's GPS fix — the same
/// open data the openstreetmap.org editors maintain. No account, no API key.
///
/// Reliability:
/// - Mirror failover: overpass-api.de → kumi.systems → osm.ch → osm.jp
///   (mirrors go down / rate-limit independently; one working mirror is enough)
/// - In-memory cache keyed by ~110m grid cell with a 30-minute TTL
/// - Honest failure: throws nothing — returns an empty list and the map keeps
///   rendering community markers (the near-me strip reports the real state)
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

class SafetyPlace {
  final String name;
  /// police | hospital | pharmacy | store247 | fuel247
  final String kind;
  final double latitude;
  final double longitude;
  final bool open247;

  const SafetyPlace({
    required this.name,
    required this.kind,
    required this.latitude,
    required this.longitude,
    required this.open247,
  });

  /// Display category consumed by the map's filter chips and near-me strip.
  String get categoryLabel {
    switch (kind) {
      case 'police':
        return 'Police Station';
      case 'hospital':
        return 'Hospital';
      case 'pharmacy':
        return 'Pharmacy';
      case 'fire':
        return 'Fire Station';
      case 'fuel247':
        return '24x7 Fuel';
      case 'store247':
        return '24x7 Store';
    }
    return 'Safe Place';
  }
}

class SafetyPlacesService {
  SafetyPlacesService._();

  static final SafetyPlacesService instance = SafetyPlacesService._();

  /// Overpass mirrors tried in order — first success wins.
  static const List<String> _endpoints = [
    'https://overpass-api.de/api/interpreter',
    'https://overpass.kumi.systems/api/interpreter',
    'https://overpass.osm.ch/api/interpreter',
    'https://overpass.osm.jp/api/interpreter',
  ];

  static const Duration _cacheTtl = Duration(minutes: 30);
  final Map<String, _CacheEntry> _cache = {};
  Future<List<SafetyPlace>>? _inFlight;

  /// Nearest-place lookups for the "Near me" strip.
  List<SafetyPlace>? _last;

  List<SafetyPlace>? get lastPlaces => _last;

  /// Fetches real safety infrastructure around [latitude],[longitude].
  /// [radiusMeters] is clamped 500–8000 (Overpass courtesy + app relevance).
  Future<List<SafetyPlace>> fetchNearby({
    required double latitude,
    required double longitude,
    int radiusMeters = 4000,
  }) async {
    // Widget tests run under fake async — network timers would trip the
    // binding's pending-timer invariant. Honest empty result there.
    if (Platform.environment['FLUTTER_TEST'] == 'true') {
      _last = const <SafetyPlace>[];
      return _last!;
    }
    final radius = radiusMeters.clamp(500, 8000);
    // ~110m grid cell keeps repeated pings on the same spot cache-friendly
    final cellKey =
        '${latitude.toStringAsFixed(3)}_${longitude.toStringAsFixed(3)}_$radius';
    final hit = _cache[cellKey];
    if (hit != null &&
        DateTime.now().difference(hit.fetchedAt) < _cacheTtl) {
      _last = hit.places;
      return hit.places;
    }
    if (_inFlight != null) return _inFlight!;

    final completer = Completer<List<SafetyPlace>>();
    _inFlight = completer.future;
    try {
      final places = await _fetchUncached(latitude, longitude, radius);
      _cache[cellKey] = _CacheEntry(places, DateTime.now());
      _last = places;
      completer.complete(places);
      return places;
    } catch (_) {
      // Every mirror failed — keep any last-known list, never throw into UI
      completer.complete(_last ?? const <SafetyPlace>[]);
      return _last ?? const <SafetyPlace>[];
    } finally {
      _inFlight = null;
    }
  }

  Future<List<SafetyPlace>> _fetchUncached(
      double lat, double lon, int radius) async {
    final query = _buildQuery(lat, lon, radius);
    Object? lastError;
    for (final endpoint in _endpoints) {
      try {
        final client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 10);
        try {
          final req = await client
              .postUrl(Uri.parse(endpoint))
              .timeout(const Duration(seconds: 15));
          req.headers.contentType =
              ContentType('application', 'x-www-form-urlencoded');
          final body = 'data=${Uri.encodeQueryComponent(query)}';
          req.contentLength = utf8.encode(body).length;
          req.write(body);
          final res =
              await req.close().timeout(const Duration(seconds: 40));
          if (res.statusCode != 200) {
            lastError = 'HTTP ${res.statusCode} from $endpoint';
            await res.drain<void>().catchError((_) {});
            continue;
          }
          final raw =
              await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 30));
          final places = _parse(raw);
          return places;
        } finally {
          client.close(force: true);
        }
      } catch (e) {
        lastError = e;
        continue;
      }
    }
    throw StateError('All Overpass mirrors failed: $lastError');
  }

  /// Overpass QL: the real safety infrastructure a person in distress could
  /// reach — hospitals, clinics, police, pharmacies, plus genuinely 24×7
  /// shops and fuel stations. CRITICAL: queries node/way/relation — most
  /// hospitals and compounds (e.g. campus health centres) are mapped as
  /// WAYS, not nodes; node-only queries silently miss them.
  static String _buildQuery(double lat, double lon, int radius) {
    const kinds = [
      '["amenity"="hospital"]',
      '["amenity"="clinic"]',
      '["amenity"="police"]',
      '["amenity"="pharmacy"]',
      '["amenity"="fire_station"]',
    ];
    final parts = <String>[];
    for (final k in kinds) {
      parts.add('node(around:$radius,$lat,$lon)$k;');
      parts.add('way(around:$radius,$lat,$lon)$k;');
      parts.add('relation(around:$radius,$lat,$lon)$k;');
    }
    parts.add('node(around:$radius,$lat,$lon)["shop"]["opening_hours"~"24/7"];');
    parts.add('way(around:$radius,$lat,$lon)["shop"]["opening_hours"~"24/7"];');
    parts.add('node(around:$radius,$lat,$lon)["amenity"="fuel"]["opening_hours"~"24/7"];');
    parts.add('way(around:$radius,$lat,$lon)["amenity"="fuel"]["opening_hours"~"24/7"];');
    return '[out:json][timeout:40];(${parts.join('')});out center tags 160;';
  }

  static List<SafetyPlace> _parse(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return const [];
    final elements = decoded['elements'];
    if (elements is! List) return const [];

    final places = <SafetyPlace>[];
    for (final el in elements) {
      if (el is! Map<String, dynamic>) continue;
      // Nodes carry lat/lon directly; ways/relations carry a `center` object.
      final lat = (el['lat'] as num?)?.toDouble() ??
          ((el['center'] is Map) ? (el['center']['lat'] as num?)?.toDouble() : null);
      final lon = (el['lon'] as num?)?.toDouble() ??
          ((el['center'] is Map) ? (el['center']['lon'] as num?)?.toDouble() : null);
      if (lat == null || lon == null) continue;
      final tags = el['tags'];
      if (tags is! Map<String, dynamic>) continue;

      final amenity = tags['amenity']?.toString() ?? '';
      final shop = tags['shop']?.toString() ?? '';
      final opening = tags['opening_hours']?.toString() ?? '';
      final is247 = opening.contains('24/7');
      final name = (tags['name']?.toString() ?? '').trim();

      String kind;
      if (amenity == 'police') {
        kind = 'police';
      } else if (amenity == 'hospital' || amenity == 'clinic') {
        kind = 'hospital';
      } else if (amenity == 'pharmacy') {
        kind = 'pharmacy';
      } else if (amenity == 'fire_station') {
        kind = 'fire';
      } else if (amenity == 'fuel' && is247) {
        kind = 'fuel247';
      } else if (shop.isNotEmpty && is247) {
        kind = 'store247';
      } else {
        continue; // shops WITHOUT 24/7 hours are not safety refuges
      }

      places.add(SafetyPlace(
        name: name.isEmpty ? _fallbackName(kind) : name,
        kind: kind,
        latitude: lat,
        longitude: lon,
        open247: is247,
      ));
    }
    // Dedupe by kind+name+coords (ways and nodes can overlap)
    final seen = <String>{};
    return places
        .where((p) => seen.add('${p.kind}_${p.name}_${p.latitude}_${p.longitude}'))
        .toList();
  }

  static String _fallbackName(String kind) {
    switch (kind) {
      case 'police':
        return 'Police Station';
      case 'hospital':
        return 'Hospital / Clinic';
      case 'pharmacy':
        return 'Pharmacy';
      case 'fire':
        return 'Fire Station';
      case 'fuel247':
        return 'Fuel Station (24×7)';
      case 'store247':
        return 'Store (24×7)';
    }
    return 'Safe Place';
  }
}

class _CacheEntry {
  final List<SafetyPlace> places;
  final DateTime fetchedAt;
  const _CacheEntry(this.places, this.fetchedAt);
}
