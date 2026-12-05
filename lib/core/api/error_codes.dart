/// Error codes of API contract v1 (spec §5.3).
abstract final class ErrorCodes {
  static const badRequest = 'bad_request';
  static const invalidCredentials = 'invalid_credentials';
  static const invalidToken = 'invalid_token';

  /// Login or punch from a phone that is not the employee's approved phone (§14).
  static const deviceNotAllowed = 'device_not_allowed';

  /// The company's TapIn360 subscription is not active (TapIn360 spec §7). Final.
  static const subscriptionInactive = 'subscription_inactive';

  /// `403`: TapIn360 switched this employee's seat off (tapin_tenant `nfc_api.py`):
  /// on `/login` with the right PIN and on `/status`, `/punch`, `/logout` with the
  /// old token (revoked at that moment). Not final for queued taps: they wait.
  static const accessSwitchedOff = 'access_switched_off';
  static const locked = 'locked';
  static const unknownCard = 'unknown_card';
  static const locationRequired = 'location_required';
  static const mockLocation = 'mock_location';
  static const outOfRange = 'out_of_range';
  static const tooOld = 'too_old';
  static const invalidTime = 'invalid_time';
  static const olderThanLast = 'older_than_last';
  static const tooSoon = 'too_soon';
  static const alreadyCheckedIn = 'already_checked_in';
  static const notCheckedIn = 'not_checked_in';

  /// The server's own attendance rules refuse the record. Final.
  static const cannotRecord = 'cannot_record';

  /// Photo required by the company and missing (§15).
  static const photoRequired = 'photo_required';

  /// Not a decodable JPEG/PNG, or over 1 MB (§15).
  static const invalidPhoto = 'invalid_photo';

  /// Button check-in by an employee whose method is the card (check-in methods §4.2). Final.
  static const cardRequired = 'card_required';

  /// Card or GPS, and the company has no site with a map point (check-in methods §4.2). Final.
  static const noSites = 'no_sites';

  /// Face check applies and the punch has no `face` object: an app without face check
  /// (face check §3.4). Final.
  static const updateApp = 'update_app';

  /// Face check applies and the employee has no face registered yet: the app opens the
  /// registration flow (face check §4.2). Final for this tap.
  static const faceRegistrationRequired = 'face_registration_required';

  /// Online, the face did not match (or none was found); `tries_left` in the error. The server did
  /// not keep the `client_uuid`, so the same tap may be sent again with a new photo.
  static const faceMismatch = 'face_mismatch';

  // `POST /face/register` refusals (face check §3.6).
  static const alreadyRegistered = 'already_registered';
  static const faceCheckOff = 'face_check_off';
  static const consentRequired = 'consent_required';
  static const noFace = 'no_face';
  static const twoFaces = 'two_faces';
  static const facePhotosDiffer = 'face_photos_differ';

  static const all = {
    badRequest,
    invalidCredentials,
    invalidToken,
    deviceNotAllowed,
    subscriptionInactive,
    accessSwitchedOff,
    locked,
    unknownCard,
    locationRequired,
    mockLocation,
    outOfRange,
    tooOld,
    invalidTime,
    olderThanLast,
    tooSoon,
    alreadyCheckedIn,
    notCheckedIn,
    cannotRecord,
    photoRequired,
    invalidPhoto,
    cardRequired,
    noSites,
    updateApp,
    faceRegistrationRequired,
    faceMismatch,
    alreadyRegistered,
    faceCheckOff,
    consentRequired,
    noFace,
    twoFaces,
    facePhotosDiffer,
  };

  // App-side codes stored on rejected taps (never sent by a server).

  /// Waiting tap of another employee, closed when someone else logged in.
  static const discarded = 'discarded';

  /// The server kept answering with an error for this tap (see PunchQueue).
  static const undeliverable = 'undeliverable';
}
