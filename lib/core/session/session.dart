import 'package:flutter/foundation.dart';

import '../api/api_models.dart';
import '../directory/company.dart';

/// Who is logged in, against which server (spec §5, §6.1), plus the company
/// settings cached from `/login` and `/status`.
@immutable
class Session {
  const Session({
    required this.deviceId,
    this.serverUrl,
    this.token,
    this.employee,
    this.punchMode = PunchMode.auto,
    this.photoRequired = false,
    this.checkinMethod = CheckinMethod.card,
    this.sites = const [],
    this.faceCheck = FaceCheck.off,
    this.expired = false,
    this.faceDeclined = false,
    this.company,
    this.accessSwitchedOff = false,
    this.loggingOut = false,
  });

  /// App-install UUID sent as `device.id` on login.
  final String deviceId;
  final String? serverUrl;
  final String? token;
  final Employee? employee;
  final PunchMode punchMode;

  /// `settings.photo_required` (spec §15): open the camera on every tap.
  final bool photoRequired;

  /// `settings.checkin_method` / `settings.sites` (check-in methods §5.1).
  final CheckinMethod checkinMethod;
  final List<Site> sites;

  /// `settings.face_check` (face check §3.7).
  final FaceCheck faceCheck;

  /// The last session ended with a 401 (token revoked), not a logout.
  final bool expired;

  /// The last session ended with **Not now** on the face check consent screen: Login says
  /// "Ask HR about face check." (not kept across restarts).
  final bool faceDeclined;

  /// Company picked by code (TapIn360); null with a custom server URL.
  final Company? company;

  /// The server answered `403 access_switched_off` (TapIn360 switched the
  /// seat off): taps are blocked and the queue is paused until a `/status`
  /// succeeds again or the session ends.
  final bool accessSwitchedOff;

  /// Logout started: taps are refused while `POST /logout` runs, so none is
  /// stored and then discarded with the waiting taps.
  final bool loggingOut;

  bool get hasServer => serverUrl != null;
  bool get isLoggedIn => token != null && employee != null;

  /// Logged in and not switched off or logging out: a tap may be taken.
  bool get canTap => isLoggedIn && !accessSwitchedOff && !loggingOut;

  /// Face check is on for this employee and no face is registered: the router shows the
  /// registration flow instead of Home (face check §4.1). Not while switched off (Home explains
  /// that block) or logging out.
  bool get needsFaceRegistration =>
      isLoggedIn && !accessSwitchedOff && !loggingOut && faceCheck.needsRegistration;

  Session withServer(String url, {Company? company}) =>
      Session(deviceId: deviceId, serverUrl: url, company: company);

  /// Change company: back to the company screen.
  Session withoutServer() => Session(deviceId: deviceId);

  Session withLogin({
    required String token,
    required Employee employee,
    required PunchMode punchMode,
    required bool photoRequired,
    CheckinMethod checkinMethod = CheckinMethod.card,
    List<Site> sites = const [],
    FaceCheck faceCheck = FaceCheck.off,
  }) {
    return Session(
      deviceId: deviceId,
      serverUrl: serverUrl,
      token: token,
      employee: employee,
      punchMode: punchMode,
      photoRequired: photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      faceCheck: faceCheck,
      company: company,
    );
  }

  /// A successful `/status` (also lifts [accessSwitchedOff]).
  Session withStatus({
    required Employee employee,
    required PunchMode punchMode,
    required bool photoRequired,
    CheckinMethod checkinMethod = CheckinMethod.card,
    List<Site> sites = const [],
    FaceCheck faceCheck = FaceCheck.off,
  }) {
    return Session(
      deviceId: deviceId,
      serverUrl: serverUrl,
      token: token,
      employee: employee,
      punchMode: punchMode,
      photoRequired: photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      faceCheck: faceCheck,
      company: company,
      loggingOut: loggingOut,
    );
  }

  /// Face check changed without a `/status`: the face was registered, or a punch answered
  /// `face_registration_required` (face check §4). [photoRequired] when photos change with it.
  Session withFaceCheck(FaceCheck faceCheck, {bool? photoRequired}) =>
      _copy(faceCheck: faceCheck, photoRequired: photoRequired);

  Session switchedOff() => _copy(accessSwitchedOff: true);

  Session beginLogout() => _copy(loggingOut: true);

  /// A logged-out session has no face check; [faceDeclined]: ended by **Not now**.
  Session loggedOut({required bool expired, bool faceDeclined = false}) {
    return Session(
      deviceId: deviceId,
      serverUrl: serverUrl,
      punchMode: punchMode,
      photoRequired: photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      expired: expired,
      faceDeclined: faceDeclined,
      company: company,
    );
  }

  Session _copy({bool? accessSwitchedOff, bool? loggingOut, FaceCheck? faceCheck, bool? photoRequired}) {
    return Session(
      deviceId: deviceId,
      serverUrl: serverUrl,
      token: token,
      employee: employee,
      punchMode: punchMode,
      photoRequired: photoRequired ?? this.photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      faceCheck: faceCheck ?? this.faceCheck,
      expired: expired,
      faceDeclined: faceDeclined,
      company: company,
      accessSwitchedOff: accessSwitchedOff ?? this.accessSwitchedOff,
      loggingOut: loggingOut ?? this.loggingOut,
    );
  }
}
