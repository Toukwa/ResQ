import '../../shared/place_label.dart';
import '../../shared/place_lookup.dart';
import '../../shared/nearby_landmarks_card.dart';
import '../../shared/list_paging.dart';
import '../../shared/resq_loader.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import '../../shared/map_format.dart';
import '../../shared/vehicle_markers.dart';
import '../../shared/status_style.dart' hide statusColor;
import '../../shared/status_style.dart' as status_style show statusColor;
import '../../shared/resq_dialog.dart';
import '../../shared/closed_reports_tabs.dart';
import '../../shared/search_shortcut.dart';
import '../../shared/prank_warning_dialog.dart';
import '../../shared/voice_note.dart';
import '../../shared/not_sure_card.dart';
import '../../shared/severity_gate.dart';
import '../../shared/overdue_badge.dart';
import '../../shared/resq_dropdown.dart';
import '../../shared/incident_details_dialog.dart';
import 'package:intl/intl.dart';
import 'package:rxdart/rxdart.dart';
import '../../services/arrival_geofence.dart';
import '../../services/incident_data.dart';
import '../../shared/incident_format.dart';
import '../../services/live_socket.dart' as io;

import '../admin_service.dart';
import '../../shared/image_gallery_widget.dart';
import '../../services/theme_service.dart';
import '../../shared/sim_balance_indicator.dart';
import '../../shared/resq_toast.dart';

class AdminVehiclesTab extends StatefulWidget {
  final String searchFilter;
  final int adminId;
  final String department;
  final VoidCallback onRefreshNeeded;

  const AdminVehiclesTab({
    super.key,
    this.searchFilter = '',
    this.adminId = 1,
    this.department = 'ALL',
    required this.onRefreshNeeded,
  });

  @override
  State<AdminVehiclesTab> createState() => _AdminVehiclesTabState();
}

class _AdminVehiclesTabState extends State<AdminVehiclesTab> {
  // ── State variables ─────────────────────────────────────────────────────────
  List<dynamic> _incidents = [];
  List<dynamic> _vehicles = [];
  bool _isLoading = true;
  String? _errorMessage;
  final _searchFocus = FocusNode(); // Ctrl+F lands here
  bool _isActionInProgress = false;

  String _localSearchQuery = '';
  int? _selectedRequestId;
  /// Units picked on the right panel; all of them go out on one dispatch.
  final Set<int> _selectedVehicleIds = {};
  final _overdueAlarm = OverdueAlarm();
  String _bottomTabFilter = 'Declined';
  String _selectedQueueFilter = 'All';
  String _unitFilter = 'All'; // Available Units chips
  int _closedPage = 1; // closed reports panel
  static const _closedPerPage = 6;

  io.Socket? _socket;
  final PublishSubject<void> _debounce = PublishSubject<void>();
  StreamSubscription<void>? _debounceSubscription;

  // ── Lifecycle ────────────────────────────────────────────────────────────────
  @override
  void initState() {
    super.initState();
    SearchShortcut.register(_searchFocus);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _fetchData();
        _connectSocket();
      }
    });
    // Debounce rapid socket events into a single _fetchData call
    _debounceSubscription = _debounce
        .debounceTime(const Duration(milliseconds: 500))
        .listen((_) {
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _fetchData(showLoading: false);
        });
      }
    });
  }

  @override
  void dispose() {
    SearchShortcut.unregister(_searchFocus);
    _searchFocus.dispose();
    _offlineRecheck?.cancel();
    _socket?.disconnect();
    _socket?.dispose();
    _debounce.close();
    _debounceSubscription?.cancel();
    super.dispose();
  }

  void _connectSocket() {
    try {
      _socket = io.liveEvents(autoConnect: false);
      _socket!.connect();
      // Route all updates through debounce to avoid concurrent setState calls
      for (final event in ['refreshIncidentQueueEvent', 'refreshManagementData', 'vehicleUpdate']) {
        _socket!.on(event, (_) => _debounce.add(null));
      }
      _socket!.on('vehicleLocationUpdated', _onVehicleLocation);
    } catch (_) {}
    // A tracker that goes silent only shows as Offline after a reload, so recheck every minute
    _offlineRecheck = Timer.periodic(const Duration(minutes: 1), (_) => _debounce.add(null));
  }

  Timer? _offlineRecheck;

  /// A tracker just reported: if its vehicle is shown as Offline, show its real status again.
  void _onVehicleLocation(dynamic data) {
    if (!mounted || data is! Map) return;
    final id = data['vehicle_ID']?.toString();
    final idx = _vehicles.indexWhere((v) => v is Map && (v['vehicle_ID'] ?? v['id'])?.toString() == id);
    if (idx == -1) {
      _debounce.add(null);
      return;
    }
    final v = Map<String, dynamic>.from(_vehicles[idx] as Map);
    if (v['computed_status'] == 'Offline') v['computed_status'] = v['status'];
    // Keep every position current: the arrival check below needs it
    v['latitude'] = data['latitude'];
    v['longitude'] = data['longitude'];
    setState(() => _vehicles[idx] = v);
    _announceUnitsNearScene();
  }

  /// Reports whose "near the scene" prompt was already announced, or dismissed with "Not yet".
  final Set<int> _arrivalAnnounced = {};
  final Set<int> _arrivalDismissed = {};

  /// This department's units within the geofence of [req], unless already arrived or dismissed.
  List<NearbyUnit> _unitsNearScene(dynamic req) {
    if (req is! Map || _arrivalDismissed.contains(_getReqId(req))) return const [];
    final s = IncidentData.statusFor(req, widget.department).toLowerCase();
    if (!['en route', 'en_route', 'dispatched', 'in progress'].contains(s)) return const [];
    return ArrivalGeofence.unitsNearScene(req, _vehicles, widget.department);
  }

  /// First time a unit enters a report's geofence: a one-off prompt. Nothing is marked
  /// as arrived until the admin confirms.
  void _announceUnitsNearScene() {
    if (!mounted) return;
    for (final req in _departmentIncidents) {
      final units = _unitsNearScene(req);
      final id = _getReqId(req);
      if (units.isEmpty || !_arrivalAnnounced.add(id)) continue;
      ScaffoldMessenger.of(context).showResqSnackBar(SnackBar(
        backgroundColor: const Color(0xFF6D28D9),
        duration: const Duration(seconds: 12),
        behavior: SnackBarBehavior.floating,
        content: Text('Report #$id: System detects responders are near the scene. Confirm their arrival?'),
        action: SnackBarAction(label: 'CONFIRM', textColor: Colors.white, onPressed: () => _handleArrived(id)),
      ));
    }
  }

  Future<void> _fetchData({bool showLoading = true}) async {
    // _isLoading is already true on first call — only set it for explicit refreshes
    if (showLoading && mounted && !_isLoading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _isLoading = true);
      });
    }
    try {
      final results = await Future.wait([
        AdminService.getActiveIncidentsList(),
        AdminService.getVehicles(),
      ]);
      final incidents = results[0] ?? [];
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            setState(() {
              _incidents = incidents;
              _vehicles = results[1] ?? [];
              _overdueAlarm.check([
                for (final i in incidents)
                  if (i is Map && IncidentData.statusFor(i, widget.department) == 'Pending')
                    (id: _getReqId(i), overdue: overdueFor(i) != null),
              ]);
              _isLoading = false;
              _errorMessage = null;
            });
            _announceUnitsNearScene();
          }
        });
      }
    } catch (e) {
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            setState(() {
              _isLoading = false;
              _errorMessage = 'Failed to load data. Please retry.';
            });
          }
        });
      }
    }
  }

  // ── Helper methods ───────────────────────────────────────────────────────────
  int _getReqId(dynamic req) {
    if (req is! Map) return 0;
    return int.tryParse(
            (req['Request_Id'] ?? req['requestId'] ?? req['id'] ?? '0')
                .toString()) ??
        0;
  }

  String _formatReqIdStr(dynamic req) {
    final id = _getReqId(req);
    return id == 0 ? '—' : 'REQ-${id.toString().padLeft(4, '0')}';
  }

  String _formatTime(dynamic raw) {
    if (raw == null) return '—';
    dynamic timeVal = raw;
    if (raw is Map) {
      timeVal = raw['SOS_timeStamp'] ??
          raw['sos_timestamp'] ??
          raw['sos_timeStamp'] ??
          raw['rawTimestamp'] ??
          raw['timeString'] ??
          raw['created_at'] ??
          raw['createdAt'] ??
          raw['time'] ??
          raw['Time'] ??
          raw['timestamp'] ??
          raw['date_created'] ??
          raw['date'];
    }
    if (timeVal == null) return '—';
    final str = timeVal.toString().trim();
    if (str.isEmpty || str == 'null' || str == '—') return '—';

    // 1. Check if 24-hr format HH:mm or HH:mm:ss like "16:14"
    final timeMatch = RegExp(r'^(\d{1,2}):(\d{2})(?::\d{2})?$').firstMatch(str);
    if (timeMatch != null) {
      int hour = int.parse(timeMatch.group(1)!);
      int minute = int.parse(timeMatch.group(2)!);
      final period = hour >= 12 ? 'PM' : 'AM';
      hour = hour % 12;
      if (hour == 0) hour = 12;
      final minStr = minute.toString().padLeft(2, '0');
      final hourStr = hour.toString().padLeft(2, '0');
      return '$hourStr:$minStr $period';
    }

    try {
      final dt = DateTime.parse(str).toLocal();
      return DateFormat('MMM d, h:mm a').format(dt);
    } catch (_) {
      final ms = int.tryParse(str);
      if (ms != null) {
        final dt = DateTime.fromMillisecondsSinceEpoch(ms > 10000000000 ? ms : ms * 1000).toLocal();
        return DateFormat('MMM d, h:mm a').format(dt);
      }
      return str;
    }
  }

  IconData _getEmergencyIcon(dynamic req) => emergencyTypeStyle(req)['icon'] as IconData;


  bool _isIncidentForDepartment(dynamic req) => IncidentData.isForDepartment(req, widget.department);

  /// Department-filtered list of ALL incidents.
  List<dynamic> get _departmentIncidents {
    return _incidents.where((req) => _isIncidentForDepartment(req)).toList();
  }

  /// Active incidents queue (excludes Cancelled / Declined).
  List<dynamic> get _activeIncidentsForDept {
    final query = (widget.searchFilter.isNotEmpty ? widget.searchFilter : _localSearchQuery).toLowerCase().trim();

    return _departmentIncidents.where((req) {
      if (req is! Map) return false;

      final status = IncidentData.statusFor(req, widget.department, 'Pending');

      // Filter by selected Queue dropdown filter
      final label = reportStatusLabel(status);
      final shown = switch (_selectedQueueFilter) {
        'All' => isOpenStatus(status),
        'En Route' => label == 'En Route' || label == 'Arrived',
        _ => label == _selectedQueueFilter,
      };
      if (!shown) return false;

      // Search query filter
      if (query.isNotEmpty) {
        final idStr = _formatReqIdStr(req).toLowerCase();
        final typeStr = (req['Emergency_Type'] ?? req['type'] ?? req['incType'] ?? '').toString().toLowerCase();
        final locStr = (req['Barangay'] ?? req['barangay'] ?? req['location'] ?? req['location_name'] ?? '').toString().toLowerCase();
        final nameStr = (req['Citizen_Name'] ?? req['reportedBy'] ?? req['residentName'] ?? '').toString().toLowerCase();
        final descStr = (req['Description'] ?? req['description'] ?? '').toString().toLowerCase();

        return idStr.contains(query) ||
            typeStr.contains(query) ||
            locStr.contains(query) ||
            nameStr.contains(query) ||
            descStr.contains(query);
      }

      return true;
    }).toList();
  }

  /// Cancelled / Declined incidents list for the separate bottom container.
  List<dynamic> get _cancelledIncidentsForDept {
    final query = (widget.searchFilter.isNotEmpty ? widget.searchFilter : _localSearchQuery).toLowerCase().trim();

    return _departmentIncidents.where((req) {
      if (req is! Map) return false;

      final status = IncidentData.statusFor(req, widget.department, '').toLowerCase();
      if (status != 'cancelled' && status != 'declined') return false;

      if (query.isNotEmpty) {
        final idStr = _formatReqIdStr(req).toLowerCase();
        final typeStr = (req['Emergency_Type'] ?? req['type'] ?? req['incType'] ?? '').toString().toLowerCase();
        final locStr = (req['Barangay'] ?? req['barangay'] ?? req['location'] ?? '').toString().toLowerCase();

        return idStr.contains(query) || typeStr.contains(query) || locStr.contains(query);
      }

      return true;
    }).toList();
  }


  /// Invalid (prank) reports: closed after the warning was unlocked.
  List<dynamic> get _invalidIncidentsForDept {
    final query = (widget.searchFilter.isNotEmpty ? widget.searchFilter : _localSearchQuery).toLowerCase().trim();

    return _departmentIncidents.where((req) {
      if (req is! Map) return false;

      final status = IncidentData.statusFor(req, widget.department, '').toLowerCase();
      if (status != 'invalid') return false;

      if (query.isNotEmpty) {
        final idStr = _formatReqIdStr(req).toLowerCase();
        final typeStr = (req['Emergency_Type'] ?? req['type'] ?? req['incType'] ?? '').toString().toLowerCase();
        final locStr = (req['Barangay'] ?? req['barangay'] ?? req['location'] ?? '').toString().toLowerCase();

        return idStr.contains(query) || typeStr.contains(query) || locStr.contains(query);
      }

      return true;
    }).toList();
  }

  /// Completed incidents list for the separate bottom container.
  List<dynamic> get _completedIncidentsForDept {
    final query = (widget.searchFilter.isNotEmpty ? widget.searchFilter : _localSearchQuery).toLowerCase().trim();

    return _departmentIncidents.where((req) {
      if (req is! Map) return false;

      final status = IncidentData.statusFor(req, widget.department, '').toLowerCase();
      if (status != 'completed') return false;

      if (query.isNotEmpty) {
        final idStr = _formatReqIdStr(req).toLowerCase();
        final typeStr = (req['Emergency_Type'] ?? req['type'] ?? req['incType'] ?? '').toString().toLowerCase();
        final locStr = (req['Barangay'] ?? req['barangay'] ?? req['location'] ?? '').toString().toLowerCase();

        return idStr.contains(query) || typeStr.contains(query) || locStr.contains(query);
      }

      return true;
    }).toList();
  }

  Map<String, dynamic>? get _activeRequest {
    if (_incidents.isEmpty) return null;
    final match = _incidents.firstWhere(
      (req) => _getReqId(req) == _selectedRequestId,
      orElse: () => _activeIncidentsForDept.isNotEmpty ? _activeIncidentsForDept.first : _incidents.first,
    );
    return Map<String, dynamic>.from(match as Map);
  }

  String _getVehicleStatus(Map<String, dynamic> v) => vehicleStatus(v);

  /// This agency's vehicles, matched the same way as everywhere else (name or ID).
  List<dynamic> get _filteredVehicles =>
      _vehicles.where((v) => v is Map && isVehicleForDepartment(v, widget.department.toUpperCase().trim())).toList();

  /// Opens a report. A pending one gets its nearest available unit ticked, so
  /// Accept & Dispatch is a single tap (the admin can still change the pick).
  void _selectRequest(dynamic req) {
    setState(() {
      _selectedRequestId = _getReqId(req);
      _selectedVehicleIds.clear();
      if (req is! Map || IncidentData.statusFor(req, widget.department) != 'Pending') return;
      final nearest = _nearestAvailableUnit(req);
      if (nearest != null) _selectedVehicleIds.add(nearest);
    });
  }

  /// Closest available unit by straight-line distance; units without a GPS fix
  /// come last, so one is still picked when none report a position.
  int? _nearestAvailableUnit(Map req) {
    final lat = double.tryParse('${req['latitude']}');
    final lng = double.tryParse('${req['longitude']}');
    int? best;
    var bestMeters = double.infinity;
    for (final v in availableVehiclesFor(_vehicles, widget.department)) {
      if (v is! Map) continue;
      final id = int.tryParse('${v['Vehicle_ID'] ?? v['vehicle_ID'] ?? v['vehicle_id'] ?? v['id']}');
      if (id == null) continue;
      final vLat = double.tryParse('${v['latitude']}');
      final vLng = double.tryParse('${v['longitude']}');
      final meters = lat == null || lng == null || vLat == null || vLng == null
          ? double.maxFinite
          : const Distance()(LatLng(lat, lng), LatLng(vLat, vLng));
      if (best == null || meters < bestMeters) {
        best = id;
        bestMeters = meters;
      }
    }
    return best;
  }

  Future<void> _handleAcceptRequest(int reqId) async {
    if (!await ensureSeverityRated(context, reqId, reason: 'Required before responding', blockIfCannotRate: false) || !mounted) return;
    setState(() => _isActionInProgress = true);
    final success = await AdminService.updateIncidentStatus(
      reqId: reqId,
      status: 'Accepted',
      department: widget.department,
    );
    setState(() => _isActionInProgress = false);

    if (mounted) {
      if (success) {
        ScaffoldMessenger.of(context).showResqSnackBar(
          const SnackBar(
            content: Text('Request accepted successfully!'),
            backgroundColor: AppColors.success,
          ),
        );
        _fetchData(showLoading: false);
        widget.onRefreshNeeded();
      } else {
        ScaffoldMessenger.of(context).showResqSnackBar(
          const SnackBar(
            content: Text('Failed to accept request.'),
            backgroundColor: AppColors.danger,
          ),
        );
      }
    }
  }

  Future<void> _handleDenyRequest(int reqId) async {
    // One wrong tap shouldn't turn away an emergency
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => ResqDialog(
        icon: Icons.cancel_rounded,
        color: statusColorOf('Declined'),
        title: 'Decline this report?',
        subtitle: 'REQ-${reqId.toString().padLeft(4, '0')}',
        primaryLabel: 'Decline',
        primaryIcon: Icons.cancel_rounded,
        onPrimary: () => Navigator.pop(ctx, true),
        child: Text(
          'Your agency will not respond to it, and the reporter will see it as declined.',
          style: TextStyle(fontSize: 13, height: 1.4, color: ThemeService.instance.textSecondary),
        ),
      ),
    );
    if (sure != true || !mounted) return;
    if (!await ensureSeverityRated(context, reqId, reason: 'Required before responding', blockIfCannotRate: false) || !mounted) return;
    setState(() => _isActionInProgress = true);
    final success = await AdminService.updateIncidentStatus(
      reqId: reqId,
      status: 'Declined',
      department: widget.department,
    );
    setState(() => _isActionInProgress = false);

    if (mounted) {
      if (success) {
        ScaffoldMessenger.of(context).showResqSnackBar(
          const SnackBar(
            content: Text('Request declined.'),
            backgroundColor: AppColors.danger,
          ),
        );
        _fetchData(showLoading: false);
        widget.onRefreshNeeded();
      } else {
        ScaffoldMessenger.of(context).showResqSnackBar(
          const SnackBar(
            content: Text('Failed to decline request.'),
            backgroundColor: AppColors.danger,
          ),
        );
      }
    }
  }

  /// The tracker is silent (Offline), but the unit itself was never sent anywhere.
  bool _isOfflineButFree(Map v) =>
      _getVehicleStatus(Map<String, dynamic>.from(v)) == 'Offline' && '${v['status'] ?? 'Available'}'.toLowerCase() == 'available';

  Future<void> _handleDispatchUnits(int reqId, List<int> vehicleIds) async {
    final offline = [
      for (final v in _vehicles)
        if (v is Map && vehicleIds.contains(int.tryParse('${v['vehicle_ID'] ?? v['id']}')) && _isOfflineButFree(v))
          '${v['plate_no'] ?? 'Unit #${v['vehicle_ID']}'}',
    ];
    if (offline.isNotEmpty) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => ResqDialog(
          icon: Icons.gps_off_rounded,
          color: _amber,
          title: 'Send a unit with no live location?',
          subtitle: offline.join(', '),
          primaryLabel: 'Send anyway',
          primaryIcon: Icons.send_rounded,
          onPrimary: () => Navigator.pop(ctx, true),
          child: Text(
            'Its GPS tracker has not reported in the last 10 minutes, so you will not see it move on the map. '
            'Confirm by radio or phone that the crew is ready.',
            style: TextStyle(fontSize: 13, height: 1.4, color: ThemeService.instance.textSecondary),
          ),
        ),
      );
      if (go != true || !mounted) return;
    }
    if (!await ensureSeverityRated(context, reqId) || !mounted) return;
    setState(() => _isActionInProgress = true);
    var failed = 0;
    String? reason;
    for (final vehicleId in vehicleIds) {
      final res = await AdminService.dispatchVehicle(
        reqId: reqId,
        vehicleId: vehicleId,
        adminId: widget.adminId,
        department: widget.department,
      );
      if (res != null && res.startsWith(AdminService.dispatchFailed)) {
                failed++;
                reason = res.contains(': ') ? res.split(': ').last : reason;
              }
    }
    final message = failed == 0
        ? (vehicleIds.length == 1 ? 'Unit dispatched!' : '${vehicleIds.length} units dispatched!')
        : '$failed of ${vehicleIds.length} units failed to dispatch${reason == null ? '' : ' ($reason)'}';
    setState(() {
      _isActionInProgress = false;
      _selectedVehicleIds.clear();
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showResqSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: AppColors.brand,
        ),
      );
      await _fetchData(showLoading: false);
      widget.onRefreshNeeded();
    }
  }

  /// Soft prompt when a unit is inside the geofence: the admin confirms or waits.
  Widget _buildNearScenePrompt(dynamic reqIdNum, List<NearbyUnit> units) {
    final id = int.parse(reqIdNum.toString());
    final who = units.map((u) => '${u.plate} (${u.meters} m)').join(', ');
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF8B5CF6).withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFF8B5CF6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.radar_rounded, color: Color(0xFF8B5CF6), size: 18),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'System detects responders are near the scene. Confirm their arrival?',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF6D28D9)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text('Within ${ArrivalGeofence.radiusMeters} m: $who',
              style: const TextStyle(fontSize: 11, color: Color(0xFF7C3AED))),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => setState(() => _arrivalDismissed.add(id)),
                child: const Text('Not yet', style: TextStyle(color: Color(0xFF7C3AED))),
              ),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                onPressed: _isActionInProgress ? null : () => _handleArrived(id),
                icon: const Icon(Icons.place_rounded, size: 16),
                label: const Text('Confirm Arrival', style: TextStyle(fontWeight: FontWeight.bold)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF8B5CF6),
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// This department's units reached the scene; the citizen sees "Arrived".
  Future<void> _handleArrived(int reqId) async {
    if (!await ensureSeverityRated(context, reqId, reason: 'Required before responding', blockIfCannotRate: false) || !mounted) return;
    setState(() => _isActionInProgress = true);
    final success = await AdminService.updateIncidentStatus(
      reqId: reqId,
      status: 'Arrived',
      department: widget.department,
    );
    setState(() => _isActionInProgress = false);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showResqSnackBar(SnackBar(
      content: Text(success ? 'Marked as arrived. The citizen has been notified.' : 'Failed to mark as arrived.'),
      backgroundColor: success ? const Color(0xFF8B5CF6) : AppColors.danger,
    ));
    if (success) {
      await _fetchData(showLoading: false);
      widget.onRefreshNeeded();
    }
  }

  Future<void> _handleCompleteRequest(int reqId) async {
    // Closing frees the units and ends the citizen's report, so ask first
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => ResqDialog(
        icon: Icons.task_alt_rounded,
        color: statusColorOf('Completed'),
        title: 'Mark as completed?',
        subtitle: 'REQ-${reqId.toString().padLeft(4, '0')}',
        primaryLabel: 'Complete',
        primaryIcon: Icons.task_alt_rounded,
        onPrimary: () => Navigator.pop(ctx, true),
        child: Text(
          'Your units on this report become available again, and the reporter is told it is resolved.',
          style: TextStyle(fontSize: 13, height: 1.4, color: ThemeService.instance.textSecondary),
        ),
      ),
    );
    if (sure != true || !mounted) return;
    if (!await ensureSeverityRated(context, reqId, reason: 'Required before responding', blockIfCannotRate: false) || !mounted) return;
    setState(() => _isActionInProgress = true);
    final success = await AdminService.updateIncidentStatus(
      reqId: reqId,
      status: 'Completed',
      department: widget.department,
    );
    setState(() => _isActionInProgress = false);

    if (mounted) {
      if (success) {
        ScaffoldMessenger.of(context).showResqSnackBar(
          const SnackBar(
            content: Text('Incident completed! Assigned vehicle is now Available.'),
            backgroundColor: AppColors.success,
          ),
        );
        await _fetchData(showLoading: false);
        widget.onRefreshNeeded();
      } else {
        ScaffoldMessenger.of(context).showResqSnackBar(
          const SnackBar(
            content: Text('Failed to complete incident.'),
            backgroundColor: AppColors.danger,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Center(
        child: ResqLoader(color: AppColors.brand),
      );
    }

    if (_errorMessage != null) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(_errorMessage!, style: const TextStyle(color: AppColors.danger)),
            const SizedBox(height: 12),
            ElevatedButton(
              onPressed: () => _fetchData(),
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.brand),
              child: const Text('Retry', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      );
    }

    final activeReq = _activeRequest;
    final ts = ThemeService.instance;

    return Container(
      color: ts.pageBackground,
      padding: const EdgeInsets.all(20.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Column 1: Request Queue & Separate Cancelled Box
          SizedBox(
            width: 320,
            child: Column(
              children: [
                Expanded(
                  flex: 3,
                  child: _buildRequestQueueColumn(),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 160,
                  child: _buildCancelledRequestsColumn(),
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),

          // Column 2: Selected Request Detail View
          Expanded(
            flex: 6,
            child: activeReq != null
                ? _buildRequestDetailsColumn(activeReq)
                : _buildEmptyState('Select a request to view details'),
          ),
          const SizedBox(width: 16),

          // Column 3: Available Units
          SizedBox(
            width: 320,
            child: _buildAvailableUnitsColumn(activeReq),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(String message) {
    final ts = ThemeService.instance;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      decoration: BoxDecoration(
        color: ts.cardBackground,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: ts.borderColor),
      ),
      child: Center(
        child: Text(
          message,
          style: TextStyle(color: ts.textSecondary, fontSize: 13),
        ),
      ),
    );
  }

  // ==========================================
  // COLUMN 1: REQUEST QUEUE (ACTIVE ONLY)
  // ==========================================
  Widget _buildRequestQueueColumn() {
    final ts = ThemeService.instance;
    final activeList = _activeIncidentsForDept;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ts.cardBackground,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: ts.borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Text(
                    'Request Queue',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: ts.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: themedBg(const Color(0xFFFFF3EC)),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '${activeList.length}',
                      style: const TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: AppColors.brand,
                      ),
                    ),
                  ),
                ],
              ),
              _buildCustomDropdown(),
            ],
          ),
          const SizedBox(height: 12),

          // Search Box
          Container(
            height: 36,
            decoration: BoxDecoration(
              color: ts.isDark ? const Color(0xFF1E293B) : ThemeService.instance.inputBackground,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: ts.isDark ? const Color(0xFF334155) : Colors.transparent),
            ),
            child: TextField(
              onChanged: (val) => setState(() => _localSearchQuery = val),
              focusNode: _searchFocus,
              style: TextStyle(fontSize: 12, color: ts.isDark ? Colors.white : Colors.black87),
              decoration: InputDecoration(
                hintText: 'Search requests...',
                hintStyle: TextStyle(fontSize: 12, color: ts.isDark ? const Color(0xFF64748B) : ThemeService.instance.textMuted),
                prefixIcon: Icon(Icons.search, size: 18, color: ts.isDark ? const Color(0xFF64748B) : ThemeService.instance.textMuted),
                border: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
          const SizedBox(height: 12),

          // Active Requests Cards List
          Expanded(
            child: activeList.isEmpty
                ? const Center(
                    child: Text(
                      'No active emergency requests',
                      style: TextStyle(fontSize: 12, color: Color(0xFF9E9E9E)),
                    ),
                  )
                : ListView.separated(
                    itemCount: activeList.length,
                    separatorBuilder: (context, index) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final req = activeList[index];
                      final reqId = _getReqId(req);
                      final isSelected = reqId == _selectedRequestId;
                      return _buildRequestQueueCard(req, isSelected);
                    },
                  ),
          ),
        ],
      ),
    );
  }

  // ==========================================
  // SEPARATE BOTTOM CONTAINER: CANCELLED & COMPLETED REQUESTS
  // ==========================================
  Widget _buildCancelledRequestsColumn() {
    final tab = _bottomTabFilter;
    final list = tab == 'Invalid' ? _invalidIncidentsForDept : tab == 'Declined' ? _cancelledIncidentsForDept : _completedIncidentsForDept;
    final containerBg = ClosedReportsTabs.panel(tab).bg;
    final containerBorder = ClosedReportsTabs.panel(tab).border;
    if (_closedPage > pageCount(list.length, _closedPerPage)) _closedPage = pageCount(list.length, _closedPerPage);
    final shown = pageOf(list, _closedPage, _closedPerPage);

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: containerBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: containerBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClosedReportsHeader(
            selected: tab,
            count: list.length,
            onSelect: (t) => setState(() {
              _bottomTabFilter = t;
              _closedPage = 1;
            }),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: list.isEmpty
                ? Center(
                    child: Text(
                      ClosedReportsTabs.emptyText(tab),
                      style: const TextStyle(fontSize: 11, color: Color(0xFFA0A0A0)),
                    ),
                  )
                : ListView.separated(
                    itemCount: shown.length,
                    separatorBuilder: (context, index) => const SizedBox(height: 6),
                    itemBuilder: (context, index) {
                      final req = shown[index];
                      final reqId = _getReqId(req);
                      final isSelected = reqId == _selectedRequestId;
                      return _buildCancelledCard(req, isSelected);
                    },
                  ),
          ),
          PageBar(
            padding: const EdgeInsets.only(top: 4),
            page: _closedPage,
            total: list.length,
            pageSize: _closedPerPage,
            onPage: (p) => setState(() => _closedPage = p),
          ),
        ],
      ),
    );
  }

  Widget _buildCancelledCard(Map<String, dynamic> req, bool isSelected) {
    final reqIdStr = _formatReqIdStr(req);
    final type = (req['Emergency_Type'] ?? req['type'] ?? req['incType'] ?? 'Emergency').toString();
    final status = IncidentData.statusFor(req, widget.department, 'Declined');
    final isCompleted = status.toLowerCase() == 'completed';
    final isInvalid = status.toLowerCase() == 'invalid';
    final ts = ThemeService.instance;

    final primaryColor = isInvalid
        ? ClosedReportsTabs.textOf('Invalid')
        : isCompleted
        ? (ts.isDark ? const Color(0xFF4ADE80) : AppColors.success)
        : (ts.isDark ? const Color(0xFFF87171) : AppColors.danger);

    final selBgColor = isCompleted
        ? (ts.isDark ? const Color(0xFF064E3B) : const Color(0xFFDCFCE7))
        : (ts.isDark ? const Color(0xFF4C1D24) : const Color(0xFFFFEAEA));

    final badgeBgColor = isCompleted
        ? (ts.isDark ? const Color(0xFF14532D) : const Color(0xFFF0FDF4))
        : (ts.isDark ? const Color(0xFF5F1D24) : const Color(0xFFFFF0F0));

    final cardBg = isSelected
        ? selBgColor
        : (ts.isDark ? const Color(0xFF1E293B) : ThemeService.instance.cardBackground);

    final cardBorder = isSelected
        ? primaryColor
        : (ts.isDark ? const Color(0xFF334155) : ThemeService.instance.borderColor);

    return InkWell(
      onTap: () => _selectRequest(req),
      borderRadius: BorderRadius.circular(8),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 250),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: cardBg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: cardBorder),
        ),
        child: Row(
          children: [
            Icon(_getEmergencyIcon(type), size: 14, color: primaryColor),
            const SizedBox(width: 6),
            Text(
              reqIdStr,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.bold,
                color: ts.isDark ? Colors.white : ThemeService.instance.textPrimary,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                type,
                style: TextStyle(fontSize: 11, color: ts.isDark ? const Color(0xFFCBD5E1) : ThemeService.instance.textSecondary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Spacer(),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: badgeBgColor,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                status,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: primaryColor,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRequestQueueCard(Map<String, dynamic> req, bool isSelected) {
    final reqIdStr = _formatReqIdStr(req);
    final type = (req['Emergency_Type'] ?? req['type'] ?? req['incType'] ?? 'Emergency').toString();
    final timeStr = _formatTime(req);
    final status = IncidentData.statusFor(req, widget.department, 'Pending');
    final ts = ThemeService.instance;

    final displayStatusText = reportStatusLabel(status);
    final statusBg = statusBgColor(displayStatusText);
    final statusColor = statusColorOf(displayStatusText);

    final cardBg = isSelected
        ? (ts.isDark ? const Color(0xFF1E3A8A) : const Color(0xFFF2F7FE))
        : (ts.isDark ? const Color(0xFF1E293B) : const Color(0xFFFBFBFB));
    final cardBorder = isSelected
        ? AppColors.brand
        : (ts.isDark ? const Color(0xFF334155) : ThemeService.instance.borderColor);

    return InkWell(
      onTap: () => _selectRequest(req),
      borderRadius: BorderRadius.circular(10),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: cardBg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: cardBorder,
            width: isSelected ? 1.5 : 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(_getEmergencyIcon(type), size: 16, color: AppColors.brand),
                const SizedBox(width: 6),
                Text(
                  reqIdStr,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: ts.isDark ? Colors.white : ThemeService.instance.textPrimary,
                  ),
                ),
                if (req['fromGuest'] == true) ...[
                  const SizedBox(width: 6),
                  Tooltip(
                    message: 'Sent with Report Now: no verified account',
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        border: Border.all(color: ts.textSecondary),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text('Guest', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: ts.textSecondary)),
                    ),
                  ),
                ],
                if (_linkedTo(req).isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Tooltip(
                    message: 'Linked with ${_linkedTo(req).map((i) => '#$i').join(', ')}',
                    child: const Icon(Icons.link_rounded, size: 15, color: Color(0xFF8B5CF6)),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 6),
            Text(
              type,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: ts.isDark ? Colors.white : ThemeService.instance.textPrimary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            // Barangay and city (looked up when not saved), then the nearest landmark
            PlaceLabel(
              req,
              style: TextStyle(fontSize: 11, color: ts.isDark ? Colors.grey.shade400 : ThemeService.instance.textSecondary),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    timeStr,
                    style: TextStyle(fontSize: 10, color: ts.isDark ? Colors.grey.shade500 : ThemeService.instance.textMuted),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                if (status.toLowerCase() == 'pending' && overdueFor(req) != null) ...[
                  OverdueBadge(overdueFor(req)!),
                  const SizedBox(width: 4),
                ],
                // Flagged before it's even opened
                if (status.toLowerCase() == 'pending' && req['duplicateOf'] == null && _duplicatesOf(req).isNotEmpty) ...[
                  Tooltip(
                    message: 'Possible duplicate: open to review',
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: _amber.withValues(alpha: ts.isDark ? 0.25 : 0.12),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.content_copy_rounded, size: 10, color: _amber),
                          SizedBox(width: 3),
                          Text('Duplicate?', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: _amber)),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: statusBg,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    reportStatusLabel(status),
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      color: statusColor,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }



  /// Severity next to the status: tap to rate (also asked before any response); locked once rated.
  Widget _severityBadge(Map<String, dynamic> req, int reqId, ThemeService ts) {
    final rated = req['severity'] != null;
    final sev = severityStyle(req['severity']?.toString());
    final fill = ts.isDark ? sev.color : sev.bgColor;
    final fg = ts.isDark ? Colors.white : sev.color;
    final badge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: rated ? fill : Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: rated ? fill : sev.color),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(rated ? Icons.lock_rounded : Icons.help_outline_rounded, size: 12, color: rated ? fg : ts.textSecondary),
        const SizedBox(width: 4),
        Text(
          rated ? sev.label : 'Not rated',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: rated ? fg : ts.textSecondary),
        ),
      ]),
    );
    return Tooltip(
      message: rated ? 'Severity is locked once set' : 'Tap to rate the severity',
      child: rated
          ? badge
          : InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: () async {
                if (await ensureSeverityRated(context, reqId, reason: 'Locked once saved') && mounted) {
                  _fetchData(showLoading: false);
                }
              },
              child: badge,
            ),
    );
  }

  /// The reporter's voice message (required when they picked "Not sure").
  Widget _buildVoiceMessage(String url, ThemeService ts) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: ts.subtleBackground,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: ts.borderColor),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.mic_rounded, size: 16, color: AppColors.brand),
            const SizedBox(width: 6),
            Text('Voice message', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: ts.textPrimary)),
          ]),
          const SizedBox(height: 8),
          VoiceNotePlayer(url: url),
        ]),
      );

  // ── Possible duplicates: same place, same kind of emergency, around the same time ──

  static const _amber = Color(0xFFD97706);

  /// Reports already offered as duplicates this session (the prompt opens once per report).
  final Set<int> _dupPrompted = {};

  /// Open reports of this agency that [req] may duplicate, best match first.
  List<DuplicateMatch> _duplicatesOf(Map<String, dynamic> req) {
    if (widget.department.toUpperCase() == 'ALL') return const [];
    return IncidentData.similarReports(
      req,
      [for (final i in _incidents) if (i is Map) i],
      department: widget.department,
    );
  }

  /// Amber notice in the request panel; opens the review prompt.
  Widget _buildDuplicateNotice(Map<String, dynamic> req, int reqId, List<DuplicateMatch> matches, ThemeService ts) {
    final first = matches.first.report;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _amber.withValues(alpha: ts.isDark ? 0.16 : 0.07),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _amber.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          const Icon(Icons.content_copy_rounded, size: 18, color: _amber),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Possible duplicate report',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: ts.textPrimary)),
                Text(
                  matches.length == 1
                      ? 'Looks like ${_formatReqIdStr(first)}: ${matches.first.reasons.join(', ')}'
                      : '${matches.length} similar open reports nearby',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: ts.textSecondary),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: _isActionInProgress ? null : () => _showDuplicatePrompt(req, reqId, matches),
            style: TextButton.styleFrom(foregroundColor: _amber),
            child: const Text('Review', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
  }

  /// Shows the similar reports; the admin may link this one to one of them as a duplicate.
  Future<void> _showDuplicatePrompt(Map<String, dynamic> req, int reqId, List<DuplicateMatch> matches) async {
    _dupPrompted.add(reqId);
    final ts = ThemeService.instance;
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => ResqDialog(
        icon: Icons.content_copy_rounded,
        color: _amber,
        title: 'Possible duplicate',
        subtitle: '${_formatReqIdStr(req)} looks like ${matches.length == 1 ? 'another report' : 'other reports'}',
        maxWidth: 520,
        cancelLabel: 'Not a duplicate',
        primaryLabel: null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Linking makes this report a duplicate: it takes the status the other report is in, '
              'and from then on actions and dispatches on either apply to both.',
              style: TextStyle(fontSize: 12, height: 1.4, color: ts.textSecondary),
            ),
            const SizedBox(height: 12),
            for (final m in matches.take(5))
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: ts.subtleBackground,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: ts.borderColor),
                ),
                child: Row(
                  children: [
                    Icon(_getEmergencyIcon(m.report), color: AppColors.brand, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(_formatReqIdStr(m.report),
                                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: ts.textPrimary)),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                decoration: BoxDecoration(
                                  color: mapStatusBgColor(IncidentData.statusFor(m.report, widget.department)),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  IncidentData.statusFor(m.report, widget.department),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: mapStatusColor(IncidentData.statusFor(m.report, widget.department)),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text('${m.report['incType'] ?? 'Emergency'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11, color: ts.textSecondary)),
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            children: [
                              for (final r in m.reasons)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: _amber.withValues(alpha: ts.isDark ? 0.2 : 0.1),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(r,
                                      style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: _amber)),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: () => Navigator.pop(ctx, _getReqId(m.report)),
                      icon: const Icon(Icons.link_rounded, size: 16),
                      label: const Text('Link', style: TextStyle(fontWeight: FontWeight.w800)),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF8B5CF6),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await _runLinkAction(
      () => IncidentData.linkAsDuplicate(reqId, picked, department: widget.department),
      'Linked as a duplicate of REQ-${picked.toString().padLeft(4, '0')}; its status now follows that report.',
    );
  }

  // ── Linked reports: the same emergency reported more than once ──────────────

  /// Report ids linked with [req] (same link group), from the loaded list.
  List<int> _linkedTo(Map req) {
    final group = req['linkGroup'];
    if (group == null) return const [];
    final me = _getReqId(req);
    return [
      for (final i in _incidents)
        if (i is Map && '${i['linkGroup']}' == '$group' && _getReqId(Map<String, dynamic>.from(i)) != me)
          _getReqId(Map<String, dynamic>.from(i)),
    ]..sort();
  }

  Future<void> _runLinkAction(Future<void> Function() action, String done) async {
    setState(() => _isActionInProgress = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await action();
      messenger.showResqSnackBar(SnackBar(content: Text(done), behavior: SnackBarBehavior.floating));
      await _fetchData(showLoading: false);
    } catch (e) {
      messenger.showResqSnackBar(SnackBar(
        content: Text('$e'.replaceFirst(RegExp(r'^\w*Exception: '), '')),
        backgroundColor: AppColors.danger,
      ));
    }
    if (mounted) setState(() => _isActionInProgress = false);
  }

  // ==========================================
  // COLUMN 2: SELECTED REQUEST DETAIL VIEW
  // ==========================================
  Widget _buildRequestDetailsColumn(Map<String, dynamic> req) {
    final reqIdNum = _getReqId(req);
    final reqIdStr = _formatReqIdStr(req);
    final type = (req['Emergency_Type'] ?? req['type'] ?? req['incType'] ?? 'Emergency').toString();
    final savedStreet = '${req['Street'] ?? req['street'] ?? ''}'.trim();
    final savedLandmark = '${req['Landmark'] ?? req['landmark'] ?? ''}'.trim();
    final lat = double.tryParse('${req['latitude'] ?? req['Latitude']}');
    final lng = double.tryParse('${req['longitude'] ?? req['Longitude']}');
    // Barangay, street and nearby places looked up from the reported spot (once per incident)
    final Future<PlaceInfo> place =
        lat != null && lng != null ? PlaceLookup.at(lat, lng) : Future.value(const PlaceInfo());
    final source = (req['Source'] ?? req['source'] ?? req['report_source'] ?? 'Mobile App').toString();
    final reportedBy = (req['Citizen_Name'] ?? req['reportedBy'] ?? req['residentName'] ?? req['userName'] ?? 'Citizen Resident').toString();
    final timeStr = _formatTime(req);
    final description = (req['Description'] ?? req['description'] ?? req['notes'] ?? 'Emergency assistance requested by citizen.').toString();
    final status = IncidentData.statusFor(req, widget.department, 'Pending');

    final rawImagePath = (req['image_path'] ?? req['imagePath'] ?? req['photo'] ?? req['file_path'] ?? req['proof'] ?? req['evidence'] ?? '').toString();

    final statusLow = status.toLowerCase();
    final isPending = statusLow == 'pending';
    final isAccepted = statusLow == 'accepted';
    final isArrived = statusLow == 'arrived';
    final isDispatched = statusLow == 'dispatched' || statusLow == 'en route' || statusLow == 'en_route' || statusLow == 'in progress' || isArrived;
    final isCancelled = statusLow == 'cancelled' || statusLow == 'declined';
    final isCompleted = statusLow == 'completed';
    // Possible duplicates: only for reports still open and not already linked as one
    final duplicates = (isCancelled || isCompleted || statusLow == 'invalid' || req['duplicateOf'] != null)
        ? const <DuplicateMatch>[]
        : _duplicatesOf(req);
    if (isPending && duplicates.isNotEmpty && reqIdNum != 0 && !_dupPrompted.contains(reqIdNum)) {
      _dupPrompted.add(reqIdNum);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _selectedRequestId == reqIdNum) _showDuplicatePrompt(req, reqIdNum, duplicates);
      });
    }

    final ts = ThemeService.instance;

    return InkWell(
      onTap: () => showIncidentDetails(context, reqIdNum),
      borderRadius: BorderRadius.circular(16),
      child: AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: ts.cardBackground,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: ts.borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Row
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: ts.isDark ? const Color(0xFF431407) : const Color(0xFFFFF3EC),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: ts.isDark ? const Color(0xFF7C2D12) : const Color(0xFFFFE0D1)),
                ),
                child: Icon(_getEmergencyIcon(type), color: AppColors.brand, size: 24),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    reqIdStr,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: ts.isDark ? Colors.white : ThemeService.instance.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    type,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      color: ts.isDark ? Colors.grey.shade400 : const Color(0xFF616161),
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
              ),
              const SizedBox(width: 8),
              _severityBadge(req, reqIdNum, ts),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: isPending
                      ? (ts.isDark ? const Color(0xFF451A03) : const Color(0xFFFFF3CD))
                      : isAccepted
                          ? (ts.isDark ? const Color(0xFF1E3A8A) : const Color(0xFFEBF5FF))
                          : (isDispatched || isCompleted)
                              ? (ts.isDark ? const Color(0xFF064E3B) : const Color(0xFFEFFFF4))
                              : (ts.isDark ? const Color(0xFF4C1D24) : const Color(0xFFFFF0F0)),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: isPending
                        ? (ts.isDark ? const Color(0xFF78350F) : const Color(0xFFFFE0B2))
                        : isAccepted
                            ? (ts.isDark ? const Color(0xFF1D4ED8) : const Color(0xFFBFDBFE))
                            : (isDispatched || isCompleted)
                                ? (ts.isDark ? const Color(0xFF047857) : const Color(0xFFA7F3D0))
                                : (ts.isDark ? const Color(0xFF991B1B) : const Color(0xFFFECACA)),
                  ),
                ),
                child: Text(
                  status,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: isPending
                        ? (ts.isDark ? const Color(0xFFFDE68A) : const Color(0xFF856404))
                        : isAccepted
                            ? (ts.isDark ? const Color(0xFF93C5FD) : const Color(0xFF0052CC))
                            : (isDispatched || isCompleted)
                                ? (ts.isDark ? const Color(0xFF6EE7B7) : AppColors.success)
                                : (ts.isDark ? const Color(0xFFFCA5A5) : AppColors.danger),
                  ),
                ),
              ),
              // Prank caller warning: admins only (it locks with this agency's unlock password)
              if (req['citizenUid'] != null)
                FutureBuilder<Map<String, dynamic>>(
                  future: IncidentData.me(), // cached after the first call
                  builder: (context, snap) => snap.data?['role'] != 'Admin'
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: IconButton(
                            tooltip: 'Warn prank caller',
                            onPressed: _isActionInProgress
                                ? null
                                : () => showPrankWarningDialog(context, Map<String, dynamic>.from(req)),
                            style: IconButton.styleFrom(
                              backgroundColor:
                                  const Color(0xFFDC2626).withValues(alpha: ts.isDark ? 0.2 : 0.08),
                              side: BorderSide(color: const Color(0xFFDC2626).withValues(alpha: 0.5)),
                            ),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.warning_amber_rounded, color: Color(0xFFDC2626), size: 20),
                          ),
                        ),
                ),
            ],
          ),
          const SizedBox(height: 16),
          // Photo, voice, "not sure", links and details scroll together; the buttons stay put
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                    // Top Responder / Incident Photo Evidence Banner with Paged Gallery & Counter
                    PagedImageGalleryBanner(
                      rawImagePath: rawImagePath,
                      height: 160,
                      type: type,
                      title: reqIdStr,
                    ),
                    const SizedBox(height: 16),
                    NotSureIncidentCard(incident: req, onChosen: () => _fetchData(showLoading: false)),
                    if ('${req['voice_path'] ?? ''}'.trim().isNotEmpty) ...[
                      _buildVoiceMessage('${req['voice_path']}', ts),
                      const SizedBox(height: 16),
                    ],
                    if (duplicates.isNotEmpty) _buildDuplicateNotice(req, reqIdNum, duplicates, ts),
                  Row(
                    children: [
                      Expanded(
                        child: _placeBox(place, 'Barangay / City', '', (p) => PlaceLabel.text(req, p, showLandmark: false), 'Iriga City (barangay unknown)'),
                      ),
                      const SizedBox(width: 12),
                      Expanded(child: _placeBox(place, 'Street', savedStreet, (p) => p.street, 'Unnamed road')),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: _placeBox(
                          place,
                          'Nearest Landmark',
                          savedLandmark,
                          (p) => p.landmarks.isEmpty ? null : p.landmarks.first.summary,
                          'None found nearby',
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _buildDetailBox(
                          'Source',
                          source,
                          icon: Icons.phone_in_talk,
                        ),
                      ),
                    ],
                  ),
                  if (lat != null && lng != null) ...[
                    const SizedBox(height: 12),
                    NearbyLandmarksCard(key: ValueKey('landmarks-$reqIdNum'), point: LatLng(lat, lng), info: place),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(child: _buildDetailBox('Reported By', reportedBy)),
                      const SizedBox(width: 12),
                      Expanded(child: _buildDetailBox('Time', timeStr)),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // Additional Notes Box
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: ts.isDark ? const Color(0xFF1E293B) : ThemeService.instance.subtleBackground,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: ts.isDark ? const Color(0xFF334155) : ThemeService.instance.borderColor),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Additional Notes',
                          style: TextStyle(
                            fontSize: 11,
                            color: ts.isDark ? Colors.grey.shade400 : ThemeService.instance.textMuted,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          description,
                          style: TextStyle(
                            fontSize: 12,
                            color: ts.isDark ? Colors.white : const Color(0xFF424242),
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),

          // Action Buttons
          if (_isActionInProgress)
            const Center(child: ResqLoader(color: AppColors.brand))
          else if (isPending && reqIdNum != 0)
            Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 42,
                        child: ElevatedButton.icon(
                          // Units ticked: accepting and sending them is one step
                          onPressed: () => _selectedVehicleIds.isEmpty
                              ? _handleAcceptRequest(reqIdNum)
                              : _handleDispatchUnits(reqIdNum, _selectedVehicleIds.toList()),
                          icon: Icon(_selectedVehicleIds.isEmpty ? Icons.check : Icons.send_rounded, size: 16),
                          label: Text(
                            _selectedVehicleIds.isEmpty
                                ? 'Accept Request'
                                : 'Accept & Dispatch ${_selectedVehicleIds.length} Unit${_selectedVehicleIds.length == 1 ? '' : 's'}',
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.success,
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: SizedBox(
                        height: 42,
                        child: OutlinedButton.icon(
                          onPressed: () => _handleDenyRequest(reqIdNum),
                          icon: const Icon(Icons.close, size: 16),
                          label: const Text(
                            'Decline Request',
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                          ),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.danger,
                            backgroundColor: themedBg(const Color(0xFFFFF0F0)),
                            side: BorderSide(color: themedBg(const Color(0xFFFFDDE1))),
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            )
          else if (isAccepted && reqIdNum != 0)
            Column(
              children: [
                SizedBox(
                  width: double.infinity,
                  height: 42,
                  child: ElevatedButton.icon(
                    onPressed: _selectedVehicleIds.isNotEmpty
                        ? () => _handleDispatchUnits(reqIdNum, _selectedVehicleIds.toList())
                        : null,
                    icon: const Icon(Icons.send_rounded, size: 16),
                    label: Text(
                      _selectedVehicleIds.isNotEmpty
                          ? 'Dispatch ${_selectedVehicleIds.length} Selected Unit${_selectedVehicleIds.length == 1 ? '' : 's'}'
                          : 'Select Available Units on Right Panel to Dispatch',
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.brand,
                      foregroundColor: Colors.white,
                      disabledBackgroundColor: ts.isDark ? const Color(0xFF1E293B) : Colors.grey.shade200,
                      disabledForegroundColor: ts.isDark ? const Color(0xFF94A3B8) : ThemeService.instance.textSecondary,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
              ],
            )
          else if (isDispatched && reqIdNum != 0) ...[
            if (_selectedVehicleIds.isNotEmpty) ...[
              SizedBox(
                width: double.infinity,
                height: 42,
                child: ElevatedButton.icon(
                  onPressed: () => _handleDispatchUnits(reqIdNum, _selectedVehicleIds.toList()),
                  icon: const Icon(Icons.add_road_rounded, size: 16),
                  label: Text(
                    'Send ${_selectedVehicleIds.length} More Unit${_selectedVehicleIds.length == 1 ? '' : 's'}',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.brand,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                ),
              ),
              const SizedBox(height: 10),
            ],
            if (_unitsNearScene(req).isNotEmpty) ...[
              _buildNearScenePrompt(reqIdNum, _unitsNearScene(req)),
              const SizedBox(height: 10),
            ],
            Row(
              children: [
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: ts.isDark ? const Color(0xFF064E3B) : const Color(0xFFEFFFF4),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: ts.isDark ? const Color(0xFF047857) : AppColors.success),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.check_circle_outline, color: ts.isDark ? const Color(0xFF34D399) : AppColors.success, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            isArrived ? 'Unit On Scene (Arrived)' : 'Unit Dispatched (En Route)',
                            style: TextStyle(
                              color: ts.isDark ? const Color(0xFF34D399) : AppColors.success,
                              fontWeight: FontWeight.bold,
                              fontSize: 11,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (!isArrived) ...[
                  const SizedBox(width: 12),
                  SizedBox(
                    height: 44,
                    child: ElevatedButton.icon(
                      onPressed: _isActionInProgress ? null : () => _handleArrived(int.parse(reqIdNum.toString())),
                      icon: const Icon(Icons.place_rounded, size: 16),
                      label: const Text('Mark Arrived', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF8B5CF6),
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 12),
                SizedBox(
                  height: 44,
                  child: ElevatedButton.icon(
                    onPressed: () => _handleCompleteRequest(int.parse(reqIdNum.toString())),
                    icon: const Icon(Icons.task_alt_rounded, size: 16),
                    label: const Text(
                      'Complete Incident',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.success,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ]
          else if (isCompleted)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: ts.isDark ? const Color(0xFF064E3B) : const Color(0xFFEFFFF4),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: ts.isDark ? AppColors.success : AppColors.success),
              ),
              child: Row(
                children: [
                  Icon(Icons.verified_user_outlined, color: ts.isDark ? const Color(0xFF34D399) : AppColors.success, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    'Incident Completed & Vehicle Released',
                    style: TextStyle(
                      color: ts.isDark ? const Color(0xFF34D399) : AppColors.success,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            )
          else if (isCancelled)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: ts.isDark ? const Color(0xFF4C1D24) : const Color(0xFFFFF0F0),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: ts.isDark ? const Color(0xFFDC2626) : const Color(0xFFFFDDE1)),
              ),
              child: Row(
                children: [
                  Icon(Icons.cancel_outlined, color: ts.isDark ? const Color(0xFFFCA5A5) : AppColors.danger, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    'This request was cancelled or declined.',
                    style: TextStyle(
                      color: ts.isDark ? const Color(0xFFFCA5A5) : AppColors.danger,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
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

  /// Detail box filled from the saved value, or else from the place lookup.
  Widget _placeBox(Future<PlaceInfo> place, String label, String saved, String? Function(PlaceInfo) pick, String fallback) {
    if (saved.isNotEmpty) return _buildDetailBox(label, saved);
    return FutureBuilder<PlaceInfo>(
      future: place,
      builder: (context, snap) => _buildDetailBox(
        label,
        snap.connectionState != ConnectionState.done ? 'Looking up…' : (snap.data == null ? null : pick(snap.data!)) ?? fallback,
      ),
    );
  }

  Widget _buildDetailBox(String label, String value, {IconData? icon}) {
    final ts = ThemeService.instance;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: ts.isDark ? const Color(0xFF1E293B) : ThemeService.instance.subtleBackground,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ts.isDark ? const Color(0xFF334155) : ThemeService.instance.borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 10, color: ts.isDark ? const Color(0xFF94A3B8) : ThemeService.instance.textMuted),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              if (icon != null) ...[
                Icon(icon, size: 12, color: ts.isDark ? const Color(0xFFCBD5E1) : const Color(0xFF424242)),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: Text(
                  value,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: ts.isDark ? Colors.white : ThemeService.instance.textPrimary,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ==========================================
  // COLUMN 3: AVAILABLE UNITS
  // ==========================================
  Widget _buildAvailableUnitsColumn(Map<String, dynamic>? activeReq) {
    final ts = ThemeService.instance;
    final allUnits = _filteredVehicles;
    int countOf(String f) => f == 'All' ? allUnits.length : allUnits.where((v) => _getVehicleStatus(Map<String, dynamic>.from(v as Map)) == f).length;
    final filteredVehicles = _unitFilter == 'All'
        ? allUnits
        : allUnits.where((v) => _getVehicleStatus(Map<String, dynamic>.from(v as Map)) == _unitFilter).toList();
    final readyCount = countOf('Available');

    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ts.cardBackground,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: ts.borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Available Units',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  color: ts.textPrimary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: SizedBox(width: 150, child: CountChips(
            options: const ['All', 'Available', 'En Route', 'Arrived', 'Offline'],
            selected: _unitFilter,
            countOf: countOf,
            colorOf: (o) => o == 'All' ? AppColors.brand : statusColorOf(o),
            onSelect: (o) => setState(() => _unitFilter = o),
          )),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: ts.isDark ? const Color(0xFF064E3B) : const Color(0xFFEFFFF4),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '$readyCount ready',
                  style: const TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    color: AppColors.success,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Units List
          Expanded(
            child: filteredVehicles.isEmpty
                ? Center(
                    child: Text(
                      _unitFilter == 'All' ? 'No emergency units found' : 'No $_unitFilter units',
                      style: TextStyle(fontSize: 12, color: ts.textSecondary),
                    ),
                  )
                : ListView.separated(
                    itemCount: filteredVehicles.length,
                    separatorBuilder: (context, index) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final v = Map<String, dynamic>.from(filteredVehicles[index] as Map);
                      final vId = v['Vehicle_ID'] ?? v['vehicle_ID'] ?? v['vehicle_id'] ?? v['id'];
                      final isSelected = _selectedVehicleIds.contains(int.tryParse('$vId'));

                      return _buildVehicleCard(v, isSelected: isSelected);
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildVehicleCard(Map<String, dynamic> v, {bool isSelected = false}) {
    final ts = ThemeService.instance;
    final vId = v['Vehicle_ID'] ?? v['vehicle_ID'] ?? v['vehicle_id'] ?? v['id'];
    final rawPlate = (v['plate_no'] ?? v['plateNo'] ?? v['Call_Sign'] ?? v['call_sign'] ?? v['callSign'] ?? v['plate_number'] ?? '').toString().trim();
    final callSign = (rawPlate.isEmpty || rawPlate == 'null' || rawPlate == 'NULL') ? 'Unit #${vId ?? ''}' : rawPlate;

    final rawType = (v['vehicle_type'] ?? v['Vehicle_Type'] ?? v['type'] ?? '').toString().trim();
    final type = (rawType.isEmpty || rawType == 'null' || rawType == 'NULL') ? 'Unassigned Type' : rawType;

    final officer = (v['officer_in_charge'] ?? v['Officer_In_Charge'] ?? v['officer'] ?? v['driver_name'] ?? 'Officer On Duty').toString();
    final rawDept = (v['deptName'] ?? v['Department_Name'] ?? v['agency'] ?? v['department'] ?? '').toString().trim();
    final deptName = (rawDept.isEmpty || rawDept == 'null' || rawDept == 'NULL') ? 'Unassigned' : rawDept;

    final statusStr = _getVehicleStatus(v);
    final isAvailable = statusStr == 'Available';
    // Free but its tracker is silent: can still be sent, after a warning
    final selectable = isAvailable || _isOfflineButFree(v);
    final dotColor = statusColorOf(statusStr);
    final statusTextColor = dotColor;

    return InkWell(
      onTap: selectable && vId != null
          ? () {
              setState(() {
                final id = int.parse('$vId');
                if (!_selectedVehicleIds.remove(id)) _selectedVehicleIds.add(id);
              });
            }
          : null,
      borderRadius: BorderRadius.circular(10),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: isSelected ? (ts.isDark ? const Color(0xFF7C2D12) : const Color(0xFFFFF3EC)) : ts.cardBackground,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSelected
                ? AppColors.brand
                : ts.borderColor,
            width: isSelected ? 1.5 : 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: isSelected
                        ? (ts.isDark ? const Color(0xFF9A3412) : const Color(0xFFFFE0D1))
                        : ts.inputBackground,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Icon(
                    Icons.directions_car,
                    size: 16,
                    color: isSelected ? AppColors.brand : const Color(0xFF0052CC),
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      callSign,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: isSelected ? AppColors.brand : const Color(0xFF2563EB),
                      ),
                    ),
                    Text(
                      '$type · $deptName',
                      style: TextStyle(fontSize: 10, color: ts.textSecondary),
                    ),
                    SimBalanceIndicator(v, compact: true),
                  ],
                ),
                const Spacer(),
                Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      statusStr,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: statusTextColor,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              officer,
              style: TextStyle(fontSize: 11, color: ts.textSecondary),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCustomDropdown() => SizedBox(
        width: 150,
        child: ResqSelect<String>(
          value: _selectedQueueFilter,
          height: 34,
          compact: true,
          onChanged: (v) {
            if (v != null) setState(() => _selectedQueueFilter = v);
          },
          options: [
        ResqOption('All', 'All', icon: Icons.all_inclusive_rounded, color: AppColors.brand),
        ResqOption('Pending', 'Pending', icon: Icons.schedule_rounded, color: AppColors.warning),
        ResqOption('Accepted', 'Accepted', icon: Icons.thumb_up_alt_rounded, color: const Color(0xFF0EA5E9)),
        ResqOption('En Route', 'En Route', icon: Icons.local_shipping_rounded, color: statusColorOf('En Route')),
        ResqOption('Completed', 'Completed', icon: Icons.check_circle_rounded, color: AppColors.success),
        ResqOption('Declined', 'Declined', icon: Icons.cancel_rounded, color: statusColorOf('Declined')),
        ResqOption('Invalid', 'Invalid (prank)', icon: Icons.gpp_bad_rounded, color: const Color(0xFF7C3AED)),
          ],
        ),
      );


}

Color statusColorOf(String status) => status_style.statusColor(status);
