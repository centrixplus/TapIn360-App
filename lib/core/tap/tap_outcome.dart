import '../api/error_codes.dart';

/// What the Home screen shows after a card read (spec §6.2, §8).
sealed class TapOutcome {
  const TapOutcome();
}

/// Debounced or arrived while another tap was in progress: no feedback.
final class TapIgnored extends TapOutcome {
  const TapIgnored();
}

/// Manual mode: Check In / Check Out not pressed yet. Nothing recorded.
final class TapNeedsAction extends TapOutcome {
  const TapNeedsAction();
}

/// Photo required and the employee pressed Cancel on the camera: the tap is
/// discarded (nothing recorded or sent).
final class TapCancelled extends TapOutcome {
  const TapCancelled();
}

/// No GPS fix within 10 s. Nothing recorded or sent.
final class TapNoGps extends TapOutcome {
  const TapNoGps();
}

/// 200: the server recorded it.
final class TapSent extends TapOutcome {
  const TapSent({
    required this.result,
    required this.message,
    this.site,
    this.time,
    this.tappedAt,
    this.photoTaken = false,
    this.byButton = false,
    this.faceReview = false,
  });

  /// `check_in` / `check_out`.
  final String result;
  final String message;
  final String? site;

  /// Attendance time recorded by the server (UTC).
  final DateTime? time;

  /// When the card was read.
  final DateTime? tappedAt;
  final bool photoTaken;

  /// Check in / Check out button: no card was read.
  final bool byButton;

  /// Recorded, but the face did not match: saved for HR review (face check §3.4).
  final bool faceReview;
}

/// 4xx: refused; never retried.
final class TapRejected extends TapOutcome {
  const TapRejected({required this.code, required this.message, this.clientUuid, this.triesLeft});

  final String code;
  final String message;

  /// The refused tap (face check **Try again** sends it again).
  final String? clientUuid;

  /// `face_mismatch`: refusals left before the next mismatch is saved for HR review.
  final int? triesLeft;

  bool get isUnauthorized => code == ErrorCodes.invalidToken || code == 'http_401';

  /// `face_mismatch` (face check §4.2): the camera may open again for the same tap.
  bool get canRetryFace => code == ErrorCodes.faceMismatch && clientUuid != null;
}

/// No answer / 5xx: Waiting, sent automatically later.
final class TapSaved extends TapOutcome {
  const TapSaved({this.tappedAt, this.photoTaken = false, this.heldBy, this.byButton = false});

  final DateTime? tappedAt;
  final bool photoTaken;

  /// Check in / Check out button: no card was read.
  final bool byButton;

  /// Why the server could not take it now although it answered, e.g.
  /// `access_switched_off`; the tap still waits and is sent later.
  final String? heldBy;
}

/// Waiting because the queue is paused by a 401; the app asks for login.
/// Also: a tap that finished while logging out or switched off (not stored).
final class TapNeedsLogin extends TapOutcome {
  const TapNeedsLogin();
}
