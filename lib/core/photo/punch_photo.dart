import 'dart:convert';
import 'dart:typed_data';

import '../time/iso_time.dart';

/// `POST /punch` → `photo` (spec §15.1). Stored inside the queued punch, so an
/// offline resend carries the same photo.
class PunchPhoto {
  const PunchPhoto({
    required this.jpeg,
    required this.takenAt,
    required this.faces,
    this.mime = 'image/jpeg',
    this.blinked = false,
  });

  final Uint8List jpeg;
  final DateTime takenAt;

  /// Faces found on the phone (1 for an accepted photo; any number, 0 included, without the face
  /// rule).
  final int faces;
  final String mime;

  /// Face check: the camera waited for a blink before taking this photo. Sent as `face.blink`
  /// next to `photo`, not inside it (face check §4.2).
  final bool blinked;

  PunchPhoto withBlink() => PunchPhoto(jpeg: jpeg, takenAt: takenAt, faces: faces, mime: mime, blinked: true);

  Map<String, Object?> toJson() => {
    'mime': mime,
    'data': base64Encode(jpeg),
    'taken_at': localIso(takenAt),
    'faces': faces,
  };
}
