import 'dart:async';

import 'package:dio/dio.dart' show ResponseBody;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/app/providers.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/location/gps_fix.dart';
import 'package:nfc_attendance/core/location/location_tracker.dart';
import 'package:nfc_attendance/core/location/site_status.dart';
import 'package:nfc_attendance/core/queue/sqlite_tap_store.dart';
import 'package:nfc_attendance/core/session/session.dart';
import 'package:nfc_attendance/core/tap/tap_outcome.dart';
import 'package:nfc_attendance/features/home/home_state.dart';

import '../../helpers/app_scope.dart';
import '../../helpers/queue_fixtures.dart';
import '../../helpers/site_fixtures.dart';
import '../../helpers/stub_adapter.dart';

const base = 'http://localhost:8046/nfc/api/v1';

/// Check in / Check out button (check-in methods §5.3) through the real Home controller,
/// tap service and queue, with a GPS stream the test drives.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SqliteTapStore taps;
  late StubAdapter adapter;
  late StreamController<GpsFix> gps;
  late LocationTracker tracker;
  late ProviderContainer container;
  late ResponseBody Function() punch;
  late String statusMethod;

  const session = Session(
    deviceId: 'dev-1',
    serverUrl: base,
    token: 'tok',
    employee: Employee(id: 17, name: 'Ahmed Ali'),
    checkinMethod: CheckinMethod.cardOrGps,
    sites: [office],
  );

  HomeState state() => container.read(homeControllerProvider);
  List<Map<String, Object?>> punches() => [
    for (var i = 0; i < adapter.requests.length; i++)
      if (adapter.requests[i].uri.path.endsWith('/punch')) adapter.bodyOf(i),
  ];

  Future<void> fixAt(double meters, {Duration age = Duration.zero}) async {
    gps.add(north(meters, accuracy: 5, capturedAt: DateTime.now().subtract(age)));
    await pumpEventQueue();
  }

  setUp(() async {
    taps = await openMemoryStore();
    statusMethod = 'card_or_gps';
    punch = () => jsonResponse(200, {
      'result': 'check_in',
      'message': 'Checked in at 08:59 — Centrix Office',
      'site': 'Centrix Office',
      'time': '2026-11-27T05:59:00Z',
    });
    adapter = StubAdapter((request) {
      final path = request.uri.path;
      if (path.endsWith('/punch')) return punch();
      if (path.endsWith('/status')) {
        return jsonResponse(200, {
          'employee': {'id': 17, 'name': 'Ahmed Ali'},
          'state': 'checked_in',
          'settings': {
            'punch_mode': 'auto',
            'photo_required': false,
            'checkin_method': statusMethod,
            'sites': statusMethod == 'card' ? <Object?>[] : [office.toJson()],
          },
        });
      }
      return jsonResponse(200, {'ok': true});
    });
    gps = StreamController<GpsFix>.broadcast();
    tracker = LocationTracker(openStream: () => gps.stream);
    container = ProviderContainer(
      overrides: appOverrides(
        session: session,
        taps: taps,
        adapter: adapter,
        store: memorySessionStore(),
        extra: [locationTrackerProvider.overrideWithValue(tracker)],
      ),
    );
    final sub = container.listen(homeControllerProvider, (_, _) {});
    tracker.start();
    await pumpEventQueue();
    addTearDown(() async {
      await pumpEventQueue();
      sub.close();
      container.dispose();
      tracker.dispose();
      await gps.close();
      await taps.close();
    });
  });

  test('the session\'s method and sites reach Home; applySession replaces them', () {
    expect(state().checkinMethod, CheckinMethod.cardOrGps);
    expect(state().sites, [office]);
    expect(state().usesButton, isTrue);
    container
        .read(homeControllerProvider.notifier)
        .applySession(
          session.withStatus(
            employee: session.employee!,
            punchMode: PunchMode.auto,
            photoRequired: false,
            checkinMethod: CheckinMethod.anywhere,
          ),
        );
    expect(state().checkinMethod, CheckinMethod.anywhere);
    expect(state().sites, isEmpty);
  });

  test('GPS: a fresh fix inside the office → at; a stale one or none → no fix', () async {
    expect(state().siteStatus, isA<SiteNoFix>());
    await fixAt(20);
    expect((state().siteStatus as SiteAt).site, office);
    expect(state().buttonEnabled, isTrue);
    await fixAt(20, age: const Duration(minutes: 5));
    expect(state().gpsFix, isNull);
    expect(state().siteStatus, isA<SiteNoFix>());
    expect(state().buttonEnabled, isFalse);
  });

  test('pressing the button inside a site: punch without card_uid, result shown', () async {
    await fixAt(20);
    final outcome = await container.read(homeControllerProvider.notifier).onCheckInButton(null);
    expect(outcome, isA<TapSent>());
    expect((outcome as TapSent).byButton, isTrue);
    expect(state().processing, isFalse);
    expect(state().result, same(outcome));
    final body = punches().single;
    expect(body.containsKey('card_uid'), isFalse);
    expect(body['action'], 'auto');
  });

  test('Card or GPS outside every site: the button does nothing', () async {
    await fixAt(1234);
    expect(state().siteStatus, isA<SiteNear>());
    expect(state().buttonEnabled, isFalse);
    final outcome = await container.read(homeControllerProvider.notifier).onCheckInButton(null);
    expect(outcome, isA<TapIgnored>());
    expect(punches(), isEmpty);
    expect(await taps.recent(), isEmpty);
  });

  test('card_required: status is re-read and the card UI comes back', () async {
    await fixAt(20);
    statusMethod = 'card'; // HR switched the employee back to the card
    punch = () => jsonResponse(
      422,
      errorBody('card_required', 'Your check-in method is the NFC card. Tap the card or ask HR.'),
    );
    final outcome = await container.read(homeControllerProvider.notifier).onCheckInButton(null);
    expect((outcome as TapRejected).code, 'card_required');
    for (var i = 0; i < 20 && state().usesButton; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(adapter.requests.where((r) => r.uri.path.endsWith('/status')), isNotEmpty);
    expect(state().checkinMethod, CheckinMethod.card);
    expect(state().sites, isEmpty);
    expect(state().usesButton, isFalse);
  });
}
