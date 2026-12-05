import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/photo/camera_session.dart';
import 'package:nfc_attendance/core/photo/face_finder.dart';
import 'package:nfc_attendance/core/photo/punch_photo.dart';
import 'package:nfc_attendance/features/face/face_guide_camera.dart';

import '../../helpers/face_fixtures.dart';
import '../../helpers/localized.dart';
import '../../helpers/photo_fakes.dart';

void main() {
  late FakeCamera camera;
  late FakeFaceFinder faces;
  List<PunchPhoto>? photos;
  late int cancels;

  Future<void> open(
    WidgetTester tester, {
    List<FaceScan>? scans,
    FakeCamera? withCamera,
    Locale locale = const Locale('en'),
  }) async {
    camera = withCamera ?? FakeCamera();
    faces = FakeFaceFinder(scans ?? [goodScan]);
    photos = null;
    cancels = 0;
    await pumpLocalized(
      tester,
      FaceGuideCamera(
        camera: camera,
        faceFinder: faces,
        encode: fakeEncode,
        onPhotos: (taken) => photos = taken,
        onCancel: () => cancels++,
      ),
      locale: locale,
      settle: false,
    );
    await tester.pump();
    await tester.pump();
  }

  /// One live frame the finder judges as [scan]; the pumps let the guide (and a photo it asks
  /// for) finish.
  Future<void> frame(WidgetTester tester, FaceScan scan) async {
    faces.frameScan = scan;
    camera.sendFrame();
    await tester.pump();
    await tester.pump();
  }

  FaceScan look({double eyes = 0.95, double yaw = 0}) => scanOf([face(eyes: eyes, yaw: yaw)]);
  String instruction(WidgetTester tester) => tester.widget<Text>(find.byKey(const Key('face.instruction'))).data!;

  testWidgets('look straight → photo 1 → blink → photo 2 → one side → the other side, with progress', (tester) async {
    await open(tester);
    expect(camera.opens, 1);
    expect(camera.streaming, isTrue);
    expect(find.text('Register your face'), findsOneWidget);
    expect(instruction(tester), 'Look straight');
    expect(find.text('Step 1 of 4'), findsOneWidget);

    await frame(tester, look());
    expect(camera.captures, 0, reason: 'one good frame is not steady yet');
    await frame(tester, look());
    expect(camera.captures, 1);
    expect(instruction(tester), 'Blink');
    expect(find.text('Step 2 of 4'), findsOneWidget);
    expect(camera.streaming, isTrue, reason: 'frames run again after the photo');

    await frame(tester, look());
    await frame(tester, look(eyes: 0.05));
    expect(camera.captures, 1, reason: 'eyes still closed');
    await frame(tester, look());
    expect(camera.captures, 2);
    expect(instruction(tester), 'Turn your head to one side');
    expect(find.text('Step 3 of 4'), findsOneWidget);

    await frame(tester, look(yaw: 31));
    expect(find.byKey(const Key('face.hint')), findsNothing, reason: 'no "Face the camera" while turning');
    expect(instruction(tester), 'Now turn your head to the other side');
    expect(find.text('Step 4 of 4'), findsOneWidget);
    expect(photos, isNull);

    await frame(tester, look(yaw: -31));
    expect(photos, hasLength(2));
    expect(photos!.map((p) => p.jpeg), everyElement([0xFF, 0xD8, 9, 9, 0xFF, 0xD9]), reason: 'processed like check-in photos');
    expect(camera.streaming, isFalse);
    expect(camera.discarded, ['/tmp/shot1.jpg', '/tmp/shot2.jpg']);
  });

  testWidgets('looking straight: the chip says what to fix; no photo until the face is good', (tester) async {
    await open(tester);
    await frame(tester, farFaceScan);
    expect(find.text('Move closer'), findsOneWidget);
    await frame(tester, farFaceScan);
    expect(camera.captures, 0);
    await frame(tester, look());
    expect(find.byKey(const Key('face.hint')), findsNothing);
    await frame(tester, look());
    expect(camera.captures, 1);
  });

  testWidgets('a lost face (two frames) restarts the current step: the blink starts over', (tester) async {
    await open(tester);
    await frame(tester, look());
    await frame(tester, look());
    await frame(tester, look());
    await frame(tester, look(eyes: 0.05));
    await frame(tester, noFaceScan);
    await frame(tester, noFaceScan);
    expect(find.text('No face found'), findsOneWidget);
    expect(instruction(tester), 'Blink', reason: 'the same step again');
    await frame(tester, look());
    expect(camera.captures, 1, reason: 'eyes open again, but the blink started over');
    await frame(tester, look(eyes: 0.05));
    await frame(tester, look());
    expect(camera.captures, 2);
  });

  testWidgets('a photo that fails the photo rule: the reason, and the step starts again', (tester) async {
    await open(tester, scans: [farFaceScan, goodScan]);
    await frame(tester, look());
    await frame(tester, look());
    expect(camera.captures, 1);
    expect(find.text('Move closer'), findsOneWidget);
    expect(instruction(tester), 'Look straight');
    expect(camera.streaming, isTrue);
    await frame(tester, look());
    expect(camera.captures, 1, reason: 'steady again from zero');
    await frame(tester, look());
    expect(camera.captures, 2);
    expect(instruction(tester), 'Blink');
  });

  testWidgets('Cancel → onCancel', (tester) async {
    await open(tester);
    await tester.tap(find.text('Cancel'));
    expect(cancels, 1);
  });

  testWidgets('a camera without live frames: no guide, says why', (tester) async {
    await open(tester, withCamera: FakeCamera()..canStream = false);
    expect(find.text("This phone's camera can't run the face check. Ask HR about face check."), findsOneWidget);
    expect(camera.captures, 0);
  });

  testWidgets('camera permission refused: explained', (tester) async {
    await open(
      tester,
      withCamera: FakeCamera(openError: const CameraUnavailable(CameraProblem.permissionDenied, 'denied')),
    );
    expect(find.text('Camera access is needed for the attendance photo. Allow it in Settings.'), findsOneWidget);
  });

  testWidgets('Arabic, right-to-left: instruction and progress fit', (tester) async {
    await open(tester, locale: const Locale('ar'));
    expect(Directionality.of(tester.element(find.byType(FaceGuideCamera))), TextDirection.rtl);
    expect(instruction(tester), 'انظر إلى الكاميرا مباشرة');
    expect(find.text('الخطوة 1 من 4'), findsOneWidget);
    await frame(tester, look());
    await frame(tester, look());
    expect(instruction(tester), 'ارمش بعينيك');
    expect(tester.takeException(), isNull);
    await frame(tester, look());
    await frame(tester, look(eyes: 0.05));
    await frame(tester, look());
    expect(instruction(tester), 'أدِر رأسك إلى أحد الجانبين');
    expect(tester.takeException(), isNull);
    await frame(tester, look(yaw: -31));
    expect(instruction(tester), 'أدِر رأسك الآن إلى الجانب الآخر');
    expect(tester.takeException(), isNull);
  });

  testWidgets('the first turn may go either way: the second instruction asks for the other side', (tester) async {
    await open(tester);
    for (final scan in [look(), look(), look(), look(eyes: 0.05), look()]) {
      await frame(tester, scan);
    }
    expect(instruction(tester), 'Turn your head to one side');
    await frame(tester, look(yaw: -31));
    expect(instruction(tester), 'Now turn your head to the other side');
    await frame(tester, look(yaw: -31));
    expect(photos, isNull, reason: 'the same side again is not the other side');
    await frame(tester, look(yaw: 31));
    expect(photos, hasLength(2));
  });
}
