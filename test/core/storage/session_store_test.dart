import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/storage/key_value_store.dart';
import 'package:nfc_attendance/core/storage/session_store.dart';

void main() {
  late MemoryKeyValueStore kv;
  late SessionStore store;
  var ids = 0;

  setUp(() {
    kv = MemoryKeyValueStore();
    store = SessionStore(kv, newDeviceId: () => 'device-${++ids}');
  });

  test('first load creates the app-install device ID once and keeps it', () async {
    final first = await store.load();
    final second = await store.load();
    expect(first.deviceId, startsWith('device-'));
    expect(second.deviceId, first.deviceId);
    expect(first.serverUrl, isNull);
    expect(first.isLoggedIn, isFalse);
  });

  test('server URL, token, employee and punch mode survive a reload', () async {
    await store.load();
    await store.saveServerUrl('http://localhost:8046/nfc/api/v1');
    await store.saveLogin(
      token: 'tok',
      employee: const Employee(id: 17, name: 'Ahmed Ali'),
      punchMode: PunchMode.manual,
      photoRequired: true,
    );
    final session = await store.load();
    expect(session.serverUrl, 'http://localhost:8046/nfc/api/v1');
    expect(session.token, 'tok');
    expect(session.employee!.name, 'Ahmed Ali');
    expect(session.punchMode, PunchMode.manual);
    expect(session.photoRequired, isTrue);
    expect(session.isLoggedIn, isTrue);
  });

  test('clearLogin keeps the server URL and device ID', () async {
    final before = await store.load();
    await store.saveServerUrl('https://erp.client.com/nfc/api/v1');
    await store.saveLogin(
      token: 't',
      employee: const Employee(id: 1, name: 'A'),
      punchMode: PunchMode.auto,
    );
    await store.clearLogin();
    final after = await store.load();
    expect(after.token, isNull);
    expect(after.employee, isNull);
    expect(after.serverUrl, 'https://erp.client.com/nfc/api/v1');
    expect(after.deviceId, before.deviceId);
  });

  group('check-in method and sites (check-in methods §5.1)', () {
    const office = Site(id: 7, name: 'Centrix Office', lat: 29.3759, lng: 47.9774, radiusM: 100);

    test('clearLogin forgets the method and the site points', () async {
      await store.saveLogin(
        token: 't',
        employee: const Employee(id: 1, name: 'A'),
        punchMode: PunchMode.auto,
        checkinMethod: CheckinMethod.anywhere,
        sites: const [office],
      );
      await store.clearLogin();
      final after = await store.load();
      expect(after.checkinMethod, CheckinMethod.card);
      expect(after.sites, isEmpty);
    });

    test('survive a restart; saveEmployee overwrites both', () async {
      await store.load();
      await store.saveLogin(
        token: 'tok',
        employee: const Employee(id: 17, name: 'Ahmed Ali'),
        punchMode: PunchMode.auto,
        checkinMethod: CheckinMethod.anywhere,
        sites: const [office],
      );
      final restarted = await SessionStore(kv, newDeviceId: () => 'other').load();
      expect(restarted.checkinMethod, CheckinMethod.anywhere);
      expect(restarted.sites, [office]);
      await store.saveEmployee(
        employee: const Employee(id: 17, name: 'Ahmed Ali'),
        punchMode: PunchMode.auto,
        checkinMethod: CheckinMethod.card,
        sites: const [],
      );
      final session = await store.load();
      expect(session.checkinMethod, CheckinMethod.card);
      expect(session.sites, isEmpty);
    });

    test('nothing stored: card, no sites', () async {
      final session = await store.load();
      expect(session.checkinMethod, CheckinMethod.card);
      expect(session.sites, isEmpty);
    });

    test('corrupt sites JSON: no sites, the session is kept', () async {
      await store.saveServerUrl('https://erp.client.com/nfc/api/v1');
      await store.saveLogin(
        token: 'tok',
        employee: const Employee(id: 17, name: 'Ahmed Ali'),
        punchMode: PunchMode.auto,
        checkinMethod: CheckinMethod.cardOrGps,
        sites: const [office],
      );
      kv.values['sites'] = '[{"id": 7,';
      final session = await store.load();
      expect(session.sites, isEmpty);
      expect(session.checkinMethod, CheckinMethod.cardOrGps);
      expect(session.token, 'tok');
      expect(session.serverUrl, 'https://erp.client.com/nfc/api/v1');
    });
  });

  test('unreadable storage (e.g. Android keystore lost) resets instead of crashing', () async {
    kv.failReads = true;
    final session = await store.load();
    expect(session.serverUrl, isNull);
    expect(session.deviceId, isNotEmpty);
  });

  group('face check (face check §3.7)', () {
    const employee = Employee(id: 17, name: 'Ahmed Ali');
    const required = FaceCheck(isRequired: true);

    test('saved with the login and the status, and by saveFaceCheck; cleared on logout', () async {
      await store.load();
      await store.saveLogin(token: 't', employee: employee, punchMode: PunchMode.auto, faceCheck: required);
      expect((await store.load()).faceCheck, required);
      await store.saveEmployee(employee: employee, punchMode: PunchMode.auto);
      expect((await store.load()).faceCheck, FaceCheck.off);
      await store.saveFaceCheck(const FaceCheck(isRequired: true, isRegistered: true), photoRequired: true);
      final loaded = await store.load();
      expect(loaded.faceCheck, const FaceCheck(isRequired: true, isRegistered: true));
      expect(loaded.photoRequired, isTrue);
      await store.clearLogin();
      expect((await store.load()).faceCheck, FaceCheck.off);
    });

    test('exempt is kept across restarts', () async {
      await store.load();
      const exempt = FaceCheck(isExempt: true);
      await store.saveLogin(token: 't', employee: employee, punchMode: PunchMode.auto, faceCheck: exempt);
      expect((await store.load()).faceCheck, exempt);
      await store.saveEmployee(employee: employee, punchMode: PunchMode.auto, faceCheck: exempt);
      expect((await store.load()).faceCheck, exempt);
    });

    test('nothing stored (the app before face check) or corrupt JSON → off, the rest is kept', () async {
      await store.load();
      await store.saveLogin(token: 't', employee: employee, punchMode: PunchMode.manual);
      kv.values.remove('face_check');
      expect((await store.load()).faceCheck, FaceCheck.off);
      kv.values['face_check'] = '{not json';
      final session = await store.load();
      expect(session.faceCheck, FaceCheck.off);
      expect(session.token, 't');
      expect(session.punchMode, PunchMode.manual);
    });
  });
}
