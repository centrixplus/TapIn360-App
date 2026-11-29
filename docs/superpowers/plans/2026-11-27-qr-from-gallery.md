# QR Code from the Gallery Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let the employee pick the company QR picture from the phone's gallery on the QR scan screen.

**Architecture:** A small pure-Dart decision function (`readCompanyQrFromGallery`) takes the two platform calls (pick a picture, read QR texts) as parameters, so it is unit-tested on the host. `QrScanScreen` gets a "Choose from gallery" button that calls it and reuses the existing notice pill. Spec: `docs/superpowers/specs/2026-11-27-qr-from-gallery-design.md`.

**Tech Stack:** Flutter 3.44 / Dart 3.12, `image_picker` 1.2.4 (system photo picker), `mobile_scanner` 7.5.0 (`analyzeImage`), easy_localization (EN/AR).

**Repository rules:** no package version published less than two weeks before the change; **no commits** until the owner has tested (they commit after verifying).

---

### Task 1: Add the photo picker dependency

**Files:**
- Modify: `pubspec.yaml` (dependencies after `mobile_scanner`; `dependency_overrides` at the end)

- [ ] **Step 1: Add the dependency**

In `dependencies`, after the `mobile_scanner` lines:

```yaml
  # Company QR from a gallery picture (system photo picker, no permission prompt).
  image_picker: ^1.2.4
```

No override: `image_picker_ios` 0.8.13+12 and later need Dart 3.13, so pub picks 0.8.13+10
(2026-10-08) on Flutter 3.44 / Dart 3.12. Forcing 0.8.13+15 resolves but fails to compile.

- [ ] **Step 2: Resolve and check versions**

Run: `flutter pub get`
Expected: "Got dependencies!". Then check the lockfile: `grep -A3 "image_picker\|file_selector" pubspec.lock | grep version`. Every version must be published on or before 2026-11-13 (image_picker 1.2.4, image_picker_android 0.8.13+25, image_picker_ios 0.8.13+10, image_picker_platform_interface 2.11.2).

### Task 2: Gallery QR decision function (TDD)

**Files:**
- Create: `lib/features/company/gallery_qr.dart`
- Test: `test/features/company/gallery_qr_test.dart`

- [ ] **Step 1: Write the failing tests**

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/features/company/gallery_qr.dart';

Future<GalleryQrResult> _read({String? path = '/tmp/qr.png', List<String> texts = const [], Object? pickError, Object? readError}) {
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
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/features/company/gallery_qr_test.dart`
Expected: FAIL (compile error: `gallery_qr.dart` does not exist).

- [ ] **Step 3: Write the implementation**

```dart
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
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/features/company/gallery_qr_test.dart`
Expected: 7 tests pass.

### Task 3: Texts (EN/AR)

**Files:**
- Modify: `assets/translations/en.json` (`scan` block), `assets/translations/ar.json` (`scan` block)

- [ ] **Step 1: Update the `scan` blocks**

`en.json`:

```json
  "scan": {
    "title": "Scan the QR code",
    "hint": "Point the camera at the TapIn360 poster from HR.",
    "not_tapin": "This QR code is not a TapIn360 company code.",
    "camera_denied": "Camera access is needed to scan the QR code. Allow it in Settings, or choose the QR picture from your gallery.",
    "gallery": "Choose from gallery",
    "no_qr": "No QR code found in this picture."
  },
```

`ar.json`:

```json
  "scan": {
    "title": "امسح رمز QR",
    "hint": "وجّه الكاميرا نحو ملصق TapIn360 الذي وزّعه قسم الموارد البشرية.",
    "not_tapin": "رمز QR هذا ليس رمز شركة في TapIn360.",
    "camera_denied": "يلزم إذن الكاميرا لمسح رمز QR. اسمح به من الإعدادات، أو اختر صورة الرمز من المعرض.",
    "gallery": "اختيار من المعرض",
    "no_qr": "لم يتم العثور على رمز QR في هذه الصورة."
  },
```

- [ ] **Step 2: Run the key-parity test**

Run: `flutter test test/core/l10n_keys_test.dart`
Expected: PASS.

### Task 4: Gallery button on the scan screen

**Files:**
- Modify: `lib/features/company/qr_scan_screen.dart`
- Test: `test/features/company/qr_scan_screen_test.dart` (new)

- [ ] **Step 1: Write the failing widget tests**

The scanner plugin is faked over its platform channels as a phone where camera access was refused, which also covers "the button works without the camera".

```dart
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:nfc_attendance/features/company/gallery_qr.dart';
import 'package:nfc_attendance/features/company/qr_scan_screen.dart';

import '../../helpers/localized.dart';

const _method = MethodChannel('dev.steenbakker.mobile_scanner/scanner/method');
const _events = EventChannel('dev.steenbakker.mobile_scanner/scanner/event');
const _orientation = EventChannel('dev.steenbakker.mobile_scanner/scanner/deviceOrientation');

/// The scanner plugin on a phone where camera access was refused.
void _fakeCameraRefused(WidgetTester tester) {
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_method, (call) async {
    return switch (call.method) {
      'state' => 2, // MobileScannerAuthorizationState.denied
      'request' => false,
      _ => null,
    };
  });
  messenger.setMockStreamHandler(_events, MockStreamHandler.inline(onListen: (_, _) {}));
  messenger.setMockStreamHandler(_orientation, MockStreamHandler.inline(onListen: (_, _) {}));
  addTearDown(() {
    messenger.setMockMethodCallHandler(_method, null);
    messenger.setMockStreamHandler(_events, null);
    messenger.setMockStreamHandler(_orientation, null);
  });
}

/// Opens the scan screen from a launcher page; returns a getter for what it popped.
Future<String? Function()> _openScanner(WidgetTester tester, GalleryQrResult galleryResult) async {
  _fakeCameraRefused(tester);
  String? popped;
  await pumpLocalized(
    tester,
    Builder(
      builder: (context) => TextButton(
        onPressed: () async {
          popped = await Navigator.of(context).push<String?>(
            MaterialPageRoute(
              builder: (_) => QrScanScreen(
                readFromGallery: (MobileScannerController _) async => galleryResult,
              ),
            ),
          );
        },
        child: const Text('open'),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return () => popped;
}

void main() {
  testWidgets('camera refused: the message points to the gallery and the button is there', (tester) async {
    await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.cancelled));
    expect(find.textContaining('choose the QR picture from your gallery'), findsOneWidget);
    expect(find.text('Choose from gallery'), findsOneWidget);
  });

  testWidgets('a TapIn360 QR picture closes the scanner with the code', (tester) async {
    final popped = await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.found, 'demo-co'));
    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();
    expect(find.byType(QrScanScreen), findsNothing);
    expect(popped(), 'demo-co');
  });

  testWidgets('a picture without a QR code shows the notice and stays', (tester) async {
    await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.noQr));
    await tester.tap(find.text('Choose from gallery'));
    await tester.pump();
    expect(find.text('No QR code found in this picture.'), findsOneWidget);
    expect(find.byType(QrScanScreen), findsOneWidget);
    await tester.pump(const Duration(seconds: 3)); // let the notice timer finish
  });

  testWidgets('a foreign QR picture shows the not-TapIn360 notice', (tester) async {
    await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.notTapIn));
    await tester.tap(find.text('Choose from gallery'));
    await tester.pump();
    expect(find.text('This QR code is not a TapIn360 company code.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('closing the picker changes nothing', (tester) async {
    await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.cancelled));
    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();
    expect(find.byType(QrScanScreen), findsOneWidget);
    expect(find.text('No QR code found in this picture.'), findsNothing);
  });
}
```

- [ ] **Step 2: Run to verify they fail**

Run: `flutter test test/features/company/qr_scan_screen_test.dart`
Expected: FAIL (compile error: `QrScanScreen` has no `readFromGallery` parameter).

- [ ] **Step 3: Implement the screen changes**

Add the import `import 'gallery_qr.dart';`. Replace the widget constructor:

```dart
class QrScanScreen extends StatefulWidget {
  const QrScanScreen({super.key, this.readFromGallery});

  /// Reads a company QR from a gallery picture. Null: the system photo picker and
  /// the scanner's image reader. Tests pass a fake.
  final Future<GalleryQrResult> Function(MobileScannerController controller)? readFromGallery;

  @override
  State<QrScanScreen> createState() => _QrScanScreenState();
}
```

In the state: add `bool _picking = false;`, replace `_onDetect`'s guard and notice code, and add `_showNotice` and `_chooseFromGallery`:

```dart
  void _onDetect(BarcodeCapture capture) {
    if (_done || _picking) return;
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null) continue;
      final code = companyCodeFromQr(raw);
      if (code != null) {
        _done = true;
        Navigator.of(context).pop(code);
        return;
      }
    }
    _showNotice('scan.not_tapin'.tr());
  }

  void _showNotice(String text) {
    _noticeTimer?.cancel();
    setState(() => _notice = text);
    _noticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _notice = null);
    });
  }

  Future<void> _chooseFromGallery() async {
    if (_done || _picking) return;
    setState(() => _picking = true);
    final read =
        widget.readFromGallery ??
        (MobileScannerController controller) => readCompanyQrFromGallery(
          pickImagePath: pickGalleryImagePath,
          readQrTexts: (path) => readQrTextsFromImage(controller, path),
        );
    final result = await read(_controller);
    if (!mounted) return;
    setState(() => _picking = false);
    switch (result.status) {
      case GalleryQrStatus.found:
        _done = true;
        Navigator.of(context).pop(result.code);
      case GalleryQrStatus.notTapIn:
        _showNotice('scan.not_tapin'.tr());
      case GalleryQrStatus.noQr:
        _showNotice('scan.no_qr'.tr());
      case GalleryQrStatus.cancelled:
        break;
    }
  }
```

Replace the bottom `Align(... TextButton Cancel ...)` with a row (Cancel at the start, gallery at the end; mirrors in Arabic):

```dart
              Row(
                children: [
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: TapInColors.surfaceRaised,
                      textStyle: const TextStyle(fontSize: 16),
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text('common.cancel'.tr()),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: TapInColors.surfaceRaised,
                      textStyle: const TextStyle(fontSize: 16),
                    ),
                    onPressed: _picking ? null : _chooseFromGallery,
                    icon: const Icon(Icons.photo_library_outlined),
                    label: Text('scan.gallery'.tr()),
                  ),
                ],
              ),
```

- [ ] **Step 4: Run the screen and gallery tests**

Run: `flutter test test/features/company/`
Expected: all pass (company_screen_test, gallery_qr_test, qr_scan_screen_test).

### Task 5: Platform settings

**Files:**
- Modify: `ios/Runner/Info.plist` (after `NSCameraUsageDescription`)

- [ ] **Step 1: Add the iOS photo-library text**

```xml
	<key>NSPhotoLibraryUsageDescription</key>
	<string>Lets you choose a picture of your company's QR code.</string>
```

- [ ] **Step 2: Check the Android permissions are unchanged**

Run: `flutter build appbundle --release` then
`grep -o 'android.permission.[A-Z_]*' build/app/intermediates/merged_manifest/release/processReleaseMainManifest/AndroidManifest.xml | sort -u`
Expected: exactly ACCESS_COARSE_LOCATION, ACCESS_FINE_LOCATION, ACCESS_NETWORK_STATE, CAMERA, INTERNET, NFC (plus the app's own DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION if present in 1.0.0 (4)). No READ_MEDIA_* or storage permission. (Path may differ by AGP version; use `find build/app/intermediates -name AndroidManifest.xml -path '*release*'`.)

### Task 6: Full verification

- [ ] **Step 1:** `flutter analyze` → "No issues found!"
- [ ] **Step 2:** `flutter test` → all tests pass (350 before this change + 12 new).
- [ ] **Step 3:** Owner tests on devices (iPhone + Android): screenshot of the real company QR → login screen; random photo → "No QR code found in this picture."; a Wi-Fi or web QR → not-TapIn360 notice; camera refused in Settings → button still works.

### Task 7: Privacy policy text (website repo, no deploy)

**Files:**
- Modify: `../TapIn360-Website/data/legal/app-privacy.ts` (EN sentence at the QR paragraph, AR sentence at the matching Arabic paragraph)

- [ ] **Step 1: Update both sentences**

EN, replace:
`If you choose to scan your company's QR code, the app reads it with the back camera. Only the company code in the QR code is used; no picture is kept or sent.`
with:
`If you choose to scan your company's QR code, the app reads it with the back camera or from a picture you choose from your gallery. Only the company code in the QR code is used; no picture is kept or sent.`

AR, replace:
`إذا اخترت مسح رمز QR الخاص بشركتك، يقرؤه التطبيق بالكاميرا الخلفية، ولا يُستخدم منه إلا رمز الشركة، ولا تُحفظ أي صورة ولا تُرسَل.`
with:
`إذا اخترت مسح رمز QR الخاص بشركتك، يقرؤه التطبيق بالكاميرا الخلفية أو من صورة تختارها من المعرض، ولا يُستخدم منه إلا رمز الشركة، ولا تُحفظ أي صورة ولا تُرسَل.`

- [ ] **Step 2:** Run the website's own checks (`npm run lint` / type check as defined in its package.json). Deploying the website is a separate step that needs the owner's OK.
