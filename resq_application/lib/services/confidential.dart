import 'firebase_rest.dart';
import 'incident_data.dart';

/// Confidential incidents: an agency can turn off sharing incident details with the EOC.
///
/// When a citizen reports something for such an agency, the private parts (who reported,
/// their phone, notes, photos, voice message) are saved under
/// `incident_private/<AGENCY>/<Req_ID>` instead of on the incident. Database rules let only
/// that agency's admins (and the reporter) read them; the EOC cannot. The incident itself
/// keeps what the EOC may see: type, status, time, location / barangay and dispatched units.
class Confidential {
  /// Fields that stay with the agency.
  static const fields = ['residentName', 'contactNo', 'description', 'image_path', 'voice_path', 'Citizen_ID', 'fromGuest'];

  /// Agencies that copies were saved for (set on the incident).
  static const marker = 'privateIn';

  // ─── setting ─────────────────────────────────────────────────────────────

  /// Whether [agency] keeps incident details from the EOC.
  static Future<bool> isOn(String agency) async => await Rtdb.get('agency_settings/$agency/confidential') == true;

  static Future<void> set(String agency, bool on) => Rtdb.update('agency_settings/$agency', {'confidential': on});

  /// Of [agencies], the ones with sharing turned off.
  static Future<Set<String>> lockedOf(Iterable<String> agencies) async {
    final all = await Rtdb.get('agency_settings');
    if (all is! Map) return {};
    return {for (final a in agencies) if (all[a] is Map && all[a]['confidential'] == true) a};
  }

  // ─── saving ──────────────────────────────────────────────────────────────

  /// Splits a new incident for [agencies]: returns the extra paths to write (the private
  /// copies) and strips the private fields from [incident]. Nothing changes when none of
  /// the agencies has sharing off.
  static Future<Map<String, dynamic>> split(Map<String, dynamic> incident, String id, List<String> agencies) async {
    final locked = await lockedOf(agencies);
    if (locked.isEmpty) return {};
    final private = <String, dynamic>{
      'citizenUid': incident['citizenUid'],
      for (final f in fields)
        if (incident[f] != null) f: incident[f],
    };
    for (final f in fields) {
      incident.remove(f);
    }
    // Every agency on the report works from the same details, so each gets a copy
    incident[marker] = agencies;
    return {for (final a in agencies) 'incident_private/$a/$id': private};
  }

  static bool isConfidential(Map incident) => incident[marker] is List && (incident[marker] as List).isNotEmpty;

  // ─── reading ─────────────────────────────────────────────────────────────

  /// Puts the private details back into [incidents] for whoever may see them:
  /// an agency admin (its own copies) or the reporter. For the EOC, confidential incidents
  /// get "Confidential" placeholders so screens don't show blanks.
  static Future<void> fillIn(List<Map<String, dynamic>> incidents) async {
    final hidden = incidents.where(isConfidential).toList();
    if (hidden.isEmpty) return;
    Map<String, dynamic> user;
    try {
      user = await IncidentData.me();
    } catch (_) {
      user = {};
    }
    final role = user['role'];
    final dept = IncidentData.normalizeDepartment(user['department']?.toString());

    if (role == 'Admin') {
      final node = await _safeGet('incident_private/$dept');
      // Numeric keys may come back as a list
      final mine = <String, dynamic>{
        if (node is Map) for (final e in node.entries) '${e.key}': e.value,
        if (node is List) for (var i = 0; i < node.length; i++) if (node[i] != null) '$i': node[i],
      };
      for (final inc in hidden) {
        final p = mine['${inc['Req_ID']}'];
        if (p is Map) {
          inc.addAll(Map<String, dynamic>.from(p));
        } else {
          _placeholders(inc);
        }
      }
      return;
    }
    if (role == 'Superadmin') {
      for (final inc in hidden) {
        _placeholders(inc);
      }
      return;
    }
    // Reporter: their own copies, one read each
    await Future.wait([
      for (final inc in hidden)
        if (inc['citizenUid'] == FirebaseAuthRest.uid)
          _safeGet('incident_private/${(inc[marker] as List).first}/${inc['Req_ID']}').then((p) {
            if (p is Map) inc.addAll(Map<String, dynamic>.from(p));
          }),
    ]);
  }

  static Future<dynamic> _safeGet(String path) async {
    try {
      return await Rtdb.get(path);
    } catch (_) {
      return null; // not allowed or offline: keep it hidden
    }
  }

  static void _placeholders(Map<String, dynamic> inc) {
    final who = (inc[marker] as List).join(' / ');
    inc['residentName'] = 'Confidential';
    inc['contactNo'] = 'Hidden';
    inc['description'] = 'Details are kept private by $who.';
    inc['confidentialNote'] = 'Confidential: $who does not share incident details with the EOC.';
  }

  /// A copy of [details] for the audit log with the private parts left out.
  static Map<String, dynamic> forLog(Map<String, dynamic> details) {
    final copy = Map<String, dynamic>.from(details);
    copy.remove('citizen');
    copy.remove('citizenName');
    copy.remove('contactNo');
    copy.remove('citizenUid');
    final report = copy['report'];
    if (report is Map) {
      copy['report'] = Map<String, dynamic>.from(report)
        ..remove('description')
        ..remove('photos')
        ..remove('videos')
        ..remove('voiceMessage');
    }
    copy['confidential'] = true;
    return copy;
  }
}
