import '../api/api_models.dart';
import '../location/gps_fix.dart';
import '../photo/punch_photo.dart';
import '../time/iso_time.dart';

/// `POST /punch` body (spec §5.2). `offline` is false when the tap is sent at
/// tap time, true when it is queued behind older waiting taps; the queue also
/// flips it to true when a send gets no answer.
Map<String, Object?> buildPunchBody({
  required String clientUuid,

  /// null: a button check-in — the key is left out (check-in methods §4.2).
  required String? cardUid,
  required PunchAction action,
  required DateTime tappedAt,
  required GpsFix location,
  required String hardwareId,
  required String? localIp,
  PunchPhoto? photo,
  bool offline = false,
}) {
  return {
    'client_uuid': clientUuid,
    'card_uid': ?cardUid,
    'action': action.wire,
    'tapped_at': localIso(tappedAt),
    'offline': offline,
    'location': location.toJson(),
    // Spec §14.1; stored with the queued tap so resends keep the tap-time IP.
    'device': {'hardware_id': hardwareId, 'local_ip': localIp},
    // Spec §15.1; kept in the queued punch so offline resends carry it.
    'photo': ?photo?.toJson(),
    // Face check §4.2: on every punch, so the server can tell this app from one without face
    // check; `blink` only when the camera waited for a blink before the photo.
    'face': {'blink': photo?.blinked ?? false},
  };
}
