import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/app/tokens.dart';
import 'package:nfc_attendance/core/photo/camera_session.dart';
import 'package:nfc_attendance/core/photo/face_finder.dart';
import 'package:nfc_attendance/core/photo/face_quality.dart';
import 'package:nfc_attendance/core/photo/punch_photo.dart';
import 'package:nfc_attendance/features/photo/photo_capture_screen.dart';

import '../../helpers/face_fixtures.dart';
import '../../helpers/localized.dart';
import '../../helpers/photo_fakes.dart';

void main() {
  late FakeCamera camera;
  late FakeFaceFinder faces;
  PunchPhoto? result;
  late bool popped;

  Future<void> open(
    WidgetTester tester, {
    List<FaceScan>? scans,
    Locale locale = const Locale('en'),
    bool canStream = true,
    bool waitForBlink = false,
    bool faceRule = true,
  }) async {
    camera = FakeCamera()..canStream = canStream;
    faces = FakeFaceFinder(scans ?? [goodScan]);
    result = null;
    popped = false;
    await pumpLocalized(
      tester,
      Builder(
        builder: (context) => Center(
          child: ElevatedButton(
            onPressed: () async {
              result = await Navigator.of(context).push<PunchPhoto?>(
                MaterialPageRoute(
                  builder: (_) => PhotoCaptureScreen(
                    camera: camera,
                    faceFinder: faces,
                    encode: fakeEncode,
                    waitForBlink: waitForBlink,
                    faceRule: faceRule,
                  ),
                ),
              );
              popped = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
      locale: locale,
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400)); // route transition
  }

  testWidgets('3 s countdown then automatic capture; one face → returns the photo', (tester) async {
    await open(tester);
    expect(camera.opens, 1);
    expect(find.byKey(const Key('fake.preview')), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('2'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('1'), findsOneWidget);
    expect(camera.captures, 0);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(camera.captures, 1);
    expect(popped, isTrue);
    expect(result!.faces, 1);
    expect(camera.discarded, ['/tmp/shot1.jpg'], reason: 'the raw camera file is deleted');
    expect(camera.closes, greaterThanOrEqualTo(1));
    expect(faces.closed, isTrue);
  });

  testWidgets('the shutter button captures at once', (tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('photo.shutter')));
    await tester.pumpAndSettle();
    expect(camera.captures, 1);
    expect(result, isNotNull);
  });

  testWidgets('no face → "No face found"; retry with one face succeeds', (tester) async {
    await open(tester, scans: [noFaceScan, goodScan]);
    await tester.tap(find.byKey(const Key('photo.shutter')));
    await tester.pump();
    await tester.pump();
    expect(find.text('No face found'), findsOneWidget);
    expect(popped, isFalse);
    await tester.pump(const Duration(seconds: 10));
    expect(camera.captures, 1, reason: 'no automatic recapture after a failed check');

    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(find.text('3'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(camera.captures, 2);
    expect(result, isNotNull);
  });

  testWidgets('two faces → "Only one face, please"', (tester) async {
    await open(tester, scans: [twoFacesScan]);
    await tester.tap(find.byKey(const Key('photo.shutter')));
    await tester.pump();
    await tester.pump();
    expect(find.text('Only one face, please'), findsOneWidget);
    expect(popped, isFalse);
  });

  final rejections = {
    'half face at the edge': (halfFaceScan, 'Show your whole face in the frame'),
    'far face': (farFaceScan, 'Move closer'),
    'turned head': (turnedFaceScan, 'Face the camera'),
  };
  for (final MapEntry(key: name, value: (scan, message)) in rejections.entries) {
    testWidgets('$name → "$message", no photo, Try again retakes', (tester) async {
      await open(tester, scans: [scan, goodScan]);
      await tester.pump(const Duration(seconds: 3)); // automatic capture
      await tester.pump();
      await tester.pump();
      expect(camera.captures, 1);
      expect(find.text(message), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(popped, isFalse, reason: 'a rejected photo must not continue the tap');

      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(camera.captures, 2);
      expect(result, isNotNull);
    });
  }

  testWidgets('half face → Arabic reason in Arabic', (tester) async {
    await open(tester, scans: [halfFaceScan], locale: const Locale('ar'));
    await tester.tap(find.byKey(const Key('photo.shutter')));
    await tester.pump();
    await tester.pump();
    expect(find.text('أظهر وجهك كاملًا داخل الإطار'), findsOneWidget);
    expect(popped, isFalse);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('إلغاء'));
    await tester.pumpAndSettle();
  });

  /// One live preview frame that the finder judges as [scan]; the second
  /// pump draws the setState made when the scan completes.
  Future<void> liveFrame(WidgetTester tester, FaceScan scan) async {
    faces.frameScan = scan;
    camera.sendFrame();
    await tester.pump();
    await tester.pump();
  }

  Color guideColor(WidgetTester tester) {
    final guide = tester.widget<AnimatedContainer>(find.byKey(const Key('photo.face_guide')));
    return ((guide.decoration! as ShapeDecoration).shape as OvalBorder).side.color;
  }

  testWidgets('live guidance: the chip says what to fix, the oval turns green for a good face', (tester) async {
    await open(tester);
    expect(camera.streaming, isTrue, reason: 'preview frames stream during the countdown');
    expect(find.text('One face in view'), findsOneWidget, reason: 'instruction until a frame is checked');
    expect(guideColor(tester), TapInColors.surfaceRaised);

    await liveFrame(tester, halfFaceScan);
    expect(find.text('Show your whole face in the frame'), findsOneWidget);
    expect(find.byKey(const Key('photo.live_hint')), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 300));
    await liveFrame(tester, farFaceScan);
    expect(find.text('Move closer'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 300));
    await liveFrame(tester, turnedFaceScan);
    expect(find.text('Face the camera'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 300));
    await liveFrame(tester, goodScan);
    expect(find.text('Hold still'), findsOneWidget);
    expect(find.byKey(const Key('photo.live_ok')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 250)); // oval colour animation
    expect(guideColor(tester), TapInColors.success);
    expect(popped, isFalse, reason: 'guidance never takes the photo by itself');

    await tester.pump(const Duration(seconds: 3)); // countdown ends
    await tester.pumpAndSettle();
    expect(camera.streaming, isFalse, reason: 'frames stop before the photo is taken');
    expect(camera.frameStops, 1);
    expect(result, isNotNull);
  });

  testWidgets('live guidance is advisory: a good preview does not pass a bad photo', (tester) async {
    await open(tester, scans: [halfFaceScan]);
    await liveFrame(tester, goodScan);
    expect(find.text('Hold still'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    await tester.pump();
    expect(find.text('Show your whole face in the frame'), findsOneWidget);
    expect(popped, isFalse);
    expect(guideColor(tester), TapInColors.surfaceRaised, reason: 'no green oval after a failed check');
  });

  testWidgets('live frames are throttled: one check at a time, then a 300 ms pause', (tester) async {
    await open(tester);
    faces.frameScan = goodScan;
    camera
      ..sendFrame()
      ..sendFrame();
    await tester.pump();
    camera.sendFrame();
    expect(faces.frameCalls, 1);
    await tester.pump(const Duration(milliseconds: 300));
    camera.sendFrame();
    await tester.pump();
    expect(faces.frameCalls, 2);
  });

  testWidgets('a failing frame check leaves the instruction; frames restart after Try again', (tester) async {
    await open(tester, scans: [noFaceScan, goodScan]);
    camera.sendFrame(); // frameScan not scripted → throws
    await tester.pump();
    expect(find.text('One face in view'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const Key('photo.shutter')));
    await tester.pump();
    await tester.pump();
    expect(camera.streaming, isFalse);
    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(camera.streaming, isTrue);
    expect(camera.frameStarts, 2);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
  });

  testWidgets('a camera without frame streaming still takes and checks the photo', (tester) async {
    await open(tester, canStream: false);
    expect(find.text('One face in view'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(faces.frameCalls, 0);
  });

  testWidgets('Cancel returns no photo and stops the countdown', (tester) async {
    await open(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(popped, isTrue);
    expect(result, isNull);
    await tester.pump(const Duration(seconds: 5));
    expect(camera.captures, 0);
  });

  testWidgets('camera permission denied → explanation, Cancel still works', (tester) async {
    camera = FakeCamera(openError: const CameraUnavailable(CameraProblem.permissionDenied, 'denied'));
    faces = FakeFaceFinder([goodScan]);
    popped = false;
    await pumpLocalized(
      tester,
      Builder(
        builder: (context) => ElevatedButton(
          onPressed: () async {
            result = await Navigator.of(context).push<PunchPhoto?>(
              MaterialPageRoute(
                builder: (_) => PhotoCaptureScreen(camera: camera, faceFinder: faces, encode: fakeEncode),
              ),
            );
            popped = true;
          },
          child: const Text('open'),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(
      find.text('Camera access is needed for the attendance photo. Allow it in Settings.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(popped, isTrue);
    expect(result, isNull);
  });

  testWidgets('renders in Arabic, right-to-left', (tester) async {
    await open(tester, locale: const Locale('ar'));
    expect(Directionality.of(tester.element(find.byType(PhotoCaptureScreen))), TextDirection.rtl);
    expect(find.text('إلغاء'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('إلغاء'));
    await tester.pumpAndSettle();
  });

  group('exempt from face check: no face rule (a face covering)', () {
    final covered = scanOf([
      face(
        without: {
          FaceLandmarkKind.noseBase,
          FaceLandmarkKind.leftMouth,
          FaceLandmarkKind.rightMouth,
          FaceLandmarkKind.bottomMouth,
        },
      ),
    ]);

    testWidgets('no face: the 3 s countdown takes the photo all the same; faces 0', (tester) async {
      await open(tester, scans: [noFaceScan], faceRule: false);
      expect(find.text('3'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(camera.captures, 1);
      expect(popped, isTrue);
      expect(result!.faces, 0);
      expect(result!.blinked, isFalse);
    });

    testWidgets('a covered face: no "whole face" hint; the shutter takes it; faces 1', (tester) async {
      await open(tester, scans: [covered], faceRule: false);
      await liveFrame(tester, covered);
      expect(find.text('Show your whole face in the frame'), findsNothing);
      expect(faces.frameCalls, 0, reason: 'no live face check');
      await tester.tap(find.byKey(const Key('photo.shutter')));
      await tester.pumpAndSettle();
      expect(camera.captures, 1);
      expect(result!.faces, 1);
    });

    testWidgets('not exempt: the same covered face is refused, as today', (tester) async {
      await open(tester, scans: [covered]);
      await tester.tap(find.byKey(const Key('photo.shutter')));
      await tester.pump();
      await tester.pump();
      expect(find.text('Show your whole face in the frame'), findsOneWidget);
      expect(popped, isFalse);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });
  });

  group('face check: one blink takes the photo (face check §4.2)', () {
    final eyesOpen = scanOf([face(eyes: 0.95)]);
    final eyesClosed = scanOf([face(eyes: 0.05)]);

    testWidgets('no countdown, "Blink to take the photo"; the blink takes it, marked blinked', (tester) async {
      await open(tester, waitForBlink: true);
      expect(find.text('Blink to take the photo'), findsOneWidget);
      expect(find.byKey(const Key('photo.blink_wait')), findsOneWidget);
      expect(find.text('3'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(camera.captures, 0, reason: 'no timer takes the photo');
      await liveFrame(tester, eyesOpen);
      await liveFrame(tester, eyesClosed);
      expect(camera.captures, 0);
      await liveFrame(tester, eyesOpen);
      await tester.pumpAndSettle();
      expect(camera.captures, 1);
      expect(popped, isTrue);
      expect(result!.blinked, isTrue);
    });

    testWidgets('after the blink the photo waits for a good face', (tester) async {
      await open(tester, waitForBlink: true);
      await liveFrame(tester, eyesOpen);
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, scanOf([face(eyes: 0.95, yaw: 30)]));
      expect(camera.captures, 0);
      expect(find.text('Face the camera'), findsOneWidget);
      await liveFrame(tester, eyesOpen);
      await tester.pumpAndSettle();
      expect(result!.blinked, isTrue);
    });

    testWidgets('a lost face (two frames) starts the blink over', (tester) async {
      await open(tester, waitForBlink: true);
      await liveFrame(tester, eyesOpen);
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, noFaceScan);
      await liveFrame(tester, noFaceScan);
      await liveFrame(tester, eyesOpen);
      expect(camera.captures, 0, reason: 'eyes open again, but the blink started over');
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, eyesOpen);
      await tester.pumpAndSettle();
      expect(result!.blinked, isTrue);
    });

    testWidgets('no blink for 10 s: the shutter unlocks and takes the photo without one', (tester) async {
      await open(tester, waitForBlink: true);
      await tester.tap(find.byKey(const Key('photo.shutter')));
      await tester.pump();
      expect(camera.captures, 0, reason: 'locked while waiting for a blink');
      await tester.pump(const Duration(seconds: 10));
      await tester.tap(find.byKey(const Key('photo.shutter')));
      await tester.pumpAndSettle();
      expect(camera.captures, 1);
      expect(result!.blinked, isFalse);
    });

    testWidgets('no blink for 10 s: the chip says the button now takes the photo', (tester) async {
      const unlocked = 'No blink seen. Press the button to take the photo.';
      await open(tester, waitForBlink: true);
      await liveFrame(tester, eyesOpen);
      expect(find.text('Blink to take the photo'), findsOneWidget);
      expect(find.text(unlocked), findsNothing);
      await tester.pump(const Duration(seconds: 10));
      expect(find.text(unlocked), findsOneWidget);
      expect(find.text('Blink to take the photo'), findsNothing);
      await liveFrame(tester, eyesOpen);
      expect(find.text(unlocked), findsOneWidget, reason: 'a good face keeps the unlocked hint');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });

    testWidgets('a camera without live frames counts down as before (no blink can be seen)', (tester) async {
      await open(tester, waitForBlink: true, canStream: false);
      expect(find.text('3'), findsOneWidget);
      expect(find.text('One face in view'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(result!.blinked, isFalse);
    });

    testWidgets('a refused photo: Try again waits for a new blink, not a countdown', (tester) async {
      await open(tester, waitForBlink: true, scans: [noFaceScan, goodScan]);
      await liveFrame(tester, eyesOpen);
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, eyesOpen);
      await tester.pump();
      expect(find.text('No face found'), findsOneWidget);
      expect(camera.captures, 1);
      await tester.tap(find.text('Try again'));
      await tester.pump();
      expect(find.text('Blink to take the photo'), findsOneWidget);
      expect(find.text('3'), findsNothing);
      await liveFrame(tester, eyesOpen);
      expect(camera.captures, 1, reason: 'the old blink does not count');
      await liveFrame(tester, eyesClosed);
      await liveFrame(tester, eyesOpen);
      await tester.pumpAndSettle();
      expect(camera.captures, 2);
      expect(result!.blinked, isTrue);
    });

    testWidgets('Arabic: the blink hint fits', (tester) async {
      await open(tester, waitForBlink: true, locale: const Locale('ar'));
      expect(find.text('ارمش لالتقاط الصورة'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 10));
      expect(find.text('لم نرَ رمشة. اضغط الزر لالتقاط الصورة.'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
    });

    testWidgets('without face check: the countdown as today, the photo not marked blinked', (tester) async {
      await open(tester);
      expect(find.text('3'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(result!.blinked, isFalse);
    });
  });
}
