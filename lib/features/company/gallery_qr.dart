import 'dart:io';

import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../core/directory/company_code.dart';

/// What reading a gallery picture gave.
enum GalleryQrStatus { found, notTapIn, noQr, cancelled }

class GalleryQrResult {
  const GalleryQrResult(this.status, [this.code]);

  final GalleryQrStatus status;

  /// The company code; set only when [status] is [GalleryQrStatus.found].
  final String? code;
}

/// Lets the employee pick a picture; its local path, or null when the picker is closed.
typedef PickImagePath = Future<String?> Function();

/// The text of every QR code in the picture at `path`.
typedef ReadQrTexts = Future<List<String>> Function(String path);

/// Picks a picture and looks for a TapIn360 company code in it (`companyCodeFromQr`).
/// Never throws: a failing picker or reader counts as "no QR code".
Future<GalleryQrResult> readCompanyQrFromGallery({
  required PickImagePath pickImagePath,
  required ReadQrTexts readQrTexts,
}) async {
  final String? path;
  try {
    path = await pickImagePath();
  } catch (_) {
    return const GalleryQrResult(GalleryQrStatus.noQr);
  }
  if (path == null) return const GalleryQrResult(GalleryQrStatus.cancelled);

  final List<String> texts;
  try {
    texts = await readQrTexts(path);
  } catch (_) {
    return const GalleryQrResult(GalleryQrStatus.noQr);
  }
  if (texts.isEmpty) return const GalleryQrResult(GalleryQrStatus.noQr);
  for (final raw in texts) {
    final code = companyCodeFromQr(raw);
    if (code != null) return GalleryQrResult(GalleryQrStatus.found, code);
  }
  return const GalleryQrResult(GalleryQrStatus.notTapIn);
}

/// The system photo picker (iOS PHPicker, Android Photo Picker): no permission prompt.
Future<String?> pickGalleryImagePath() async {
  final file = await ImagePicker().pickImage(source: ImageSource.gallery, requestFullMetadata: false);
  return file?.path;
}

/// Reads the QR codes in the picture with the scanner's image reader (ML Kit on
/// Android, Apple Vision on iOS), then deletes the picker's temporary copy in the
/// app's cache. The original in the gallery is never touched.
Future<List<String>> readQrTextsFromImage(MobileScannerController controller, String path) async {
  try {
    final capture = await controller.analyzeImage(path, formats: const [BarcodeFormat.qrCode]);
    return [
      for (final barcode in capture?.barcodes ?? const <Barcode>[])
        if (barcode.rawValue != null) barcode.rawValue!,
    ];
  } finally {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Already gone: nothing to clean up.
    }
  }
}
