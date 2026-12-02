// Needs the database emulator: firebase emulators:start --only database --project demo-resq
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:resq_application/services/confidential.dart';
import 'package:resq_application/services/incident_data.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/emulator_firebase.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final db = EmulatorFirebase();

  setUpAll(() => HttpOverrides.global = null); // let tests reach the local emulator

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await db.reset();
    await db.seed('', {
      'users': {
        'pnp1': {'id': 1, 'fullName': 'PNP Admin', 'email': 'pnp1@x.com', 'role': 'Admin', 'department': 'PNP', 'deptID': 1},
        'bfp1': {'id': 2, 'fullName': 'BFP Admin', 'email': 'bfp1@x.com', 'role': 'Admin', 'department': 'BFP', 'deptID': 2},
        'eoc1': {'id': 5, 'fullName': 'EOC', 'email': 'eoc@x.com', 'role': 'Superadmin'},
        'cit1': {'id': 3, 'fullName': 'Juan Dela Cruz', 'email': 'cit1@x.com', 'contactNo': '09171234567', 'role': 'Citizen'},
      },
      'departments': {
        '1': {'dept_ID': 1, 'deptName': 'PNP'},
        '2': {'dept_ID': 2, 'deptName': 'BFP'},
      },
    });
  });

  Future<void> fileCrime() => db.run(() => IncidentData.createIncident(
      citizenId: '3', incidentType: 'Crime', description: 'Secret details', latitude: 13.42, longitude: 123.48, images: []));

  test('Only the agency itself can turn sharing off', () async {
    expect((await db.call('PATCH', 'agency_settings/PNP', uid: 'pnp1', body: {'confidential': true})).statusCode, 200);
    expect((await db.call('PATCH', 'agency_settings/PNP', uid: 'bfp1', body: {'confidential': false})).statusCode, isNot(200));
    expect((await db.call('PATCH', 'agency_settings/PNP', uid: 'eoc1', body: {'confidential': false})).statusCode, isNot(200));
  });

  test('Sharing off: the EOC sees the report but not its details', () async {
    await db.seed('agency_settings/PNP', {'confidential': true});
    await EmulatorFirebase.signInAs('cit1');
    await fileCrime();

    final inc = await db.read('incidents/1') as Map;
    expect(inc['incType'], 'Crime'); // type, place and status stay visible
    expect(inc['latitude'], 13.42);
    expect(inc['description'], isNull); // details are not on the shared record
    expect(inc['residentName'], isNull);
    expect((await db.read('incident_private/PNP/1'))['description'], 'Secret details');

    // The database refuses the EOC; the agency and the reporter can read it
    expect((await db.call('GET', 'incident_private/PNP/1', uid: 'eoc1')).statusCode, isNot(200));
    expect((await db.call('GET', 'incident_private/PNP', uid: 'eoc1')).statusCode, isNot(200));
    expect((await db.call('GET', 'incident_private/PNP', uid: 'bfp1')).statusCode, isNot(200));
    expect((await db.call('GET', 'incident_private/PNP', uid: 'pnp1')).statusCode, 200);
    expect((await db.call('GET', 'incident_private/PNP/1', uid: 'cit1')).statusCode, 200);

    // The log has no details either
    final logs = (await db.read('system_logs') as Map).values.cast<Map>();
    final created = logs.firstWhere((l) => l['action'] == 'EMERGENCY_REQUEST_CREATED');
    expect(created['details']['confidential'], isTrue);
    expect(created['details']['citizen'], isNull);
    expect(created['details']['report']['description'], isNull);

    // The PNP admin's screens get the details back; the EOC's get placeholders
    await EmulatorFirebase.signInAs('pnp1');
    expect((await db.run(() => IncidentData.getIncident('1')))!['description'], 'Secret details');
    await EmulatorFirebase.signInAs('eoc1');
    final eoc = (await db.run(() => IncidentData.getIncident('1')))!;
    expect(eoc['residentName'], 'Confidential');
    expect(eoc['description'], isNot(contains('Secret')));
  });

  test('Sharing on (default): nothing changes', () async {
    await EmulatorFirebase.signInAs('cit1');
    await fileCrime();
    final inc = await db.read('incidents/1') as Map;
    expect(inc['description'], 'Secret details');
    expect(inc[Confidential.marker], isNull);
    expect(await db.read('incident_private'), isNull);
  });
}
