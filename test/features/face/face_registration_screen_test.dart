import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart' show DioException, RequestOptions, ResponseBody;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/app/providers.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/photo/face_finder.dart';
import 'package:nfc_attendance/core/queue/sqlite_tap_store.dart';
import 'package:nfc_attendance/core/session/session.dart';
import 'package:nfc_attendance/features/face/face_registration_screen.dart';

import '../../helpers/app_scope.dart';
import '../../helpers/face_fixtures.dart';
import '../../helpers/localized.dart';
import '../../helpers/photo_fakes.dart';
import '../../helpers/queue_fixtures.dart';
import '../../helpers/stub_adapter.dart';

const base = 'http://localhost:8046/nfc/api/v1';

const needsFace = Session(
  deviceId: 'dev-1',
  serverUrl: base,
  token: 'tok',
  employee: Employee(id: 17, name: 'Ahmed Ali'),
  photoRequired: true,
  faceCheck: FaceCheck(isRequired: true),
);

Map<String, Object?> statusBody({required bool registered, bool required = true}) => {
  'employee': {'id': 17, 'name': 'Ahmed Ali'},
  'state': 'checked_out',
  'settings': {
    'punch_mode': 'auto',
    'photo_required': true,
    'face_check': {'required': required, 'registered': registered},
  },
};

void main() {
  late SqliteTapStore taps;
  late StubAdapter adapter;
  late ProviderContainer container;
  late List<FakeCamera> cameras;
  late FakeFaceFinder faces;
  late int done;
  late ResponseBody Function() registerAnswer;
  late ResponseBody Function() statusAnswer;

  setUpAll(() async => taps = await openMemoryStore());
  tearDownAll(() => taps.close());
  setUp(() {
    cameras = [];
    done = 0;
    registerAnswer = () => jsonResponse(200, {'registered': true, 'message': 'Face registered.'});
    statusAnswer = () => jsonResponse(200, statusBody(registered: false));
    adapter = StubAdapter((request) {
      final path = request.uri.path;
      if (path.endsWith('/face/register')) return registerAnswer();
      if (path.endsWith('/status')) return statusAnswer();
      return jsonResponse(200, {'ok': true});
    });
  });

  FakeCamera camera() => cameras.last;

  Future<void> pump(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
    bool canStream = true,
    Future<String?> Function()? localIp,
  }) async {
    await pumpLocalized(
      tester,
      ProviderScope(
        overrides: appOverrides(session: needsFace, taps: taps, adapter: adapter, store: memorySessionStore()),
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context);
            return FaceRegistrationScreen(
              onDone: () => done++,
              newCamera: () {
                final camera = FakeCamera()..canStream = canStream;
                cameras.add(camera);
                return camera;
              },
              newFaceFinder: () => faces = FakeFaceFinder([goodScan]),
              encode: fakeEncode,
              localIp: localIp ?? () async => '192.168.1.25',
            );
          },
        ),
      ),
      locale: locale,
    );
  }

  Future<void> agree(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('face.agree')));
    await tester.pump();
    await tester.pump();
    await tester.pump();
  }

  Future<void> frame(WidgetTester tester, FaceScan scan) async {
    faces.frameScan = scan;
    camera().sendFrame();
    await tester.pump();
    await tester.pump();
  }

  FaceScan look({double eyes = 0.95, double yaw = 0}) => scanOf([face(eyes: eyes, yaw: yaw)]);

  /// Every step of the guide passes; the photos are then being sent.
  Future<void> passGuide(WidgetTester tester) async {
    for (final scan in [look(), look(), look(), look(eyes: 0.05), look(), look(yaw: 31), look(yaw: -31)]) {
      await frame(tester, scan);
    }
  }

  int statusCalls() => adapter.requests.where((r) => r.uri.path.endsWith('/status')).length;

  List<Map<String, Object?>> registrations() => [
    for (var i = 0; i < adapter.requests.length; i++)
      if (adapter.requests[i].uri.path.endsWith('/face/register')) adapter.bodyOf(i),
  ];

  testWidgets('consent: what is stored and where; Agree / Not now; no camera yet', (tester) async {
    await pump(tester);
    expect(find.text('Face check'), findsOneWidget);
    expect(
      find.text(
        "Your company uses face check. TapIn360 stores a face template on your company's TapIn360 server, "
        'only for attendance. HR can delete it; it is deleted when you leave.',
      ),
      findsOneWidget,
    );
    expect(find.byKey(const Key('face.agree')), findsOneWidget);
    expect(find.byKey(const Key('face.not_now')), findsOneWidget);
    expect(cameras, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Not now: logged out; Login will say "Ask HR about face check."', (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const Key('face.not_now')));
    await settle(tester);
    final session = container.read(sessionProvider);
    expect((session.isLoggedIn, session.faceDeclined), (false, true));
    expect(adapter.requests.map((r) => r.uri.path), contains(endsWith('/logout')));
    expect(cameras, isEmpty);
  });

  testWidgets('Agree → guide → both photos sent with consent → "Face registered" → Continue', (tester) async {
    final ip = Completer<String?>(); // holds the send, so "Registering your face…" can be seen
    await pump(tester, localIp: () => ip.future);
    await agree(tester);
    expect(cameras, hasLength(1));
    expect(find.text('Look straight'), findsOneWidget);
    await passGuide(tester);
    expect(find.text('Registering your face…'), findsOneWidget);
    ip.complete('192.168.1.25');
    await settle(tester);

    final body = registrations().single;
    final jpeg = base64Encode([0xFF, 0xD8, 9, 9, 0xFF, 0xD9]);
    expect(body['photos'], [jpeg, jpeg]);
    expect(body['consent'], isTrue);
    expect(body['device'], {'hardware_id': 'hw-test-1', 'local_ip': '192.168.1.25'});
    expect(body, contains('app_version'));
    expect(find.text('Face registered'), findsOneWidget);
    expect(find.text('You can now check in.'), findsOneWidget);
    expect(container.read(sessionProvider).needsFaceRegistration, isFalse);
    expect(done, 0, reason: 'the success screen stays until Continue');
    await tester.tap(find.byKey(const Key('face.continue')));
    expect(done, 1);
  });

  const photoRefusals = <(int, String, String)>[
    (422, 'no_face', 'No face found. Look straight at the camera and try again.'),
    (422, 'two_faces', 'More than one face in the picture. Make sure you are alone and try again.'),
    (422, 'face_photos_differ', 'The two photos do not show the same face. Try again.'),
    (422, 'invalid_photo', 'The photo could not be read.'),
    (422, 'consent_required', 'Consent is required.'),
  ];
  for (final (status, code, message) in photoRefusals) {
    testWidgets('$code: the server message with Try again, which starts a new guide', (tester) async {
      registerAnswer = () => jsonResponse(status, errorBody(code, message));
      await pump(tester);
      await agree(tester);
      await passGuide(tester);
      await settle(tester);
      expect(find.text(message), findsOneWidget);
      expect(container.read(sessionProvider).needsFaceRegistration, isTrue);
      await tester.tap(find.byKey(const Key('face.try_again')));
      await tester.pump();
      await tester.pump();
      expect(cameras, hasLength(2), reason: 'a fresh camera for the new guide');
      expect(find.text('Look straight'), findsOneWidget);
      expect(find.text('Step 1 of 4'), findsOneWidget);
    });
  }

  testWidgets('no connection: the message; Try again sends the same photos (no new guide)', (tester) async {
    registerAnswer = () => throw DioException.connectionError(requestOptions: RequestOptions(), reason: 'down');
    await pump(tester);
    await agree(tester);
    await passGuide(tester);
    await settle(tester);
    expect(find.text("Can't reach the server. Check your internet connection and try again."), findsOneWidget);
    registerAnswer = () => jsonResponse(200, {'registered': true, 'message': 'Face registered.'});
    await tester.tap(find.byKey(const Key('face.try_again')));
    await settle(tester);
    expect(find.text('Face registered'), findsOneWidget);
    expect(cameras, hasLength(1));
    final sent = registrations();
    expect(sent, hasLength(2));
    expect(sent.last['photos'], sent.first['photos']);
  });

  testWidgets('phone not approved (403): the message; Try again sends the same photos', (tester) async {
    registerAnswer = () => jsonResponse(403, errorBody('device_not_allowed', 'This phone is not approved for you.'));
    await pump(tester);
    await agree(tester);
    await passGuide(tester);
    await settle(tester);
    expect(find.text('This phone is not approved for you.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('face.try_again')));
    await settle(tester);
    expect(cameras, hasLength(1));
    expect(registrations(), hasLength(2));
  });

  testWidgets('409 already_registered (the first reply was lost): "Face registered" as on success', (tester) async {
    registerAnswer = () => jsonResponse(409, errorBody('already_registered', 'Your face is already registered.'));
    await pump(tester);
    await agree(tester);
    await passGuide(tester);
    await settle(tester);
    expect(find.byKey(const Key('face.refused')), findsNothing);
    expect(find.text('Face registered'), findsOneWidget);
    expect(container.read(sessionProvider).needsFaceRegistration, isFalse);
    expect(done, 0, reason: 'the success screen stays until Continue');
    await tester.tap(find.byKey(const Key('face.continue')));
    expect(done, 1);
  });

  final offStatus = <(String, ResponseBody Function())>[
    ('/status says off', () => jsonResponse(200, statusBody(registered: false, required: false))),
    ('/status unreachable', () => throw DioException.connectionError(requestOptions: RequestOptions(), reason: 'down')),
  ];
  for (final (name, answer) in offStatus) {
    testWidgets('409 face_check_off, $name: /status, then on to Home with no error', (tester) async {
      registerAnswer = () => jsonResponse(409, errorBody('face_check_off', 'Face check is off.'));
      await pump(tester);
      await settle(tester);
      statusAnswer = answer;
      await agree(tester);
      await passGuide(tester);
      await settle(tester);
      expect(find.byKey(const Key('face.refused')), findsNothing);
      expect(find.text('Face check is off.'), findsNothing);
      expect(statusCalls(), 2, reason: 'on opening, and after the answer');
      expect(container.read(sessionProvider).needsFaceRegistration, isFalse);
      expect(done, 1);
    });
  }

  testWidgets('409 face_check_off, but /status asks for a face again: the flow starts over, no error', (tester) async {
    registerAnswer = () => jsonResponse(409, errorBody('face_check_off', 'Face check is off.'));
    await pump(tester);
    await agree(tester);
    await passGuide(tester);
    await settle(tester);
    expect(find.byKey(const Key('face.refused')), findsNothing);
    expect(find.byKey(const Key('face.agree')), findsOneWidget);
    expect(container.read(sessionProvider).needsFaceRegistration, isTrue);
    expect(done, 0);
  });

  final noLongerNeeded = <(String, Map<String, Object?>)>[
    ('the face is registered (a reply was lost)', statusBody(registered: true)),
    ('face check is off, or the employee exempt', statusBody(registered: false, required: false)),
  ];
  for (final (name, body) in noLongerNeeded) {
    testWidgets('opening: /status says $name → on to Home, no camera', (tester) async {
      statusAnswer = () => jsonResponse(200, body);
      await pump(tester);
      await settle(tester);
      expect(statusCalls(), 1);
      expect(container.read(sessionProvider).needsFaceRegistration, isFalse);
      expect(done, 1);
      expect(cameras, isEmpty);
    });
  }

  testWidgets('opening: /status still asks for a face → the consent stays', (tester) async {
    await pump(tester);
    await settle(tester);
    expect(statusCalls(), 1);
    expect(done, 0);
    expect(find.byKey(const Key('face.agree')), findsOneWidget);
  });

  testWidgets('opening: /status unreachable → the consent stays, no error', (tester) async {
    statusAnswer = () => throw DioException.connectionError(requestOptions: RequestOptions(), reason: 'down');
    await pump(tester);
    await settle(tester);
    expect(statusCalls(), 1);
    expect(done, 0);
    expect(find.byKey(const Key('face.agree')), findsOneWidget);
    expect(find.byKey(const Key('face.refused')), findsNothing);
    expect(container.read(sessionProvider).needsFaceRegistration, isTrue);
  });

  testWidgets('back in the app on this screen: /status again; registered meanwhile → on to Home', (tester) async {
    await pump(tester);
    await settle(tester);
    expect(done, 0);
    statusAnswer = () => jsonResponse(200, statusBody(registered: true));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(statusCalls(), 2);
    expect(done, 1);
  });

  testWidgets('Cancel on the camera: back to the consent screen, camera closed', (tester) async {
    await pump(tester);
    await agree(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('face.agree')), findsOneWidget);
    expect(camera().closes, greaterThanOrEqualTo(1));
  });

  testWidgets('Arabic: consent, guide and success fit at 390 × 844', (tester) async {
    await pump(tester, locale: const Locale('ar'));
    expect(find.text('التحقق من الوجه'), findsOneWidget);
    expect(find.text('موافق'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await agree(tester);
    expect(find.text('انظر إلى الكاميرا مباشرة'), findsOneWidget);
    await passGuide(tester);
    await settle(tester);
    expect(find.text('تم تسجيل الوجه'), findsOneWidget);
    expect(find.text('متابعة'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
