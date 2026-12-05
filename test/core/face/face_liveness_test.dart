import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/face/face_liveness.dart';
import 'package:nfc_attendance/core/photo/face_quality.dart';

import '../../helpers/face_fixtures.dart';

void main() {
  group('BlinkDetector', () {
    test('open → closed → open is a blink', () {
      final blink = BlinkDetector();
      expect(blink.add(face(eyes: 0.95)), isFalse);
      expect(blink.add(face(eyes: 0.05)), isFalse);
      expect(blink.add(face(eyes: 0.9)), isTrue);
      expect(blink.blinked, isTrue);
    });

    test('closed eyes first (a picture with closed eyes) must open, close and open again', () {
      final blink = BlinkDetector();
      expect(blink.add(face(eyes: 0.1)), isFalse);
      expect(blink.add(face(eyes: 0.9)), isFalse, reason: 'first open: the blink has not started');
      expect(blink.add(face(eyes: 0.1)), isFalse);
      expect(blink.add(face(eyes: 0.9)), isTrue);
    });

    test('open at a mean ≥ 0.6, closed at ≤ 0.3; a squint in between counts as neither', () {
      final blink = BlinkDetector();
      blink.add(face(eyes: 0.6));
      blink.add(face(eyes: 0.45));
      expect(blink.add(face(eyes: 0.6)), isFalse, reason: 'never closed');
      blink.add(face(eyes: 0.3));
      expect(blink.add(face(eyes: 0.59)), isFalse, reason: 'not open enough yet');
      expect(blink.add(face(eyes: 0.6)), isTrue);
    });

    test('a wink (one eye closed) is not a blink', () {
      final blink = BlinkDetector();
      blink.add(face(eyes: 0.95));
      blink.add(face(leftEye: 0.02, rightEye: 0.97));
      expect(blink.add(face(eyes: 0.95)), isFalse);
    });

    test('frames without both eye probabilities are skipped', () {
      final blink = BlinkDetector();
      blink.add(face(eyes: 0.95));
      blink.add(face());
      blink.add(face(eyes: 0.05));
      blink.add(face(leftEye: 0.9));
      expect(blink.add(face(eyes: 0.95)), isTrue);
    });

    test('reset starts over', () {
      final blink = BlinkDetector()
        ..add(face(eyes: 0.95))
        ..add(face(eyes: 0.05))
        ..reset();
      expect(blink.add(face(eyes: 0.95)), isFalse);
      expect(blink.blinked, isFalse);
    });
  });

  group('HeadTurnDetector', () {
    test('a turn past 25° to one side, then past 25° to the other side', () {
      final turns = HeadTurnDetector();
      expect(turns.add(10), isFalse);
      expect(turns.add(24.9), isFalse);
      expect(turns.add(25), isTrue);
      expect(turns.firstTurnDone, isTrue);
      expect(turns.add(40), isFalse, reason: 'the same side again');
      expect(turns.add(-24.9), isFalse);
      expect(turns.add(-25), isTrue);
      expect(turns.done, isTrue);
    });

    test('either side may come first (front cameras mirror differently)', () {
      final turns = HeadTurnDetector();
      expect(turns.add(-30), isTrue);
      expect(turns.add(30), isTrue);
      expect(turns.done, isTrue);
    });

    test('no yaw measured: skipped', () {
      final turns = HeadTurnDetector();
      expect(turns.add(null), isFalse);
      expect(turns.firstTurnDone, isFalse);
    });
  });

  group('RegistrationGuide', () {
    GuideEvent frame(RegistrationGuide guide, [FaceInfo? one]) =>
        guide.onFrame(one == null ? const [] : [one], photoSize);

    /// Photo 1 taken: the guide waits for the blink.
    RegistrationGuide atBlink() {
      final guide = RegistrationGuide();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.9));
      return guide..photoTaken();
    }

    /// Both photos taken: the guide waits for the head turns.
    RegistrationGuide atTurns() {
      final guide = atBlink();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      frame(guide, face(eyes: 0.9));
      return guide..photoTaken();
    }

    test('look straight → photo 1 → blink → photo 2 → one side → the other → done', () {
      final guide = RegistrationGuide();
      expect((guide.step, guide.stepNumber), (GuideStep.lookStraight, 1));
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture, reason: 'two steady good frames');
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none, reason: 'waiting for the photo');
      guide.photoTaken();
      expect((guide.step, guide.stepNumber), (GuideStep.blink, 2));
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.05)), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture, reason: 'eyes open again, face straight');
      guide.photoTaken();
      expect((guide.step, guide.stepNumber), (GuideStep.turnOneSide, 3));
      expect(frame(guide, face(yaw: 12)), GuideEvent.none);
      expect(frame(guide, face(yaw: 31)), GuideEvent.advanced);
      expect((guide.step, guide.stepNumber), (GuideStep.turnOtherSide, 4));
      expect(frame(guide, face(yaw: 0)), GuideEvent.none);
      expect(frame(guide, face(yaw: -28)), GuideEvent.advanced);
      expect((guide.step, guide.stepNumber), (GuideStep.done, 4));
      expect(frame(guide, face()), GuideEvent.none);
    });

    test('look straight waits for a good face two frames in a row', () {
      final guide = RegistrationGuide();
      expect(frame(guide, face(yaw: 30)), GuideEvent.none, reason: 'turned');
      expect(frame(guide, face()), GuideEvent.none);
      expect(frame(guide, farFaceScan.faces.single), GuideEvent.none, reason: 'too far: steadiness lost');
      expect(frame(guide, face()), GuideEvent.none);
      expect(frame(guide, face()), GuideEvent.capture);
    });

    test('after the blink, photo 2 waits for a straight face', () {
      final guide = atBlink();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      expect(frame(guide, face(eyes: 0.9, yaw: 30)), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture);
    });

    test('one frame without a face is tolerated', () {
      final guide = atBlink();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      expect(frame(guide), GuideEvent.none);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture, reason: 'the blink survived one missed frame');
    });

    test('two frames without a face restart the step: the blink starts over', () {
      final guide = atBlink();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      expect(frame(guide), GuideEvent.none);
      expect(frame(guide), GuideEvent.restarted);
      expect(guide.step, GuideStep.blink);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none, reason: 'open again, but the blink restarted');
      frame(guide, face(eyes: 0.05));
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture);
    });

    test('two faces count as a lost face', () {
      final guide = RegistrationGuide();
      frame(guide, face());
      expect(guide.onFrame(twoFacesScan.faces, photoSize), GuideEvent.none);
      expect(guide.onFrame(twoFacesScan.faces, photoSize), GuideEvent.restarted);
      expect(frame(guide, face()), GuideEvent.none, reason: 'steady again from zero');
      expect(frame(guide, face()), GuideEvent.capture);
    });

    test('a lost face during the second turn keeps the first turn', () {
      final guide = atTurns();
      expect(frame(guide, face(yaw: 30)), GuideEvent.advanced);
      frame(guide);
      expect(frame(guide), GuideEvent.restarted);
      expect(guide.step, GuideStep.turnOtherSide);
      expect(frame(guide, face(yaw: -30)), GuideEvent.advanced);
      expect(guide.step, GuideStep.done);
    });

    test('a refused photo restarts its step', () {
      final guide = RegistrationGuide();
      frame(guide, face());
      expect(frame(guide, face()), GuideEvent.capture);
      guide.photoRefused();
      expect(guide.step, GuideStep.lookStraight);
      expect(frame(guide, face()), GuideEvent.none, reason: 'steady again from zero');
      expect(frame(guide, face()), GuideEvent.capture);
      guide.photoTaken();
      frame(guide, face(eyes: 0.9));
      frame(guide, face(eyes: 0.05));
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.capture);
      guide.photoRefused();
      expect(guide.step, GuideStep.blink);
      expect(frame(guide, face(eyes: 0.9)), GuideEvent.none, reason: 'a new blink is needed');
    });

    test('a still picture never passes the blink step', () {
      final guide = atBlink();
      for (var i = 0; i < 50; i++) {
        expect(frame(guide, face(eyes: 0.9)), GuideEvent.none);
      }
      expect(guide.step, GuideStep.blink);
    });
  });
}
