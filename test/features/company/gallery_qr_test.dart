import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/features/company/gallery_qr.dart';

Future<GalleryQrResult> _read({
  String? path = '/tmp/qr.png',
  List<String> texts = const [],
  Object? pickError,
  Object? readError,
}) {
  return readCompanyQrFromGallery(
    pickImagePath: () async {
      if (pickError != null) throw pickError;
      return path;
    },
    readQrTexts: (_) async {
      if (readError != null) throw readError;
      return texts;
    },
  );
}

void main() {
  test('a TapIn360 company QR gives the code', () async {
    final result = await _read(texts: ['tapin://company/demo-co']);
    expect(result.status, GalleryQrStatus.found);
    expect(result.code, 'demo-co');
  });

  test('a foreign QR next to a TapIn360 QR still gives the code', () async {
    final result = await _read(texts: ['WIFI:S:office;;', 'tapin://company/demo-co']);
    expect(result.status, GalleryQrStatus.found);
    expect(result.code, 'demo-co');
  });

  test('only foreign QR codes: not a TapIn360 code', () async {
    final result = await _read(texts: ['https://example.com']);
    expect(result.status, GalleryQrStatus.notTapIn);
    expect(result.code, isNull);
  });

  test('no QR code in the picture', () async {
    expect((await _read()).status, GalleryQrStatus.noQr);
  });

  test('the reader fails: no QR code', () async {
    expect((await _read(readError: StateError('bad image'))).status, GalleryQrStatus.noQr);
  });

  test('picker closed without a picture: cancelled', () async {
    expect((await _read(path: null)).status, GalleryQrStatus.cancelled);
  });

  test('the picker fails: no QR code', () async {
    expect((await _read(pickError: Exception('cannot convert'))).status, GalleryQrStatus.noQr);
  });
}
