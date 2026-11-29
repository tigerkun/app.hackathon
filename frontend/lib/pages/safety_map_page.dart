import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' hide Path;
import 'package:geolocator/geolocator.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vector_map_tiles/vector_map_tiles.dart' as vmt;
import '../widgets/app_drawer.dart';
import '../theme/app_colors.dart';
import '../services/map_config.dart';
import '../services/auth_service.dart';
import '../services/safety_places_service.dart';

class SafetyMapPage extends StatefulWidget {
  const SafetyMapPage({super.key});

  @override
  State<SafetyMapPage> createState() => _SafetyMapPageState();
}

class _SafetyMapPageState extends State<SafetyMapPage> {
  String _selectedFilter = "All"; // All | Police | Hospitals | Safe Zones | Hazards
  bool _isLocating = false;
  bool _isLoading = false;
  bool _isListView = false;
  bool _showPendingIncidents = false;
  String? _errorMessage;

  double _userLat = SafeSphereMapConfig.defaultLatitude;
  double _userLng = SafeSphereMapConfig.defaultLongitude;
  String _userLocationLabel = "Connaught Place, New Delhi";
  // False until a real GPS fix arrives — never present the Delhi default as
  // the user's location (nearby markers, distances, and the AppBar label all
  // depend on this flag).
  bool _hasGpsFix = false;  

  late final MapController _mapController;

  List<Map<String, dynamic>> _markers = [];
  List<Map<String, dynamic>> _reports = [];
  /// Real hospitals / police / 24×7 stores from OpenStreetMap Overpass —
  /// loaded independently of the backend (invariant #1: the map still shows
  /// real refuges when SafeSphere servers are unreachable).
  List<SafetyPlace> _places = [];
  bool _placesLoaded = false;
  _MapPinItem? _selectedItem;

  @override
  void initState() {
    super.initState();
    _mapController = MapController();
    _initMap();
  }

  /// Loads REAL nearby safety infrastructure from Overpass (mirror failover
  /// built into the service). Independent of backend markers — runs whenever
  /// a GPS fix exists; honest failure leaves the previous list untouched.
  Future<void> _loadPlaces() async {
    if (!_hasGpsFix) return;
    try {
      final places = await SafetyPlacesService.instance.fetchNearby(
        latitude: _userLat,
        longitude: _userLng,
        radiusMeters: 5000,
      );
      if (mounted) {
        setState(() {
          _places = places;
          _placesLoaded = true;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _placesLoaded = true);
    }
  }

  @override
  void dispose() {
    _mapController.dispose();
    super.dispose();
  }

  Future<void> _initMap() async {
    final loc = LocationService.instance;
    if (loc.isManualOverride) {
      _userLat = loc.currentLat;
      _userLng = loc.currentLng;
      _userLocationLabel = loc.locationLabel;
      _hasGpsFix = true;
    } else {
      await _centerUserLocation();
    }
    _loadPlaces(); // fire-and-forget: real refuges load independently
    await _loadMapData();
  }

  Future<void> _centerUserLocation() async {
    setState(() => _isLocating = true);
    try {
      final loc = LocationService.instance;
      final success = await loc.detectLiveGps();
      if (success) {
        if (mounted) {
          setState(() {
            _userLat = loc.currentLat;
            _userLng = loc.currentLng;
            _userLocationLabel = loc.locationLabel;
            _hasGpsFix = true;
          });
          _loadPlaces(); // fire-and-forget: real refuges load independently
          try {
            _mapController.move(LatLng(_userLat, _userLng), 14.5);
          } catch (_) {}
        }
      } else {
        if (mounted) {
          setState(() {
            _userLat = loc.currentLat;
            _userLng = loc.currentLng;
            _userLocationLabel = loc.locationLabel;
            _hasGpsFix = loc.isManualOverride;
          });
          // if (_hasGpsFix) _loadPlaces(); // BISECT-DISABLED
          try {
            _mapController.move(LatLng(_userLat, _userLng), 14.5);
          } catch (_) {}
        }
      }
    } catch (_) {
      // Keep coordinates
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  /// M-perf: stale-while-revalidate — cached markers/reports render
  /// INSTANTLY on launch (<20ms) while the network refresh runs behind them.
  static const _cacheMarkersKey = 'cache_nearby_markers_v1';
  static const _cacheReportsKey = 'cache_nearby_reports_v1';
  bool _swrApplied = false;

  Future<void> _applySWRCache() async {
    if (_swrApplied) return;
    _swrApplied = true;
    try {
      final auth = AuthService.instance;
      final mRaw = await auth.storage.getString(_cacheMarkersKey);
      final rRaw = await auth.storage.getString(_cacheReportsKey);
      if (mRaw != null && mRaw.isNotEmpty && rRaw != null && rRaw.isNotEmpty) {
        final m = jsonDecode(mRaw);
        final r = jsonDecode(rRaw);
        if (m is List && r is List && mounted) {
          setState(() {
            _markers = m.whereType<Map<String, dynamic>>().toList();
            _reports = r.whereType<Map<String, dynamic>>().toList();
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _persistSWRCache() async {
    try {
      final auth = AuthService.instance;
      await auth.storage.setString(_cacheMarkersKey, jsonEncode(_markers));
      await auth.storage.setString(_cacheReportsKey, jsonEncode(_reports));
    } catch (_) {}
  }

  Future<void> _loadMapData() async {
    await _applySWRCache(); // instant cached paint before the network
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final results = await Future.wait([
        AuthService.instance.fetchNearbyMarkers(
          latitude: _userLat,
          longitude: _userLng,
          radiusKm: 10,
        ),
        AuthService.instance.fetchReports(
          limit: 50,
          latitude: _hasGpsFix ? _userLat : null,
          longitude: _hasGpsFix ? _userLng : null,
          radiusKm: _hasGpsFix ? 50 : null,
        ),
      ]);

      if (!mounted) return;
      // Per-endpoint flags: a successful reports fetch must not mask a
      // markers failure (and vice versa) when both run concurrently.
      if (AuthService.instance.markersFetchFailed && results[0].isEmpty) {
        setState(() {
          _errorMessage = AuthService.instance.lastFetchFailed
              ? "Can't reach SafeSphere servers right now. Emergency SOS still works offline — it queues and sends when you're back online."
              : "Could not fetch nearby safety data.";
          _isLoading = false;
        });
        return;
      }

      setState(() {
        _markers = results[0];
        _reports = results[1];
        _isLoading = false;
        _errorMessage = null;
      });
      _persistSWRCache(); // cache for instant next launch
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = "Could not fetch nearby safety data.";
          _isLoading = false;
        });
      }
    }
  }

  // applyFilter=false returns EVERY loaded pin — the near-me strip needs the
  // unfiltered set or choosing "Police" would hide the nearest hospital.
  List<_MapPinItem> _getFilteredItems({bool applyFilter = true}) {
    final List<_MapPinItem> items = [];

    // 1. Process safety markers
    for (final m in _markers) {
      final String category = (m['category'] ?? 'Verified Safe Zone').toString();
      final String name = (m['name'] ?? 'Safety Facility').toString();
      // Reject non-finite/out-of-range coordinates — previously a marker with
      // a missing lat/lng silently rendered ON TOP of the user's position.
      final rawLat = m['latitude'];
      final rawLng = m['longitude'];
      if (rawLat is! num || rawLng is! num) continue;
      final lat = rawLat.toDouble();
      final lng = rawLng.toDouble();
      if (!lat.isFinite || !lng.isFinite || lat < -90 || lat > 90 || lng < -180 || lng > 180) continue;
      final String? address = m['address']?.toString();
      final bool isVerified = m['isVerified'] == true;

      double distanceKm;
      if (!_hasGpsFix) {
        // Delhi fallback coords are NOT the user's position — distance is
        // honestly unknown (-1 sentinel), never a fabricated kilometre value.
        distanceKm = -1;
      } else if (m['distanceKm'] is num) {
        distanceKm = (m['distanceKm'] as num).toDouble();
      } else {
        distanceKm = Geolocator.distanceBetween(_userLat, _userLng, lat, lng) / 1000.0;
      }

      final IconData icon;
      final Color color;
      final String catLower = category.toLowerCase();

      if (catLower.contains('police')) {
        icon = Icons.local_police;
        color = AppColors.blue;
      } else if (catLower.contains('hospital') || catLower.contains('medical')) {
        icon = Icons.local_hospital;
        color = AppColors.red;
      } else if (catLower.contains('24x7') || catLower.contains('store')) {
        // M4: 24x7 Store — always-open refuge (cashier, lighting, CCTV, footfall)
        icon = Icons.storefront;
        color = AppColors.green;
      } else if (catLower.contains('safe') || catLower.contains('transit')) {
        icon = Icons.verified_user;
        color = AppColors.teal;
      } else {
        icon = Icons.security;
        color = Colors.cyan;
      }

      bool matchesFilter = !applyFilter;
      if (!matchesFilter && _selectedFilter == "All") {
        matchesFilter = true;
      } else if (!matchesFilter && _selectedFilter == "Police" && catLower.contains('police')) {
        matchesFilter = true;
      } else if (!matchesFilter && _selectedFilter == "Hospitals" && (catLower.contains('hospital') || catLower.contains('medical'))) {
        matchesFilter = true;
      } else if (!matchesFilter && _selectedFilter == "Stores" && (catLower.contains('24x7') || catLower.contains('store'))) {
        matchesFilter = true;
      } else if (!matchesFilter && _selectedFilter == "Safe Zones" && (catLower.contains('safe') || catLower.contains('transit'))) {
        matchesFilter = true;
      }

      if (matchesFilter) {
        items.add(_MapPinItem(
          id: (m['id'] ?? name).toString(),
          name: name,
          category: category,
          latitude: lat,
          longitude: lng,
          distanceKm: distanceKm,
          address: address,
          isVerified: isVerified,
          isHazardReport: false,
          icon: icon,
          color: color,
        ));
      }
    }

    // 2. Process community hazard & infrastructure reports
    if (!applyFilter || _selectedFilter == "All" || _selectedFilter == "Hazards") {
      for (final r in _reports) {
        final String status = (r['status'] ?? 'pending').toString().toLowerCase();
        if (status == 'rejected' || status == 'resolved') continue;
        final bool isVerified = status == 'verified';
        if (!isVerified && !_showPendingIncidents) {
          // Default map shows ONLY admin-verified or 7:3 consensus-verified reports.
          continue;
        }

        final String type = (r['type'] ?? 'Hazard').toString();
        final String desc = (r['description'] ?? 'Community incident report').toString();
        final String location = (r['location'] ?? 'Nearby').toString();
        final rawLat = r['latitude'];
        final rawLng = r['longitude'];
        if (rawLat is! num || rawLng is! num) continue;
        final lat = rawLat.toDouble();
        final lng = rawLng.toDouble();
        if (!lat.isFinite || !lng.isFinite || lat < -90 || lat > 90 || lng < -180 || lng > 180) continue;

        final double distanceKm = _hasGpsFix
            ? Geolocator.distanceBetween(_userLat, _userLng, lat, lng) / 1000.0
            : -1;
        final int upvotes = (r['upvotes'] as num?)?.toInt() ?? 0;
        final int downvotes = (r['downvotes'] as num?)?.toInt() ?? 0;
        final String source = (r['verificationSource'] ?? 'pending').toString();
        final String authorTag = (r['authorTag'] ?? 'Anonymous').toString();
        final int authorKarma = (r['authorKarma'] as num?)?.toInt() ?? 0;
        final String karmaStr = authorKarma > 0 ? '+$authorKarma' : '$authorKarma';

        final (IconData rIcon, Color rColor) = _incidentPinStyle(type, isVerified);
        final String statusLabel = !isVerified
            ? 'Pending Votes'
            : (source == 'community_consensus' ? 'Reported (7:3)' : 'Mod Verified');
        final String headline = "$type • $statusLabel ($upvotes up)";

        items.add(_MapPinItem(
          id: (r['id'] ?? desc).toString(),
          name: headline,
          category: type,
          latitude: lat,
          longitude: lng,
          distanceKm: distanceKm,
          address: "$location — $desc\n$upvotes people upvoted • $downvotes downvoted • By $authorTag (Karma $karmaStr)",
          isVerified: isVerified,
          isHazardReport: true,
          icon: rIcon,
          color: rColor,
          upvotes: upvotes,
          downvotes: downvotes,
        ));
      }
    }

    // 3. REAL safety infrastructure from OpenStreetMap (Overpass): hospitals,
    //    police, pharmacies, fire stations, genuinely 24×7 shops/fuel.
    //    Rendered as colored dots per the user's scheme: police=blue,
    //    hospital=pink, safe-refuge=yellow, 24×7=green.
    if (_hasGpsFix) {
      for (final p in _places) {
        final double distanceKm =
            Geolocator.distanceBetween(_userLat, _userLng, p.latitude, p.longitude) / 1000.0;
        final String catLower = p.categoryLabel.toLowerCase();

        final (IconData pIcon, Color pColor) = switch (p.kind) {
          'police' => (Icons.local_police, AppColors.blue),
          'hospital' => (Icons.local_hospital, Colors.pinkAccent),
          'pharmacy' => (Icons.medication_liquid, Colors.yellow.shade700),
          'fire' => (Icons.local_fire_department, Colors.orangeAccent),
          'fuel247' => (Icons.local_gas_station, AppColors.green),
          _ => (Icons.storefront, AppColors.green), // store247
        };

        bool placeMatches = !applyFilter;
        if (!placeMatches && _selectedFilter == "All") {
          placeMatches = true;
        } else if (!placeMatches && _selectedFilter == "Police" && catLower.contains('police')) {
          placeMatches = true;
        } else if (!placeMatches && _selectedFilter == "Hospitals" && (catLower.contains('hospital'))) {
          placeMatches = true;
        } else if (!placeMatches && _selectedFilter == "Stores" && (catLower.contains('24x7'))) {
          placeMatches = true;
        } else if (!placeMatches && _selectedFilter == "Safe Zones" &&
            (catLower.contains('pharmacy') || catLower.contains('fire'))) {
          placeMatches = true;
        }
        if (!placeMatches) continue;

        items.add(_MapPinItem(
          id: 'place_${p.kind}_${p.latitude.toStringAsFixed(5)}_${p.longitude.toStringAsFixed(5)}',
          name: p.name,
          category: p.categoryLabel,
          latitude: p.latitude,
          longitude: p.longitude,
          distanceKm: distanceKm,
          address: p.open247 ? 'Open 24×7 — staffed refuge point (OpenStreetMap data)' : 'Real place from OpenStreetMap data',
          isVerified: true,
          isHazardReport: false,
          isPlace: true,
          icon: pIcon,
          color: pColor,
        ));
      }
    }

    // Unknown distances (-1, no GPS fix) sort last rather than posing as
    // "0.0 km away".
    double sortKey(_MapPinItem i) => i.distanceKm < 0 ? double.infinity : i.distanceKm;
    items.sort((a, b) => sortKey(a).compareTo(sortKey(b)));
    return items;
  }

  /// Honest distance label — "-1" means GPS was unavailable, so no distance
  /// claim is made at all.
  String _fmtDistance(double km) {
    if (km < 0) return 'distance unknown';
    if (km < 1) return '${(km * 1000).round()} m';
    return '${km.toStringAsFixed(1)} km';
  }

  String _shortPinLabel(String name, String category) {
    final n = name.trim();
    if (n.length <= 16) return n;
    final cat = category.toLowerCase();
    if (n.startsWith('Local Emergency Police')) return 'Police Post';
    if (n.startsWith('Emergency Medical')) return 'Hospital / ER';
    if (n.startsWith('24x7 Lit Store')) return '24x7 Store';
    if (n.startsWith('Verified Safe Zone')) return 'Safe Zone';
    if (cat.contains('police')) return n.length <= 20 ? n : '${n.substring(0, 19)}…';
    return n.length <= 20 ? n : '${n.substring(0, 19)}…';
  }

  Future<void> _openExternalDirections(double destLat, double destLng) async {
    final uri = Uri.parse("https://www.google.com/maps/dir/?api=1&destination=$destLat,$destLng");
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _callPhone(String phone) async {
    final uri = Uri.parse("tel:$phone");
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    }
  }

  Future<void> _openExternalGoogleMap() async {
    final uri = Uri.parse("https://www.google.com/maps/@$_userLat,$_userLng,15z");
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  /// F5-5: Shows a dialog allowing authenticated users to submit a safety marker.
  Future<void> _showSubmitMarkerDialog() async {
    if (!AuthService.instance.isAuthenticated) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Sign in to submit new safety markers")),
      );
      return;
    }

    final nameController = TextEditingController();
    final addressController = TextEditingController();
    final noteController = TextEditingController();
    String selectedCategory = 'Police Station';
    double markerLat = _userLat;
    double markerLng = _userLng;
    final latController = TextEditingController(text: markerLat.toStringAsFixed(6));
    final lngController = TextEditingController(text: markerLng.toStringAsFixed(6));
    bool isSubmitting = false;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          return AlertDialog(
            backgroundColor: const Color(0xFF131D31),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: const Row(
              children: [
                Icon(Icons.add_location_alt, color: AppColors.teal),
                SizedBox(width: 8),
                Text(
                  "Submit Safety Marker",
                  style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    "Submitted markers will be reviewed and verified by moderators.",
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameController,
                    style: const TextStyle(color: Colors.white),
                    decoration: InputDecoration(
                      labelText: "Facility / Location Name *",
                      labelStyle: const TextStyle(color: Colors.white70),
                      hintText: "e.g. Connaught Place Police Post",
                      hintStyle: const TextStyle(color: Colors.white38),
                      filled: true,
                      fillColor: Colors.black26,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    value: selectedCategory,
                    dropdownColor: const Color(0xFF1E293B),
                    style: const TextStyle(color: Colors.white),
                    decoration: InputDecoration(
                      labelText: "Category *",
                      labelStyle: const TextStyle(color: Colors.white70),
                      filled: true,
                      fillColor: Colors.black26,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    items: const [
                      DropdownMenuItem(value: 'Police Station', child: Text('Police Station')),
                      DropdownMenuItem(value: 'Hospital', child: Text('Hospital / Clinic')),
                      DropdownMenuItem(value: 'Verified Safe Zone', child: Text('Safe Zone / Shelter')),
                      DropdownMenuItem(value: 'Well-lit Transit Hub', child: Text('Transit Hub')),
                      DropdownMenuItem(value: '24x7 Store', child: Text('24x7 Store (always open)')),
                      DropdownMenuItem(value: 'Caution Area', child: Text('Caution Area')),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        setDialogState(() => selectedCategory = val);
                      }
                    },
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: latController,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                          style: const TextStyle(color: Colors.white),
                          decoration: InputDecoration(
                            labelText: "Latitude *",
                            labelStyle: const TextStyle(color: Colors.white70),
                            filled: true,
                            fillColor: Colors.black26,
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          onChanged: (v) {
                            final parsed = double.tryParse(v);
                            if (parsed != null) markerLat = parsed;
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: lngController,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                          style: const TextStyle(color: Colors.white),
                          decoration: InputDecoration(
                            labelText: "Longitude *",
                            labelStyle: const TextStyle(color: Colors.white70),
                            filled: true,
                            fillColor: Colors.black26,
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          onChanged: (v) {
                            final parsed = double.tryParse(v);
                            if (parsed != null) markerLng = parsed;
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: addressController,
                    style: const TextStyle(color: Colors.white),
                    decoration: InputDecoration(
                      labelText: "Address (Optional)",
                      labelStyle: const TextStyle(color: Colors.white70),
                      hintText: "Street name or landmark",
                      hintStyle: const TextStyle(color: Colors.white38),
                      filled: true,
                      fillColor: Colors.black26,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: noteController,
                    style: const TextStyle(color: Colors.white),
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText: "Note for Moderators (Optional)",
                      labelStyle: const TextStyle(color: Colors.white70),
                      hintText: "e.g. 24/7 security guard on duty",
                      hintStyle: const TextStyle(color: Colors.white38),
                      filled: true,
                      fillColor: Colors.black26,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: isSubmitting ? null : () => Navigator.pop(ctx),
                child: const Text("Cancel", style: TextStyle(color: Colors.white60)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.teal,
                  foregroundColor: Colors.black,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                onPressed: isSubmitting
                    ? null
                    : () async {
                        final name = nameController.text.trim();
                        if (name.isEmpty) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text("Please enter a facility name")),
                          );
                          return;
                        }

                        final lat = double.tryParse(latController.text.trim());
                        final lng = double.tryParse(lngController.text.trim());
                        if (lat == null || lng == null || lat < -90 || lat > 90 || lng < -180 || lng > 180) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text("Please enter valid GPS coordinates")),
                          );
                          return;
                        }

                        setDialogState(() => isSubmitting = true);
                        try {
                          final res = await AuthService.instance.createMarker(
                            name: name,
                            category: selectedCategory,
                            latitude: lat,
                            longitude: lng,
                            address: addressController.text.trim().isEmpty ? null : addressController.text.trim(),
                            note: noteController.text.trim().isEmpty ? null : noteController.text.trim(),
                          );

                          if (!context.mounted) return;
                          Navigator.pop(ctx);

                          if (res != null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text("Marker submitted — pending verification by moderators"),
                                backgroundColor: AppColors.teal,
                              ),
                            );
                            await _loadMapData();
                          } else {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text("Failed to submit marker. Please try again."),
                                backgroundColor: Colors.redAccent,
                              ),
                            );
                          }
                        } catch (_) {
                          if (context.mounted) {
                            Navigator.pop(ctx);
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text("An error occurred while submitting marker"),
                                backgroundColor: Colors.redAccent,
                              ),
                            );
                          }
                        }
                      },
                child: isSubmitting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black),
                      )
                    : const Text("Submit", style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ],
          );
        },
      ),
    ).whenComplete(() {
      // Dialog-local controllers must not outlive the dialog.
      nameController.dispose();
      addressController.dispose();
      noteController.dispose();
      latController.dispose();
      lngController.dispose();
    });
  }

  @override
  Widget build(BuildContext context) {
    final filteredItems = _getFilteredItems();
    // Near-me strip always sees the UNFILTERED set — category filters must
    // not hide the nearest hospital/police/store chips.
    final allPinItems = _getFilteredItems(applyFilter: false);

    return Scaffold(
      drawer: const AppDrawer(),
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.maybePop(context),
        ),
        title: InkWell(
          onTap: () {
            LocationService.showLocationPickerSheet(
              context,
              onLocationChanged: () {
                final loc = LocationService.instance;
                setState(() {
                  _userLat = loc.currentLat;
                  _userLng = loc.currentLng;
                  _userLocationLabel = loc.locationLabel;
                  _hasGpsFix = true;
                });
                _loadMapData();
                try {
                  _mapController.move(LatLng(_userLat, _userLng), 14.5);
                } catch (_) {}
              },
            );
          },
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      LocationService.instance.isManualOverride ? "Custom Area" : "Safety Map",
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                    const Icon(Icons.arrow_drop_down, size: 18, color: AppColors.teal),
                  ],
                ),
                Text(
                  _hasGpsFix
                      ? LocationService.instance.locationLabel
                      : "GPS: off — tap to set location",
                  style: TextStyle(
                    fontSize: 11,
                    color: LocationService.instance.isManualOverride ? AppColors.blue : Colors.white70,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ),
        actions: [
          IconButton(
            icon: Icon(_isListView ? Icons.map_outlined : Icons.list_alt),
            tooltip: _isListView ? "Show Map View" : "Show Directory View",
            onPressed: () => setState(() => _isListView = !_isListView),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: "Refresh Safety Data",
            onPressed: () async {
              await _centerUserLocation();
              await _loadMapData();
              try {
                _mapController.move(LatLng(_userLat, _userLng), 14.5);
              } catch (_) {}
            },
          ),
          IconButton(
            icon: const Icon(Icons.open_in_new),
            tooltip: "Open in Google Maps",
            onPressed: _openExternalGoogleMap,
          ),
        ],
      ),
      body: Stack(
        children: [
          if (_isListView)
            _buildDirectoryList(filteredItems)
          else
            _buildLiveMap(filteredItems),

          /// ---------------- TOP FILTER CHIPS + NEAR-ME SERVICE STRIP (M4) --
          Positioned(
            top: 12,
            left: 12,
            right: 12,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _filterChip("All", count: _markers.length + _reports.length),
                      _filterChip("Police"),
                      _filterChip("Hospitals"),
                      _filterChip("Stores"),
                      _filterChip("Safe Zones"),
                      _filterChip(
                        "Hazards",
                        count: _reports.where((r) => _showPendingIncidents || r['status'] == 'verified').length,
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: FilterChip(
                          avatar: Icon(
                            Icons.how_to_vote_outlined,
                            size: 14,
                            color: _showPendingIncidents ? Colors.black : Colors.orangeAccent,
                          ),
                          label: const Text("Show Pending"),
                          selected: _showPendingIncidents,
                          onSelected: (val) => setState(() => _showPendingIncidents = val),
                          backgroundColor: const Color(0xFF101A33),
                          selectedColor: Colors.orangeAccent,
                          labelStyle: TextStyle(
                            color: _showPendingIncidents ? Colors.black : Colors.white70,
                            fontWeight: _showPendingIncidents ? FontWeight.bold : FontWeight.normal,
                            fontSize: 12,
                          ),
                          side: BorderSide(
                            color: _showPendingIncidents ? Colors.orangeAccent : Colors.white12,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (_hasGpsFix && !_isListView) _buildNearMeStrip(allPinItems),
              ],
            ),
          ),

          /// ---------------- LOADING INDICATOR ----------------
          if (_isLoading)
            Positioned(
              top: _hasGpsFix && !_isListView ? 112 : 60,
              left: 20,
              right: 20,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  decoration: BoxDecoration(
                    color: const Color(0xFF101A33).withValues(alpha: 0.9),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: AppColors.teal.withValues(alpha: 0.4)),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.teal)),
                      SizedBox(width: 10),
                      Text("Updating verified pins...", style: TextStyle(color: Colors.white70, fontSize: 12)),
                    ],
                  ),
                ),
              ),
            ),

          /// ---------------- ERROR BANNER ----------------
          if (_errorMessage != null)
            Positioned(
              top: _hasGpsFix && !_isListView ? 112 : (_isListView ? 60 : 96),
              left: 20,
              right: 20,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.red.shade900.withValues(alpha: 0.95),
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.4), blurRadius: 8, offset: const Offset(0, 2)),
                  ],
                ),
                child: Row(
                  children: [
                    const Icon(Icons.error_outline, color: Colors.white, size: 18),
                    const SizedBox(width: 8),
                    Expanded(child: Text(_errorMessage!, style: const TextStyle(color: Colors.white, fontSize: 12))),
                    TextButton(
                      onPressed: () async {
                        await _centerUserLocation();
                        await _loadMapData();
                      },
                      child: const Text("RETRY", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white70, size: 16),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      tooltip: "Dismiss",
                      onPressed: () => setState(() => _errorMessage = null),
                    ),
                  ],
                ),
              ),
            ),

          /// ---------------- SELECTED MARKER DETAILS CARD ----------------
          if (_selectedItem != null)
            Positioned(
              left: 16,
              right: 16,
              bottom: 84,
              child: _buildDetailsCard(_selectedItem!),
            ),

          /// ---------------- GPS & ACTION BUTTONS ----------------
          Positioned(
            right: 16,
            bottom: 20,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FloatingActionButton.small(
                  heroTag: "centerGps",
                  backgroundColor: const Color(0xFF101A33),
                  onPressed: () async {
                    await _centerUserLocation();
                    await _loadMapData();
                    try {
                      _mapController.move(LatLng(_userLat, _userLng), 14.5);
                    } catch (_) {}
                  },
                  child: _isLocating
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.teal))
                      : const Icon(Icons.my_location, color: AppColors.teal),
                ),
                const SizedBox(width: 8),
                // F5-5: Submit safety marker FAB (authenticated users only)
                if (AuthService.instance.isAuthenticated) ...[
                  FloatingActionButton.small(
                    heroTag: "submitMarker",
                    backgroundColor: AppColors.teal,
                    tooltip: "Submit a safety marker",
                    onPressed: _showSubmitMarkerDialog,
                    child: const Icon(Icons.add_location_alt, color: Colors.black, size: 20),
                  ),
                  const SizedBox(width: 8),
                ],
                FloatingActionButton.extended(
                  heroTag: "reportLoc",
                  backgroundColor: AppColors.amber,
                  icon: const Icon(Icons.flag, color: Colors.black, size: 18),
                  label: const Text(
                    "Report Near Me",
                    style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold, fontSize: 12),
                  ),
                  onPressed: () => Navigator.pushNamed(context, '/report'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// M4: "Near me" service strip — the nearest verified refuge per critical
  /// category, one tap to select it on the map. Only shown with a real GPS
  /// fix (never against the Delhi default), and honestly shows "none found"
  /// when a category is missing from the loaded set.
  Widget _buildNearMeStrip(List<_MapPinItem> items) {
    final criticalCategories = [
      ("Police", Icons.local_police, "police"),
      ("Hospital", Icons.local_hospital, "hospital|medical"),
      ("24x7", Icons.storefront, "24x7|store"),
      ("Safe zone", Icons.verified_user, "safe|transit|pharmacy|fire"),
    ];

    final chips = <Widget>[];
    for (final (label, icon, patterns) in criticalCategories) {
      final patternsList = patterns.split('|');
      _MapPinItem? nearest;
      for (final item in items) {
        if (item.isHazardReport) continue;
        final cat = item.category.toLowerCase();
        final matches = patternsList.any((p) => cat.contains(p));
        if (matches) {
          nearest = item; // items are pre-sorted by distance
          break;
        }
      }
      chips.add(
        GestureDetector(
          onTap: nearest == null
              ? null
              : () {
                  setState(() => _selectedItem = nearest);
                  try {
                    _mapController.move(LatLng(nearest!.latitude, nearest!.longitude), 15.0);
                  } catch (_) {}
                },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: nearest != null
                  ? const Color(0xFF101A33).withValues(alpha: 0.92)
                  : Colors.black.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: nearest != null
                    ? AppColors.teal.withValues(alpha: 0.5)
                    : Colors.white12,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon,
                    size: 13,
                    color: nearest != null ? AppColors.teal : Colors.white24),
                const SizedBox(width: 5),
                Text(
                  nearest != null
                      ? "$label ${nearest.distanceKm < 1 ? "${(nearest.distanceKm * 1000).round()}m" : "${nearest.distanceKm.toStringAsFixed(1)}km"}"
                      : "$label — none loaded",
                  style: TextStyle(
                    color: nearest != null ? Colors.white : Colors.white24,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          for (final chip in chips) ...[chip, const SizedBox(width: 8)],
        ]),
      ),
    );
  }

  /// PRIMARY base layer: OpenFreeMap vector style (native dark, editor-grade
  /// detail). The style is fetched ONCE per app run (lazy static — no network
  /// cost until a map page actually builds). While loading or on failure the
  /// raster fallback renders, so the map is never blank (invariant #1).
  Widget _buildBaseMapLayer() {
    if (!SafeSphereMapConfig.useVectorTiles) {
      return _buildRasterTileLayer();
    }
    return FutureBuilder<vmt.Style>(
      future: SafeSphereMapConfig.vectorStyleFuture,
      builder: (context, snap) {
        if (snap.hasData) {
          return vmt.VectorTileLayer(
            tileProviders: snap.data!.providers,
            theme: snap.data!.theme,
            sprites: snap.data!.sprites,
            maximumZoom: 22,
            layerMode: vmt.VectorTileLayerMode.vector,
          );
        }
        if (snap.hasError) {
          debugPrint(
              '[SafetyMap] vector style unavailable — raster fallback active (${snap.error})');
          return _buildRasterTileLayer();
        }
        // Perf: while the vector style LOADS, render an empty dark canvas —
        // never the raster layer. Rendering both simultaneously fired 131
        // raster + 31 vector requests with 70 duplicate URLs (audit).
        return const SizedBox.expand(
          child: ColoredBox(color: Color(0xFF0B1220)),
        );
      },
    );
  }

  /// Raster fallback layer (also the MapTiler dart-define path).
  Widget _buildRasterTileLayer() {
    return TileLayer(
      urlTemplate: SafeSphereMapConfig.tileUrlTemplate,
      userAgentPackageName: SafeSphereMapConfig.userAgentPackageName,
      maxNativeZoom: 19,
      // Dark-mode inversion only for non-dark raster providers; the vector
      // primary is natively dark and never filtered.
      tileBuilder: SafeSphereMapConfig.needsDarkFilter ? darkModeTileBuilder : null,
    );
  }

  /// Real pannable/zoomable map (flutter_map + OpenStreetMap-derived raster
  /// tiles). Free by default: no API key, no card, no billing account.
  Widget _buildLiveMap(List<_MapPinItem> items) {
    return Stack(
      children: [
        // Perf: the map canvas repaints only on camera changes — overlay
        // state (pin selection, filters, places) must not rebuild it.
        RepaintBoundary(
        child: FlutterMap(
          mapController: _mapController,
          options: MapOptions(
            initialCenter: LatLng(_userLat, _userLng),
            initialZoom: 13.5,
            minZoom: 3.0,
            maxZoom: 18.0,
            interactionOptions: const InteractionOptions(
              flags: InteractiveFlag.all,
            ),
            onTap: (_, __) {
              if (_selectedItem != null) {
                setState(() => _selectedItem = null);
              }
            },
          ),
          children: [
            // PRIMARY (M-map): OpenFreeMap VECTOR tiles — keyless, free,
            // full OSM editor-grade detail (buildings, landuse, footpaths)
            // rendered as crisp vectors with a NATIVE dark style. Falls back
            // honestly to the raster TileLayer while the style loads and
            // permanently if the style cannot be fetched (offline/blocked).
            _buildBaseMapLayer(),
            RichAttributionWidget(
              attributions: [
                TextSourceAttribution(
                  SafeSphereMapConfig.attribution,
                  onTap: () => launchUrl(
                    Uri.parse(SafeSphereMapConfig.attributionUrl),
                    mode: LaunchMode.externalApplication,
                  ),
                ),
              ],
            ),
            if (_hasGpsFix)
              CircleLayer(
                circles: [
                  CircleMarker(
                    point: LatLng(_userLat, _userLng),
                    radius: 400,
                    useRadiusInMeter: true,
                    color: AppColors.teal.withValues(alpha: 0.14),
                    borderColor: AppColors.teal.withValues(alpha: 0.45),
                    borderStrokeWidth: 2,
                  ),
                ],
              ),
            // M4: guidance line — straight ("as the crow flies") path from the
            // user's fix to the selected pin. Honest: it is NOT turn-by-turn
            // routing; the details card still offers real external directions.
            // Caution Areas are hazards to avoid, not destinations — never
            // draw a guidance line toward one.
            if (_hasGpsFix && _selectedItem != null && !_selectedItem!.isHazardReport && _selectedItem!.id != "you"
                && !_selectedItem!.category.toLowerCase().contains('caution'))
              PolylineLayer(
                polylines: [
                  Polyline(
                    points: [
                      LatLng(_userLat, _userLng),
                      LatLng(_selectedItem!.latitude, _selectedItem!.longitude),
                    ],
                    color: AppColors.teal.withValues(alpha: 0.75),
                    strokeWidth: 3.5,
                    pattern: StrokePattern.dashed(segments: const [10, 7]),
                  ),
                ],
              ),
            MarkerLayer(
              markers: [
                // User location pin
                Marker(
                  point: LatLng(_userLat, _userLng),
                  width: 82,
                  height: 86,
                  alignment: Alignment.topCenter,
                  child: GestureDetector(
                    onTap: () {
                      setState(() {
                        _selectedItem = _MapPinItem(
                          id: "you",
                          name: "Your Live Location",
                          category: "Current Location",
                          latitude: _userLat,
                          longitude: _userLng,
                          distanceKm: 0.0,
                          address:
                              "Live GPS Fix (${_userLat.toStringAsFixed(4)}, ${_userLng.toStringAsFixed(4)})",
                          isVerified: true,
                          isHazardReport: false,
                          icon: Icons.my_location,
                          color: AppColors.teal,
                        );
                      });
                      try {
                        _mapController.move(LatLng(_userLat, _userLng), 14.5);
                      } catch (_) {}
                    },
                    child: const _InteractivePin(
                      icon: Icons.my_location,
                      color: AppColors.teal,
                      label: "You",
                      isPulsing: true,
                    ),
                  ),
                ),
                // Verified safety markers + citizen hazard reports at true coordinates
                for (final item in items)
                  Marker(
                    point: LatLng(item.latitude, item.longitude),
                    width: 120,
                    height: 90,
                    alignment: Alignment.topCenter,
                    child: GestureDetector(
                      onTap: () {
                        setState(() => _selectedItem = item);
                        try {
                          _mapController.move(LatLng(item.latitude, item.longitude), 15.0);
                        } catch (_) {}
                      },
                      // Real OSM infrastructure renders as a simple COLORED DOT
                      // (user's scheme: police=blue, hospital=pink,
                      // 24×7=green, pharmacy/fire=yellow) — community pins
                      // keep the full interactive style.
                      child: item.isPlace
                          ? _CategoryDot(
                              icon: item.icon,
                              color: item.color,
                              label: _shortPinLabel(item.name, item.category),
                            )
                          : _InteractivePin(
                              icon: item.icon,
                              color: item.color,
                              label: _shortPinLabel(item.name, item.category),
                              distanceText: _fmtDistance(item.distanceKm),
                              isPulsing: item.isVerified,
                            ),
                    ),
                  ),
              ],
            ),
          ],
        ),
        ),

        // Dedicated Zoom Controls (+ / -)
        Positioned(
          right: 16,
          bottom: _selectedItem != null ? 240 : 85,
          child: _buildZoomControls(),
        ),

        // Honest GPS-off indicator: the map centers on the Delhi fallback
        // until a real fix arrives — never presented as the user's location.
        // M6 UX fix: a prominent tappable CARD (not a tiny chip) so a user who
        // denied location permission understands WHY they see a generic map,
        // and can enable GPS in one tap instead of staring at a broken-looking
        // Delhi view.
        if (!_hasGpsFix)
          Positioned(
            top: 56,
            left: 16,
            right: 16,
            child: GestureDetector(
              onTap: () async {
                await _centerUserLocation();
                await _loadMapData();
                try {
                  _mapController.move(LatLng(_userLat, _userLng), 14.5);
                } catch (_) {}
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFF101A33).withValues(alpha: 0.95),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.amber.withValues(alpha: 0.7), width: 1.5),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.4), blurRadius: 10, offset: const Offset(0, 3)),
                  ],
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: AppColors.amber.withValues(alpha: 0.15),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.gps_off, size: 22, color: AppColors.amber),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            "Location is off — showing a generic area",
                            style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 2),
                          const Text(
                            "Tap to enable GPS and see safety pins near you.",
                            style: TextStyle(color: Colors.white60, fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right, color: AppColors.amber, size: 20),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// On-screen Zoom In / Zoom Out controls for convenient map navigation.
  Widget _buildZoomControls() {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF101A33).withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
        boxShadow: const [
          BoxShadow(color: Colors.black45, blurRadius: 6, offset: Offset(0, 2)),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            icon: const Icon(Icons.add, color: AppColors.teal, size: 20),
            tooltip: "Zoom In",
            constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
            padding: EdgeInsets.zero,
            onPressed: () {
              try {
                final currentZoom = _mapController.camera.zoom;
                _mapController.move(
                  _mapController.camera.center,
                  (currentZoom + 1).clamp(3.0, 18.0),
                );
              } catch (_) {}
            },
          ),
          Container(height: 1, width: 28, color: Colors.white12),
          IconButton(
            icon: const Icon(Icons.remove, color: AppColors.teal, size: 20),
            tooltip: "Zoom Out",
            constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
            padding: EdgeInsets.zero,
            onPressed: () {
              try {
                final currentZoom = _mapController.camera.zoom;
                _mapController.move(
                  _mapController.camera.center,
                  (currentZoom - 1).clamp(3.0, 18.0),
                );
              } catch (_) {}
            },
          ),
        ],
      ),
    );
  }

  Widget _buildDirectoryList(List<_MapPinItem> items) {
    if (items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.location_off, size: 48, color: Colors.white24),
            const SizedBox(height: 12),
            Text(
              "No ${_selectedFilter == "All" ? "" : _selectedFilter} pins found nearby.",
              style: const TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              icon: const Icon(Icons.refresh),
              label: const Text("Refresh"),
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.teal, foregroundColor: Colors.black),
              onPressed: _loadMapData,
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.only(top: 60, bottom: 90, left: 16, right: 16),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        return Card(
          margin: const EdgeInsets.only(bottom: 12),
          color: const Color(0xFF101A33),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: item.color.withValues(alpha: 0.3)),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              setState(() {
                _selectedItem = item;
                _isListView = false;
              });
              try {
                _mapController.move(LatLng(item.latitude, item.longitude), 15.0);
              } catch (_) {}
            },
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: item.color.withValues(alpha: 0.15),
                      shape: BoxShape.circle,
                      border: Border.all(color: item.color, width: 1.5),
                    ),
                    child: Icon(item.icon, color: item.color, size: 22),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                item.name,
                                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.white),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (item.isVerified)
                              const Padding(
                                padding: EdgeInsets.only(left: 4),
                                child: Icon(Icons.verified, size: 14, color: AppColors.teal),
                              ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          item.address ?? "${item.category} • Lat: ${item.latitude.toStringAsFixed(3)}, Lng: ${item.longitude.toStringAsFixed(3)}",
                          style: const TextStyle(fontSize: 12, color: Colors.white60),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: Colors.white10,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          "${_fmtDistance(item.distanceKm)}",
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: item.color),
                        ),
                      ),
                      const SizedBox(height: 6),
                      IconButton(
                        icon: const Icon(Icons.directions, color: AppColors.teal, size: 20),
                        tooltip: "Directions",
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () => _openExternalDirections(item.latitude, item.longitude),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildDetailsCard(_MapPinItem item) {
    final bool isPolice = item.category.toLowerCase().contains('police');
    final bool isHospital = item.category.toLowerCase().contains('hospital') || item.category.toLowerCase().contains('medical');

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF0F182E).withValues(alpha: 0.98),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: item.color.withValues(alpha: 0.6)),
        boxShadow: const [BoxShadow(color: Colors.black87, blurRadius: 14, offset: Offset(0, 4))],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: item.color.withValues(alpha: 0.2),
                  shape: BoxShape.circle,
                ),
                child: Icon(item.icon, color: item.color, size: 20),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.white),
                    ),
                    Text(
                      "${item.category} • ${_fmtDistance(item.distanceKm)} away",
                      style: TextStyle(fontSize: 11, color: item.color),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 18, color: Colors.white60),
                onPressed: () => setState(() => _selectedItem = null),
              ),
            ],
          ),
          if (item.address != null) ...[
            const SizedBox(height: 8),
            Text(item.address!, style: const TextStyle(fontSize: 12, color: Colors.white70, height: 1.3)),
          ],
          // M-votes: up/down arrows ON the alert itself (Reddit-style) —
          // the user should not need to open the thread sheet to vote.
          if (item.isHazardReport) ...[
            const SizedBox(height: 10),
            _DetailsVoteRow(item: item),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  icon: Icon(item.isHazardReport ? Icons.forum_outlined : Icons.directions, size: 16),
                  label: Text(
                    item.isHazardReport ? "Community Thread" : "Directions",
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.teal,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () {
                    if (item.isHazardReport) {
                      Navigator.pushNamed(context, '/alerts');
                    } else {
                      _openExternalDirections(item.latitude, item.longitude);
                    }
                  },
                ),
              ),
              if (item.isHazardReport) ...[
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  icon: const Icon(Icons.directions, size: 16),
                  label: const Text("Map", style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: item.color,
                    side: BorderSide(color: item.color),
                    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () => _openExternalDirections(item.latitude, item.longitude),
                ),
              ],
              if (isPolice || isHospital) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.call, size: 16),
                    label: Text(
                      isPolice ? "Call 112" : "Call 108",
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: item.color,
                      side: BorderSide(color: item.color),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    onPressed: () => _callPhone(isPolice ? "112" : "108"),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  static (IconData, Color) _incidentPinStyle(String type, bool isVerified) {
    final lower = type.toLowerCase();
    IconData icon;
    if (lower == 'dark area') {
      icon = Icons.lightbulb_outline;
    } else if (lower == 'road hazard') {
      icon = Icons.construction;
    } else if (lower == 'flooding') {
      icon = Icons.water_drop_outlined;
    } else if (lower == 'transit issue') {
      icon = Icons.directions_bus_outlined;
    } else if (lower == 'assault') {
      icon = Icons.gpp_bad_outlined;
    } else if (lower == 'theft') {
      icon = Icons.shopping_bag_outlined;
    } else if (lower == 'harassment') {
      icon = Icons.person_off_outlined;
    } else if (lower == 'accident') {
      icon = Icons.car_crash_outlined;
    } else {
      icon = Icons.warning_amber_rounded;
    }
    final Color color = !isVerified
        ? Colors.orange
        : (lower == 'theft' || lower == 'harassment' || lower == 'assault')
            ? AppColors.red
            : (lower == 'dark area' || lower == 'road hazard' || lower == 'flooding' || lower == 'transit issue')
                ? AppColors.purple
                : AppColors.amber;
    return (icon, color);
  }

  Widget _filterChip(String label, {int? count}) {
    final active = _selectedFilter == label;
    final display = count != null && count > 0 ? "$label ($count)" : label;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: FilterChip(
        label: Text(display),
        selected: active,
        onSelected: (_) => setState(() => _selectedFilter = label),
        backgroundColor: const Color(0xFF101A33),
        selectedColor: AppColors.teal.withValues(alpha: 0.25),
        labelStyle: TextStyle(
          color: active ? AppColors.teal : Colors.white70,
          fontWeight: active ? FontWeight.bold : FontWeight.normal,
          fontSize: 12,
        ),
        side: BorderSide(color: active ? AppColors.teal : Colors.white12),
      ),
    );
  }
}

class _MapPinItem {
  final String id;
  final String name;
  final String category;
  final double latitude;
  final double longitude;
  final double distanceKm;
  final String? address;
  final bool isVerified;
  final bool isHazardReport;
  /// True for real OSM infrastructure dots (hospital/police/24×7…) —
  /// rendered as a simple colored DOT instead of the community pin style.
  final bool isPlace;
  final IconData icon;
  final Color color;
  final int upvotes;
  final int downvotes;

  const _MapPinItem({
    required this.id,
    required this.name,
    required this.category,
    required this.latitude,
    required this.longitude,
    required this.distanceKm,
    this.address,
    required this.isVerified,
    required this.isHazardReport,
    this.isPlace = false,
    required this.icon,
    required this.color,
    this.upvotes = 0,
    this.downvotes = 0,
  });
}

class _PointerTailPainter extends CustomPainter {
  final Color color;
  const _PointerTailPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width / 2, size.height)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Compact Reddit-style vote row for the map's alert details card.
/// Optimistic tally + honest server-error feedback; guests get the
/// sign-in prompt; the backend still rejects self-votes (CANNOT_VOTE_OWN_REPORT).
class _DetailsVoteRow extends StatefulWidget {
  final _MapPinItem item;
  const _DetailsVoteRow({required this.item});

  @override
  State<_DetailsVoteRow> createState() => _DetailsVoteRowState();
}

class _DetailsVoteRowState extends State<_DetailsVoteRow> {
  late int _up = widget.item.upvotes;
  late int _down = widget.item.downvotes;
  String? _myVote;
  bool _busy = false;

  Future<void> _cast(String vote) async {
    if (_busy) return;
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    final auth = AuthService.instance;
    if (!auth.isAuthenticated) {
      if (mounted) {
        setState(() => _busy = false);
        messenger.showSnackBar(const SnackBar(
          content: Text("Sign in with a verified account to upvote or downvote."),
          backgroundColor: Colors.amber,
        ));
      }
      return;
    }
    final result = await auth.voteReport(reportId: widget.item.id, vote: vote);
    if (!mounted) return;
    if (result != null) {
      setState(() {
        final wasMine = _myVote;
        if (wasMine == vote) {
          // switch toggle: counts adjust on refresh; keep optimistic simple
        } else if (wasMine == null) {
          if (vote == 'confirm') _up++; else _down++;
        } else {
          if (vote == 'confirm') { _up++; _down = (_down - 1).clamp(0, 1 << 31); }
          else { _down++; _up = (_up - 1).clamp(0, 1 << 31); }
        }
        _myVote = vote;
        _busy = false;
      });
    } else {
      setState(() => _busy = false);
      messenger.showSnackBar(SnackBar(
        content: Text(auth.lastVoteError ?? "Vote could not be recorded."),
        backgroundColor: Colors.redAccent,
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        _VoteArrow(
          icon: Icons.arrow_upward_rounded,
          color: _myVote == 'confirm' ? AppColors.teal : Colors.white60,
          count: _up,
          active: _myVote == 'confirm',
          busy: _busy,
          onTap: () => _cast('confirm'),
        ),
        const SizedBox(width: 14),
        _VoteArrow(
          icon: Icons.arrow_downward_rounded,
          color: _myVote == 'decline' ? Colors.redAccent : Colors.white60,
          count: _down,
          active: _myVote == 'decline',
          busy: _busy,
          onTap: () => _cast('decline'),
        ),
        const SizedBox(width: 10),
        Text(
          "\$_up confirms • 7:3 ratio • min 10 supporters",
          style: const TextStyle(color: Colors.white38, fontSize: 10),
        ),
      ],
    );
  }
}

class _VoteArrow extends StatelessWidget {
  final IconData icon;
  final Color color;
  final int count;
  final bool active;
  final bool busy;
  final VoidCallback onTap;

  const _VoteArrow({
    required this.icon,
    required this.color,
    required this.count,
    required this.active,
    required this.busy,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: busy ? null : onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: active ? 0.8 : 0.3), width: active ? 1.5 : 0.8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 4),
            Text('$count', style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.bold)),
          ],
        ),
      ),
    );
  }
}

/// M-map: colored DOT for real OSM infrastructure — the user's scheme:
/// police = blue dot, hospital = pink dot, 24×7 = green dot,
/// pharmacy/fire = yellow dot. A compact category-colored circle with a
/// white icon and a small name label — instantly scannable on the dark map.
class _CategoryDot extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String label;

  const _CategoryDot({
    required this.icon,
    required this.color,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 26,
          height: 26,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 2),
            boxShadow: [
              BoxShadow(
                color: color.withValues(alpha: 0.6),
                blurRadius: 8,
                spreadRadius: 1,
              ),
              BoxShadow(
                color: color.withValues(alpha: 0.22),
                blurRadius: 18,
                spreadRadius: 4,
              ),
            ],
          ),
          child: Icon(icon, color: Colors.white, size: 14),
        ),
        const SizedBox(height: 2),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.85),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: color.withValues(alpha: 0.5)),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 9,
              color: color,
              fontWeight: FontWeight.bold,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

class _InteractivePin extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String label;
  final String? distanceText;
  final bool isPulsing;

  const _InteractivePin({
    required this.icon,
    required this.color,
    required this.label,
    this.distanceText,
    this.isPulsing = false,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // Glowing Pin Head
        Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.35),
            shape: BoxShape.circle,
            border: Border.all(color: color, width: 2),
            // M4: category-tinted glow halo — multi-tier neon aura so refuges pop on dark tiles at night.
            boxShadow: [
              BoxShadow(
                color: color.withValues(alpha: isPulsing ? 0.90 : 0.65),
                blurRadius: isPulsing ? 18 : 10,
                spreadRadius: isPulsing ? 4 : 2,
              ),
              BoxShadow(
                color: color.withValues(alpha: 0.35),
                blurRadius: 24,
                spreadRadius: 6,
              ),
            ],
          ),
          child: Center(
            child: Icon(icon, color: Colors.white, size: 15),
          ),
        ),
        // Downward Pointer Needle / Arrow
        CustomPaint(
          size: const Size(8, 5),
          painter: _PointerTailPainter(color: color),
        ),
        // Luminous Beacon Anchor Point
        Container(
          width: 3.5,
          height: 3.5,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: color,
                blurRadius: 5,
                spreadRadius: 2,
              ),
            ],
          ),
        ),
        const SizedBox(height: 1),
        // Pin Label Badge
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.88),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: color.withValues(alpha: 0.5)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 108),
                child: Text(
                  label,
                  style: TextStyle(fontSize: 10, color: color, fontWeight: FontWeight.bold),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
              if (distanceText != null)
                Text(
                  distanceText!,
                  style: const TextStyle(fontSize: 8, color: Colors.white70),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
        ),
      ],
    );
  }
}
