import 'dart:async';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../admin/admin_service.dart';
import '../services/firebase_rest.dart';
import '../services/incident_data.dart';
import '../services/live_socket.dart' as io;
import '../services/theme_service.dart';
import 'emergency_request_model.dart';
import 'incident_details_dialog.dart';
import 'incident_format.dart';
import 'place_label.dart';
import 'resq_dialog.dart';
import 'resq_loader.dart';
import 'resq_toast.dart';
import 'severity_gate.dart';
import 'status_style.dart';
import 'vehicle_markers.dart';

/// Wraps a staff screen and pops up every new report so it can be handled on the spot:
/// agency admins accept, decline or dispatch units; the EOC assigns agencies.
///
/// Reports wait in a first-in, first-out queue. A new report never covers the one on
/// screen: it joins the end of the queue, and Next moves through it. Each staff member
/// shares which report they have open, so the next one to open the pop-up starts on the
/// oldest report nobody else is on, and several people can respond at the same time.
class IncomingReportQueue extends StatefulWidget {
  final Widget child;

  /// True for the EOC (Super Admin): assigns instead of dispatching.
  final bool eoc;

  /// Agency code ('BFP', 'PNP', 'CDRRMO') for admins.
  final String department;
  final int adminId;
  final String staffName;

  const IncomingReportQueue({
    super.key,
    required this.child,
    required this.eoc,
    required this.department,
    required this.adminId,
    required this.staffName,
  });

  @override
  State<IncomingReportQueue> createState() => _IncomingReportQueueState();
}

class _IncomingReportQueueState extends State<IncomingReportQueue> {
  /// Oldest first: the order reports came in.
  final ValueNotifier<List<Map<String, dynamic>>> _queue = ValueNotifier(const []);

  /// Report id -> names of others who have it open right now.
  final ValueNotifier<Map<int, List<String>>> _othersOn = ValueNotifier(const {});
  List<Map<String, dynamic>> _vehicles = const [];

  final Set<int> _seen = {};
  bool _firstLoad = true;
  bool _open = false;
  bool _loading = false;
  int? _showing; // report open in this pop-up, shared with the others

  io.Socket? _socket;
  Timer? _poll;
  Timer? _heartbeat;

  static const _viewerFresh = Duration(seconds: 45);

  String get _scope => widget.eoc ? 'EOC' : IncidentData.normalizeDepartment(widget.department);

  @override
  void initState() {
    super.initState();
    _socket = io.liveEvents();
    for (final e in const ['refreshIncidentQueueEvent', 'emergency_request_created', 'incident_status_updated']) {
      _socket!.on(e, (_) => _load());
    }
    _socket!.connect();
    _poll = Timer.periodic(const Duration(seconds: 6), (_) => _load());
    _heartbeat = Timer.periodic(const Duration(seconds: 15), (_) => _shareViewing());
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _heartbeat?.cancel();
    _socket?.disconnect();
    _socket?.dispose();
    _clearViewing();
    _queue.dispose();
    _othersOn.dispose();
    super.dispose();
  }

  // ─── queue ──────────────────────────────────────────────────────────────

  bool _waitingOnMe(Map inc) {
    if (isClosedStatus(inc['reqStatus'])) return false;
    if (widget.eoc) return IncidentData.isAwaitingEoc(inc);
    final mine = IncidentData.normalizeDepartment(widget.department);
    if (!IncidentData.isForDepartment(inc, mine)) return false;
    return reportStatusLabel(IncidentData.statusFor(inc, mine)) == 'Pending';
  }

  static int _id(Map inc) => int.tryParse('${inc['Req_ID'] ?? inc['id']}') ?? 0;

  static int _fifo(Map a, Map b) {
    final t = '${a['SOS_timeStamp'] ?? ''}'.compareTo('${b['SOS_timeStamp'] ?? ''}');
    return t != 0 ? t : _id(a).compareTo(_id(b));
  }

  Future<void> _load() async {
    if (_loading || !mounted) return;
    _loading = true;
    try {
      final results = await Future.wait([
        AdminService.getActiveIncidentsList(),
        Rtdb.get('live').catchError((_) => null),
        if (!widget.eoc) AdminService.getAllVehicles(),
      ]);
      if (!mounted) return;
      final all = (results[0] as List?) ?? const [];
      final waiting = [
        for (final i in all)
          if (i is Map && _waitingOnMe(i)) Map<String, dynamic>.from(i),
      ]..sort(_fifo);
      if (!widget.eoc && results.length > 2) {
        _vehicles = [for (final v in (results[2] as List?) ?? const []) if (v is Map) Map<String, dynamic>.from(v)];
      }
      _othersOn.value = _readViewers(results[1]);

      final fresh = waiting.where((i) => !_seen.contains(_id(i))).toList();
      _seen.addAll(waiting.map(_id));
      _queue.value = waiting;
      // Reports already waiting at sign-in pop up too; later, only new ones reopen it
      if (!_open && waiting.isNotEmpty && (_firstLoad || fresh.isNotEmpty)) _openPopup();
      _firstLoad = false;
      if (mounted) setState(() {});
    } catch (_) {
      // Offline for a moment: the next round tries again
    } finally {
      _loading = false;
    }
  }

  Map<int, List<String>> _readViewers(dynamic live) {
    final out = <int, List<String>>{};
    if (live is! Map) return out;
    final now = DateTime.now().millisecondsSinceEpoch;
    live.forEach((key, value) {
      if ('$key' == 'view_${FirebaseAuthRest.uid}' || !'$key'.startsWith('view_') || value is! Map) return;
      final ts = int.tryParse('${value['ts']}') ?? 0;
      if (now - ts > _viewerFresh.inMilliseconds || value['scope'] != _scope) return;
      final req = int.tryParse('${value['reqId']}');
      if (req != null) (out[req] ??= []).add('${value['name'] ?? 'Someone'}');
    });
    return out;
  }

  Future<void> _shareViewing() async {
    final uid = FirebaseAuthRest.uid;
    if (uid == null || _showing == null) return;
    try {
      await Rtdb.set('live/view_$uid', {
        'ts': {'.sv': 'timestamp'},
        'reqId': _showing,
        'name': widget.staffName,
        'scope': _scope,
      });
    } catch (_) {}
  }

  void _clearViewing() {
    final uid = FirebaseAuthRest.uid;
    if (uid != null) Rtdb.remove('live/view_$uid').catchError((_) {});
  }

  void _setShowing(int? reqId) {
    if (_showing == reqId) return;
    _showing = reqId;
    reqId == null ? _clearViewing() : _shareViewing();
  }

  Future<void> _openPopup() async {
    if (_open || !mounted) return;
    _open = true;
    setState(() {});
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => _QueueDialog(
        queue: _queue,
        othersOn: _othersOn,
        vehicles: () => _vehicles,
        eoc: widget.eoc,
        department: widget.department,
        adminId: widget.adminId,
        onShowing: _setShowing,
        onChanged: _load,
      ),
    );
    _setShowing(null);
    _open = false;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final count = _queue.value.length;
    return Stack(
      children: [
        widget.child,
        // Closed with reports still waiting: a pill to bring the queue back
        if (!_open && count > 0)
          // Top centre, under the header: clear of lists and their page buttons
          Positioned(
            top: 80,
            left: 0,
            right: 0,
            child: Center(child: _WaitingPill(count: count, eoc: widget.eoc, onTap: _openPopup)),
          ),
      ],
    );
  }
}

class _WaitingPill extends StatelessWidget {
  final int count;
  final bool eoc;
  final VoidCallback onTap;
  const _WaitingPill({required this.count, required this.eoc, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.brand,
      elevation: 6,
      shadowColor: AppColors.brand.withValues(alpha: 0.4),
      borderRadius: BorderRadius.circular(30),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(30),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.notifications_active_rounded, color: Colors.white, size: 18),
              const SizedBox(width: 8),
              Text(
                '$count ${count == 1 ? 'report' : 'reports'} waiting ${eoc ? 'to be assigned' : 'for response'}',
                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13),
              ),
              const SizedBox(width: 10),
              const Icon(Icons.arrow_forward_rounded, color: Colors.white, size: 16),
            ],
          ),
        ),
      ),
    );
  }
}

// ─── the pop-up ─────────────────────────────────────────────────────────────

class _QueueDialog extends StatefulWidget {
  final ValueNotifier<List<Map<String, dynamic>>> queue;
  final ValueNotifier<Map<int, List<String>>> othersOn;
  final List<Map<String, dynamic>> Function() vehicles;
  final bool eoc;
  final String department;
  final int adminId;
  final void Function(int? reqId) onShowing;
  final Future<void> Function() onChanged;

  const _QueueDialog({
    required this.queue,
    required this.othersOn,
    required this.vehicles,
    required this.eoc,
    required this.department,
    required this.adminId,
    required this.onShowing,
    required this.onChanged,
  });

  @override
  State<_QueueDialog> createState() => _QueueDialogState();
}

class _QueueDialogState extends State<_QueueDialog> {
  int? _currentId;
  bool _busy = false;

  // Choices for the report on screen (reset when it changes)
  final Set<int> _units = {};
  final Set<String> _agencies = {};
  int? _choicesFor;

  static const _agencyCodes = ['BFP', 'PNP', 'CDRRMO'];

  List<Map<String, dynamic>> get _list => widget.queue.value;

  @override
  void initState() {
    super.initState();
    // Start on the oldest report nobody else has open; if all are taken, the oldest
    final others = widget.othersOn.value;
    final free = _list.where((i) => !others.containsKey(_QueueState.id(i)));
    _currentId = _QueueState.id(free.isNotEmpty ? free.first : _list.first);
    widget.queue.addListener(_onQueue);
    widget.othersOn.addListener(_refresh);
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.onShowing(_currentId));
  }

  @override
  void dispose() {
    widget.queue.removeListener(_onQueue);
    widget.othersOn.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  int _lastIndex = 0;

  /// The report on screen was handled (here or by someone else): move to the one now in its place.
  void _onQueue() {
    if (!mounted) return;
    final list = _list;
    if (list.isEmpty) {
      Navigator.of(context).pop();
      ScaffoldMessenger.maybeOf(context)?.showResqSnackBar(SnackBar(
        content: Text(widget.eoc ? 'All reports assigned.' : 'All caught up: no reports waiting.'),
        backgroundColor: AppColors.success,
      ));
      return;
    }
    if (!list.any((i) => _QueueState.id(i) == _currentId)) {
      _go(list[_lastIndex.clamp(0, list.length - 1)]);
    } else {
      setState(() {});
    }
  }

  void _go(Map<String, dynamic> inc) {
    setState(() => _currentId = _QueueState.id(inc));
    widget.onShowing(_currentId);
  }

  Future<void> _act(Future<String?> Function(int reqId) job) async {
    final id = _currentId;
    if (id == null || _busy) return;
    setState(() => _busy = true);
    String? message;
    var ok = true;
    try {
      message = await job(id);
    } catch (e) {
      ok = false;
      message = '$e'.replaceFirst(RegExp(r'^\w*Exception: '), '');
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (message != null) {
      ScaffoldMessenger.maybeOf(context)?.showResqSnackBar(SnackBar(
        content: Text(message),
        backgroundColor: ok ? AppColors.success : AppColors.danger,
      ));
    }
    await widget.onChanged(); // drops the handled report, which moves the pop-up on
  }

  // ─── agency actions ──────────────────────────────────────────────────────

  Future<String?> _accept(int id) async {
    if (!await ensureSeverityRated(context, id, reason: 'Required before responding', blockIfCannotRate: false)) {
      return null;
    }
    final ok = await AdminService.updateIncidentStatus(reqId: id, status: 'Accepted', department: widget.department);
    if (!ok) throw Exception('Could not accept the report. Check your connection.');
    return 'Report accepted. Dispatch units from Fleet & Vehicles when ready.';
  }

  Future<String?> _decline(int id) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => ResqDialog(
        icon: Icons.cancel_rounded,
        color: statusColor('Declined'),
        title: 'Decline this report?',
        subtitle: 'REQ-${id.toString().padLeft(4, '0')}',
        primaryLabel: 'Decline',
        primaryIcon: Icons.cancel_rounded,
        onPrimary: () => Navigator.pop(ctx, true),
        child: Text(
          'Your agency will not respond to it, and the reporter will see it as declined.',
          style: TextStyle(fontSize: 13, height: 1.4, color: ThemeService.instance.textSecondary),
        ),
      ),
    );
    if (sure != true || !mounted) return null;
    if (!await ensureSeverityRated(context, id, reason: 'Required before responding', blockIfCannotRate: false)) {
      return null;
    }
    final ok = await AdminService.updateIncidentStatus(reqId: id, status: 'Declined', department: widget.department);
    if (!ok) throw Exception('Could not decline the report. Check your connection.');
    return 'Report declined.';
  }

  Future<String?> _dispatch(int id) async {
    if (_units.isEmpty) return null;
    if (!await ensureSeverityRated(context, id)) return null;
    // Accept first, so the report follows the same steps as responding from the queue
    await AdminService.updateIncidentStatus(reqId: id, status: 'Accepted', department: widget.department);
    var failed = 0;
    String? reason;
    for (final v in _units) {
      final res = await AdminService.dispatchVehicle(
        reqId: id,
        vehicleId: v,
        adminId: widget.adminId,
        department: widget.department,
      );
      if (res != null && res.startsWith(AdminService.dispatchFailed)) {
        failed++;
        reason = res.contains(': ') ? res.split(': ').last : reason;
      }
    }
    final n = _units.length;
    if (failed > 0) throw Exception('$failed of $n units failed to dispatch${reason == null ? '' : ' ($reason)'}');
    return n == 1 ? 'Unit dispatched.' : '$n units dispatched.';
  }

  // ─── EOC action ─────────────────────────────────────────────────────────

  Future<String?> _assign(int id) async {
    if (_agencies.isEmpty) return null;
    if (!await ensureSeverityRated(context, id, reason: 'Required before the report is sent to an agency')) return null;
    final added = await IncidentData.assignAgencies(id, _agencies);
    return added.isEmpty ? null : 'Report assigned to ${added.join(' and ')}.';
  }

  // ─── units ──────────────────────────────────────────────────────────────

  /// This agency's available units, nearest to the report first.
  List<({int id, String label, String? distance})> _availableUnits(Map inc) {
    final lat = double.tryParse('${inc['latitude']}');
    final lng = double.tryParse('${inc['longitude']}');
    final out = <({int id, String label, String? distance, double meters})>[];
    for (final v in availableVehiclesFor(widget.vehicles(), widget.department)) {
      if (v is! Map) continue;
      final id = int.tryParse('${v['Vehicle_ID'] ?? v['vehicle_ID'] ?? v['vehicle_id'] ?? v['id']}');
      if (id == null) continue;
      final vLat = double.tryParse('${v['latitude']}');
      final vLng = double.tryParse('${v['longitude']}');
      final meters = lat == null || lng == null || vLat == null || vLng == null
          ? double.maxFinite
          : const Distance()(LatLng(lat, lng), LatLng(vLat, vLng));
      final type = '${v['vehicle_type'] ?? ''}'.trim();
      out.add((
        id: id,
        label: '${v['plate_no'] ?? 'Unit #$id'}${type.isEmpty ? '' : ' · $type'}',
        distance: meters == double.maxFinite
            ? null
            : meters < 1000
                ? '${meters.round()} m away'
                : '${(meters / 1000).toStringAsFixed(1)} km away',
        meters: meters,
      ));
    }
    out.sort((a, b) => a.meters.compareTo(b.meters));
    return [for (final u in out) (id: u.id, label: u.label, distance: u.distance)];
  }

  void _resetChoices(Map inc) {
    final id = _QueueState.id(inc);
    if (_choicesFor == id) return;
    _choicesFor = id;
    _units.clear();
    _agencies.clear();
    if (!widget.eoc) {
      final units = _availableUnits(inc);
      if (units.isNotEmpty) _units.add(units.first.id); // nearest one picked to start
    } else {
      _agencies.addAll(IncidentData.involvedDepartments(inc['incType']?.toString())
          .map(IncidentData.normalizeDepartment)
          .where(_agencyCodes.contains));
    }
  }

  // ─── layout ─────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final ts = ThemeService.instance;
    final list = _list;
    final index = list.indexWhere((i) => _QueueState.id(i) == _currentId);
    if (index < 0) {
      return const Dialog(child: SizedBox(height: 200, child: Center(child: ResqLoader(color: AppColors.brand))));
    }
    _lastIndex = index;
    final inc = list[index];
    _resetChoices(inc);
    final model = EmergencyRequestModel.fromMap(inc);
    final style = emergencyTypeStyle(inc);
    final color = style['color'] as Color;
    final sev = severityStyle(inc['severity']?.toString());
    final others = widget.othersOn.value[_currentId] ?? const [];

    return Dialog(
      backgroundColor: ts.cardBackground,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: BorderSide(color: ts.borderColor)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 720),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _queueBar(ts, index, list.length),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _header(ts, model, style, color, sev),
                    if (others.isNotEmpty) ...[const SizedBox(height: 12), _takenBanner(ts, others)],
                    const SizedBox(height: 14),
                    _details(ts, inc, model),
                    const SizedBox(height: 16),
                    widget.eoc ? _agencyPicker(ts) : _unitPicker(ts, inc),
                  ],
                ),
              ),
            ),
            _actions(ts),
          ],
        ),
      ),
    );
  }

  /// "New report · 2 of 5" with Previous and Next.
  Widget _queueBar(ThemeService ts, int index, int total) {
    final list = _list;
    Widget nav(IconData icon, String tip, int? to) => IconButton(
          tooltip: tip,
          visualDensity: VisualDensity.compact,
          onPressed: to == null || _busy ? null : () => _go(list[to]),
          icon: Icon(icon, size: 20),
          color: ts.textPrimary,
          disabledColor: ts.textMuted.withValues(alpha: 0.4),
        );
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      decoration: BoxDecoration(
        color: AppColors.brand.withValues(alpha: 0.08),
        border: Border(bottom: BorderSide(color: ts.borderColor)),
      ),
      child: Row(
        children: [
          const _Pulse(),
          const SizedBox(width: 10),
          Text(
            widget.eoc ? 'Waiting for assignment' : 'Incoming report',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: ts.textPrimary),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(color: AppColors.brand, borderRadius: BorderRadius.circular(10)),
            child: Text('${index + 1} of $total',
                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: Colors.white)),
          ),
          const Spacer(),
          nav(Icons.chevron_left_rounded, 'Previous (older)', index > 0 ? index - 1 : null),
          TextButton.icon(
            onPressed: index < total - 1 && !_busy ? () => _go(list[index + 1]) : null,
            iconAlignment: IconAlignment.end,
            icon: const Icon(Icons.chevron_right_rounded, size: 20),
            label: const Text('Next', style: TextStyle(fontWeight: FontWeight.w800)),
            style: TextButton.styleFrom(foregroundColor: AppColors.brand),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: 'Later (the reports stay waiting)',
            visualDensity: VisualDensity.compact,
            onPressed: _busy ? null : () => Navigator.pop(context),
            icon: Icon(Icons.close_rounded, size: 20, color: ts.textSecondary),
          ),
        ],
      ),
    );
  }

  Widget _header(ThemeService ts, EmergencyRequestModel m, Map style, Color color,
      ({String label, Color color, Color bgColor}) sev) {
    final age = formatTimeAgo(m.sosTimeStamp);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: color.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(14)),
          child: Icon(style['icon'] as IconData, color: color, size: 26),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(m.formattedIncType,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: ts.textPrimary)),
              const SizedBox(height: 2),
              Text('${m.formattedReqId ?? m.formattedIncId} · ${m.formattedTime} · $age',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ts.textSecondary)),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(color: sev.bgColor, borderRadius: BorderRadius.circular(8)),
          child: Text(sev.label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: sev.color)),
        ),
      ],
    );
  }

  Widget _takenBanner(ThemeService ts, List<String> names) {
    const violet = Color(0xFF8B5CF6);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: violet.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: violet.withValues(alpha: 0.5)),
      ),
      child: Row(
        children: [
          const Icon(Icons.groups_rounded, size: 18, color: violet),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${names.join(', ')} ${names.length == 1 ? 'is' : 'are'} on this report. Press Next to take another one.',
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: violet),
            ),
          ),
        ],
      ),
    );
  }

  Widget _details(ThemeService ts, Map<String, dynamic> inc, EmergencyRequestModel m) {
    Widget row(IconData icon, Widget value) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 16, color: ts.textMuted),
              const SizedBox(width: 10),
              Expanded(child: value),
            ],
          ),
        );
    final text = TextStyle(fontSize: 13, color: ts.textPrimary, height: 1.35);
    final hasPhoto = '${inc['image_path'] ?? ''}'.trim().isNotEmpty;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
      decoration: BoxDecoration(
        color: ts.subtleBackground,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: ts.borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          row(Icons.person_outline_rounded,
              Text('${m.citizenName}${m.contactNo.isEmpty ? '' : '  ·  ${m.contactNo}'}', style: text)),
          row(Icons.location_on_outlined, PlaceLabel(inc, maxLines: 2, showStreet: true, style: text)),
          if (m.description.trim().isNotEmpty)
            row(Icons.notes_rounded,
                Text(m.description, maxLines: 4, overflow: TextOverflow.ellipsis, style: text)),
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (hasPhoto) _tag(ts, Icons.photo_camera_outlined, 'Evidence attached'),
                if (m.voicePath.isNotEmpty) _tag(ts, Icons.mic_rounded, 'Voice message'),
                TextButton.icon(
                  onPressed: () => showIncidentDetails(context, m.reqId, eoc: widget.eoc),
                  icon: const Icon(Icons.open_in_new_rounded, size: 15),
                  label: const Text('View full details', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12)),
                  style: TextButton.styleFrom(foregroundColor: AppColors.brand, visualDensity: VisualDensity.compact),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _tag(ThemeService ts, IconData icon, String label) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: ts.cardBackground,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: ts.borderColor),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 13, color: AppColors.brand),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: ts.textSecondary)),
        ]),
      );

  Widget _sectionLabel(ThemeService ts, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(text.toUpperCase(),
            style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, letterSpacing: 0.6, color: ts.textSecondary)),
      );

  Widget _unitPicker(ThemeService ts, Map inc) {
    final units = _availableUnits(inc);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionLabel(ts, 'Send units'),
        if (units.isEmpty)
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.warning.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppColors.warning.withValues(alpha: 0.5)),
            ),
            child: Text(
              'No units are available right now. Accept the report and dispatch once a unit is free.',
              style: TextStyle(fontSize: 12, color: ts.textPrimary),
            ),
          )
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 190),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: units.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (_, i) {
                final u = units[i];
                final on = _units.contains(u.id);
                return InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: _busy ? null : () => setState(() => on ? _units.remove(u.id) : _units.add(u.id)),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: on ? AppColors.brand.withValues(alpha: 0.08) : ts.cardBackground,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: on ? AppColors.brand : ts.borderColor, width: on ? 1.5 : 1),
                    ),
                    child: Row(
                      children: [
                        Icon(on ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                            size: 20, color: on ? AppColors.brand : ts.textMuted),
                        const SizedBox(width: 10),
                        Icon(Icons.local_shipping_rounded, size: 16, color: ts.textSecondary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(u.label,
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ts.textPrimary)),
                        ),
                        if (i == 0 && u.distance != null) ...[
                          Text('Nearest',
                              style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: AppColors.success)),
                          const SizedBox(width: 8),
                        ],
                        Text(u.distance ?? 'No GPS fix', style: TextStyle(fontSize: 11, color: ts.textSecondary)),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _agencyPicker(ThemeService ts) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionLabel(ts, 'Assign to'),
        Row(
          children: [
            for (final a in _agencyCodes) ...[
              Expanded(child: _agencyChoice(ts, a)),
              if (a != _agencyCodes.last) const SizedBox(width: 8),
            ],
          ],
        ),
      ],
    );
  }

  Widget _agencyChoice(ThemeService ts, String code) {
    final sym = agencySymbol(code);
    final on = _agencies.contains(code);
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: _busy ? null : () => setState(() => on ? _agencies.remove(code) : _agencies.add(code)),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color: on ? sym.color.withValues(alpha: 0.12) : ts.cardBackground,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: on ? sym.color : ts.borderColor, width: on ? 1.5 : 1),
        ),
        child: Column(
          children: [
            Icon(sym.icon, color: on ? sym.color : ts.textMuted, size: 22),
            const SizedBox(height: 4),
            Text(code,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: on ? sym.color : ts.textSecondary)),
          ],
        ),
      ),
    );
  }

  Widget _actions(ThemeService ts) {
    final outlined = OutlinedButton.styleFrom(
      foregroundColor: ts.textPrimary,
      side: BorderSide(color: ts.borderColor),
      minimumSize: const Size(0, 44),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    );
    final primaryLabel = widget.eoc
        ? (_agencies.isEmpty ? 'Pick an agency' : 'Assign to ${_agencies.join(' + ')}')
        : (_units.isEmpty ? 'Pick a unit' : 'Dispatch ${_units.length} ${_units.length == 1 ? 'unit' : 'units'}');
    final canPrimary = !_busy && (widget.eoc ? _agencies.isNotEmpty : _units.isNotEmpty);
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: ts.borderColor))),
      child: Row(
        children: [
          if (!widget.eoc) ...[
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _busy ? null : () => _act(_decline),
                icon: const Icon(Icons.cancel_outlined, size: 18),
                label: const Text('Decline', style: TextStyle(fontWeight: FontWeight.w700)),
                style: outlined.copyWith(
                  foregroundColor: const WidgetStatePropertyAll(AppColors.danger),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _busy ? null : () => _act(_accept),
                icon: const Icon(Icons.check_rounded, size: 18),
                label: const Text('Accept', style: TextStyle(fontWeight: FontWeight.w700)),
                style: outlined.copyWith(
                  foregroundColor: const WidgetStatePropertyAll(AppColors.success),
                ),
              ),
            ),
            const SizedBox(width: 10),
          ] else ...[
            Expanded(
              child: OutlinedButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                style: outlined,
                child: const Text('Later', style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            flex: 2,
            child: ElevatedButton.icon(
              onPressed: canPrimary ? () => _act(widget.eoc ? _assign : _dispatch) : null,
              icon: _busy
                  ? const SizedBox(width: 16, height: 16, child: ResqLoader(color: Colors.white))
                  : Icon(widget.eoc ? Icons.assignment_turned_in_rounded : Icons.send_rounded, size: 18),
              label: Text(primaryLabel, style: const TextStyle(fontWeight: FontWeight.w800)),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.brand,
                foregroundColor: Colors.white,
                disabledBackgroundColor: ts.borderColor,
                disabledForegroundColor: ts.textMuted,
                elevation: 0,
                minimumSize: const Size(0, 44),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Shared helpers for the queue's report maps.
abstract final class _QueueState {
  static int id(Map inc) => _IncomingReportQueueState._id(inc);
}

/// Small pulsing dot: something is waiting.
class _Pulse extends StatefulWidget {
  const _Pulse();

  @override
  State<_Pulse> createState() => _PulseState();
}

class _PulseState extends State<_Pulse> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1100))..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
        opacity: Tween(begin: 0.35, end: 1.0).animate(_c),
        child: Container(
          width: 10,
          height: 10,
          decoration: const BoxDecoration(color: AppColors.brand, shape: BoxShape.circle),
        ),
      );
}
