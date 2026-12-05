import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart' show ResponseBody;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/app/providers.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/location/gps_fix.dart';
import 'package:nfc_attendance/core/location/location_tracker.dart';
import 'package:nfc_attendance/core/photo/punch_photo.dart';
import 'package:nfc_attendance/core/queue/sqlite_tap_store.dart';
import 'package:nfc_attendance/core/session/session.dart';
import 'package:nfc_attendance/core/tap/tap_outcome.dart';
import 'package:nfc_attendance/features/home/home_controller.dart';
import 'package:nfc_attendance/features/home/home_state.dart';

import '../../helpers/app_scope.dart';
import '../../helpers/queue_fixtures.dart';
import '../../helpers/site_fixtures.dart';
import '../../helpers/stub_adapter.dart';

const base = 'http://localhost:8046/nfc/api/v1';
const card = '04DB8FE23B1590';

const registered = Session(
  deviceId: 'dev-1',
  serverUrl: base,
  token: 'tok',
  employee: Employee(id: 17, name: 'Ahmed Ali'),
  photoRequired: true,
  faceCheck: FaceCheck(isRequired: true, isRegistered: true),
);

const faceCheckOff = Session(
  deviceId: 'dev-1',
  serverUrl: base,
  token: 'tok',
  employee: Employee(id: 17, name: 'Ahmed Ali'),
);

/// Face check at check-in (face check §4.2) through the real Home controller, tap service, queue
/// and session, with a GPS stream the test drives.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SqliteTapStore taps;
  late StubAdapter adapter;
  late StreamController<GpsFix> gps;
  late LocationTracker tracker;
  late ProviderContainer container;
  late List<ResponseBody Function()> punchAnswers;
  late ResponseBody Function() statusAnswer;

  ResponseBody status({required bool photo, Map<String, Object?>? face}) => jsonResponse(200, {
    'employee': {'id': 17, 'name': 'Ahmed Ali'},
    'state': 'checked_out',
    'settings': {'punch_mode': 'auto', 'photo_required': photo, 'face_check': ?face},
  });

  ResponseBody mismatch(int triesLeft) => jsonResponse(
    422,
    errorBody(
      'face_mismatch',
      "Your face doesn't match. Face the camera in good light and try again.",
      {'tries_left': triesLeft},
    ),
  );

  PunchPhoto photo(int n) =>
      PunchPhoto(jpeg: Uint8List.fromList([0xFF, 0xD8, n, 0xFF, 0xD9]), takenAt: DateTime.now(), faces: 1)
          .withBlink();

  HomeController home() => container.read(homeControllerProvider.notifier);
  HomeState state() => container.read(homeControllerProvider);
  Session session() => container.read(sessionProvider);
  List<Map<String, Object?>> punches() => [
    for (var i = 0; i < adapter.requests.length; i++)
      if (adapter.requests[i].uri.path.endsWith('/punch')) adapter.bodyOf(i),
  ];
  int statusCalls() => adapter.requests.where((r) => r.uri.path.endsWith('/status')).length;

  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 50 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> start(Session initial) async {
    container = ProviderContainer(
      overrides: appOverrides(
        session: initial,
        taps: taps,
        adapter: adapter,
        store: memorySessionStore(),
        extra: [locationTrackerProvider.overrideWithValue(tracker)],
      ),
    );
    final sub = container.listen(homeControllerProvider, (_, _) {});
    tracker.start();
    gps.add(north(20, accuracy: 5, capturedAt: DateTime.now()));
    await pumpEventQueue();
    addTearDown(() async {
      await pumpEventQueue();
      sub.close();
      container.dispose();
    });
  }

  setUp(() async {
    taps = await openMemoryStore();
    punchAnswers = [];
    statusAnswer = () => status(photo: true, face: {'required': true, 'registered': true});
    adapter = StubAdapter((request) {
      final path = request.uri.path;
      if (path.endsWith('/punch')) return punchAnswers.removeAt(0)();
      if (path.endsWith('/status')) return statusAnswer();
      return jsonResponse(200, {'ok': true});
    });
    gps = StreamController<GpsFix>.broadcast();
    tracker = LocationTracker(openStream: () => gps.stream);
    addTearDown(() async {
      tracker.dispose();
      await gps.close();
      await taps.close();
    });
  });

  test('face_mismatch → Try again: the same tap with a new photo; the third failure goes to HR review', () async {
    await start(registered);
    punchAnswers = [
      () => mismatch(1),
      () => mismatch(0),
      () => jsonResponse(200, {
        'result': 'check_in',
        'message': "Checked in at 08:59 — Centrix Office\nYour face didn't match: sent to HR for review.",
        'site': 'Centrix Office',
        'time': '2026-11-29T05:59:00Z',
        'face_review': true,
      }),
    ];
    final first = await home().onCardRead(card, takePhoto: () async => photo(1));
    expect((first as TapRejected).triesLeft, 1);
    expect(first.canRetryFace, isTrue);
    expect(state().result, same(first));

    final second = await home().retryFace(takePhoto: () async => photo(2));
    expect((second as TapRejected).triesLeft, 0);
    expect(state().result, same(second));

    final third = await home().retryFace(takePhoto: () async => photo(3));
    expect((third as TapSent).faceReview, isTrue);
    expect(state().result, same(third));
    expect(state().processing, isFalse);

    final bodies = punches();
    expect(bodies, hasLength(3));
    expect(bodies.map((b) => b['client_uuid']).toSet(), hasLength(1), reason: 'the same tap each time');
    expect(bodies.map((b) => (b['photo']! as Map)['data']).toSet(), hasLength(3), reason: 'a new photo each time');
    expect(bodies.map((b) => b['face']), everyElement({'blink': true}));
    expect(await taps.recent(), hasLength(1), reason: 'one row in History');
  });

  test('Try again is only for a face mismatch', () async {
    await start(registered);
    punchAnswers = [() => jsonResponse(422, errorBody('too_soon', 'Too soon after your last tap.'))];
    await home().onCardRead(card, takePhoto: () async => photo(1));
    expect(await home().retryFace(takePhoto: () async => photo(2)), isA<TapIgnored>());
    expect(punches(), hasLength(1));
  });

  test('Try again, then Cancel on the camera: back to Home, nothing sent', () async {
    await start(registered);
    punchAnswers = [() => mismatch(1)];
    await home().onCardRead(card, takePhoto: () async => photo(1));
    expect(await home().retryFace(takePhoto: () async => null), isA<TapCancelled>());
    expect(state().result, isNull);
    expect(state().processing, isFalse);
    expect(punches(), hasLength(1));
  });

  test('face_registration_required → /status first → the session needs registration', () async {
    await start(registered);
    statusAnswer = () => status(photo: true, face: {'required': true, 'registered': false}); // HR reset the face
    punchAnswers = [() => jsonResponse(409, errorBody('face_registration_required', 'Register your face to check in.'))];
    final outcome = await home().onCardRead(card, takePhoto: () async => photo(1));
    expect((outcome as TapRejected).code, 'face_registration_required');
    await until(() => session().needsFaceRegistration);
    expect(statusCalls(), greaterThan(0));
    expect(session().needsFaceRegistration, isTrue, reason: 'the router now opens the registration flow');
  });

  test('face_registration_required and /status unreachable: registration all the same', () async {
    await start(registered);
    statusAnswer = () => jsonResponse(503, {});
    punchAnswers = [() => jsonResponse(409, errorBody('face_registration_required', 'Register your face to check in.'))];
    await home().onCardRead(card, takePhoto: () async => photo(1));
    await until(() => session().needsFaceRegistration);
    expect(session().needsFaceRegistration, isTrue);
    expect(session().photoRequired, isTrue);
  });

  test('HR just switched face check on: photo_required → /status → registration', () async {
    await start(faceCheckOff);
    statusAnswer = () => status(photo: true, face: {'required': true, 'registered': false});
    punchAnswers = [() => jsonResponse(422, errorBody('photo_required', 'A photo is required.'))];
    final outcome = await home().onCardRead(card);
    expect((outcome as TapRejected).code, 'photo_required');
    await until(() => session().needsFaceRegistration);
    expect(session().needsFaceRegistration, isTrue);
    expect(state().photoRequired, isTrue);
  });

  test('face check off (or exempt): unchanged — no registration, face.blink false, no photo', () async {
    await start(faceCheckOff);
    statusAnswer = () => status(photo: false);
    punchAnswers = [
      () => jsonResponse(200, {
        'result': 'check_in',
        'message': 'Checked in at 08:59 — Centrix Office',
        'site': 'Centrix Office',
      }),
    ];
    final outcome = await home().onCardRead(card);
    expect((outcome as TapSent).faceReview, isFalse);
    final body = punches().single;
    expect(body['face'], {'blink': false});
    expect(body.containsKey('photo'), isFalse);
    await pumpEventQueue();
    expect(session().needsFaceRegistration, isFalse);
  });
}
