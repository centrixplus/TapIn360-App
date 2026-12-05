import 'dart:ui';

import '../photo/face_quality.dart';

// Live-face checks of face check (spec §2 D6, §4): a blink, and a head turn to each side, from
// the faces ML Kit finds in the live preview frames. Pure Dart (no ML Kit or camera types), like
// [evaluateFaces], so they are tested with made-up faces.

/// Mean eye-open probability (both eyes) at or above which the eyes count as open, and at or
/// below which they count as closed. The gap keeps a half-open squint from counting either way;
/// the mean of both eyes means a wink is not a blink.
const eyesOpenAt = 0.6;
const eyesClosedAt = 0.3;

/// Head yaw (degrees) that counts as a turn: past the 20° the photo rule still calls "facing the
/// camera" ([maxYawDegrees]), so a straight face is never a turn.
const turnDegrees = 25.0;

/// Frames in a row with no face (or two faces) after which the current step starts again. One
/// missed frame is common (motion blur during a blink or a turn); two are a lost face.
const lostFaceFrames = 2;

/// Good frames in a row before the "Look straight" photo is taken (the head has stopped moving).
const steadyFrames = 2;

/// The face the checks follow: the largest one (the photo rule already refuses a second face).
FaceInfo? mainFace(List<FaceInfo> faces) =>
    faces.isEmpty ? null : faces.reduce((a, b) => a.box.width >= b.box.width ? a : b);

enum _Eyes { waitingOpen, open, closed, blinked }

/// Eyes open → closed → open again. Starting from open means a picture of a face with closed
/// eyes never passes, and a still picture never blinks. Frames without both probabilities are
/// skipped.
class BlinkDetector {
  _Eyes _eyes = _Eyes.waitingOpen;

  bool get blinked => _eyes == _Eyes.blinked;

  /// Feeds one frame's face; true once the blink is complete (and from then on).
  bool add(FaceInfo face) {
    final left = face.leftEyeOpen;
    final right = face.rightEyeOpen;
    if (left == null || right == null || blinked) return blinked;
    final mean = (left + right) / 2;
    final open = mean >= eyesOpenAt;
    final closed = mean <= eyesClosedAt;
    _eyes = switch (_eyes) {
      _Eyes.waitingOpen when open => _Eyes.open,
      _Eyes.open when closed => _Eyes.closed,
      _Eyes.closed when open => _Eyes.blinked,
      final same => same,
    };
    return blinked;
  }

  void reset() => _eyes = _Eyes.waitingOpen;
}

/// One head turn past [turnDegrees] to either side, then one past it to the other side.
///
/// ML Kit's yaw sign depends on whether the camera mirrors its frames (the Android front camera
/// does not, the iPhone one does), so "left" cannot be told from "right" reliably: the first turn
/// may go either way and the second must go the other way. The instructions say so ("Turn your
/// head to one side", then "Now turn your head to the other side"), on both platforms.
class HeadTurnDetector {
  /// Sign of the first turn; 0 before it.
  int _side = 0;
  bool _done = false;

  bool get firstTurnDone => _side != 0;
  bool get done => _done;

  /// Feeds one frame's yaw (null: not measured, skipped). True when this frame completed a turn.
  bool add(double? yaw) {
    if (yaw == null || _done) return false;
    if (_side == 0) {
      if (yaw.abs() < turnDegrees) return false;
      _side = yaw > 0 ? 1 : -1;
      return true;
    }
    if (yaw * _side > -turnDegrees) return false;
    _done = true;
    return true;
  }
}

/// The four registration steps (face check §4.1), in order; [done] once all passed.
enum GuideStep { lookStraight, blink, turnOneSide, turnOtherSide, done }

/// What the registration camera does after a frame.
enum GuideEvent {
  /// Nothing new: keep sending frames.
  none,

  /// Take a photo now (after "Look straight", and after the blink); report back with
  /// [RegistrationGuide.photoTaken] or [RegistrationGuide.photoRefused].
  capture,

  /// The face was lost: the current step starts again.
  restarted,

  /// A head turn passed: on to the next step (or [GuideStep.done]).
  advanced,
}

/// "Look straight" → photo 1 → "Blink" → photo 2 → "Turn your head to one side" → "Now turn
/// your head to the other side" (face check §4.1), fed the faces of each live frame. A lost face ([lostFaceFrames]
/// frames in a row with no face or two faces) restarts the current step.
class RegistrationGuide {
  static const stepCount = 4;

  GuideStep _step = GuideStep.lookStraight;
  final _blink = BlinkDetector();
  final _turns = HeadTurnDetector();
  int _steady = 0;
  int _lost = 0;
  bool _waitingForPhoto = false;

  GuideStep get step => _step;

  /// 1 to [stepCount], for "Step n of 4".
  int get stepNumber => _step == GuideStep.done ? stepCount : _step.index + 1;

  /// One live frame: the faces found in it and the frame's upright size.
  GuideEvent onFrame(List<FaceInfo> faces, Size imageSize) {
    if (_step == GuideStep.done || _waitingForPhoto) return GuideEvent.none;
    final quality = evaluateFaces(faces, imageSize);
    if (quality == FaceQuality.noFace || quality == FaceQuality.tooManyFaces) {
      if (++_lost < lostFaceFrames) return GuideEvent.none;
      _restartStep();
      return GuideEvent.restarted;
    }
    _lost = 0;
    final face = mainFace(faces)!;
    switch (_step) {
      case GuideStep.lookStraight:
        _steady = quality == FaceQuality.ok ? _steady + 1 : 0;
        return _steady >= steadyFrames ? _capture() : GuideEvent.none;
      case GuideStep.blink:
        _blink.add(face);
        return _blink.blinked && quality == FaceQuality.ok ? _capture() : GuideEvent.none;
      case GuideStep.turnOneSide || GuideStep.turnOtherSide:
        if (!_turns.add(face.yaw)) return GuideEvent.none;
        _step = _turns.done ? GuideStep.done : GuideStep.turnOtherSide;
        return GuideEvent.advanced;
      case GuideStep.done:
        return GuideEvent.none;
    }
  }

  /// The photo asked for passed the photo rule: next step.
  void photoTaken() {
    _waitingForPhoto = false;
    _lost = 0;
    _step = _step == GuideStep.lookStraight ? GuideStep.blink : GuideStep.turnOneSide;
  }

  /// The photo asked for failed the photo rule (or could not be taken): its step starts again.
  void photoRefused() {
    _waitingForPhoto = false;
    _restartStep();
  }

  GuideEvent _capture() {
    _waitingForPhoto = true;
    return GuideEvent.capture;
  }

  /// A turn has nothing to restart: it passes the moment the yaw is past [turnDegrees].
  void _restartStep() {
    _lost = 0;
    _steady = 0;
    if (_step == GuideStep.blink) _blink.reset();
  }
}
