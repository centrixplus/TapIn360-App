# QR code from the gallery: design

Date: 2026-11-27. Status: approved by the product owner (feature A of the A → B → C series:
A = QR from gallery, B = check-in methods without a card, C = face registration and matching).

## Goal

On the company screen the employee can already scan the company QR code (`tapin://company/<code>`,
shown in the tenant panel and on the HR poster) with the back camera. Many employees receive that
QR as a picture (WhatsApp, email, screenshot) and cannot point the camera at it. They must be able
to pick the picture from the phone's gallery instead.

## Behaviour

1. The QR scan screen (`lib/features/company/qr_scan_screen.dart`) gets a **Choose from gallery**
   button next to Cancel, below the camera view. It is shown whether or not the camera works.
2. Tapping it opens the system photo picker (iOS PHPicker, Android Photo Picker). No permission
   prompt is shown on either platform. The camera scanner is left alone: `MobileScanner` already
   stops it when the app goes to the background (Android picker) and restarts it on return.
3. The picked picture is read with `MobileScannerController.analyzeImage(path, formats: [qrCode])`.
   Every QR found goes through the existing `companyCodeFromQr`.
4. Outcomes:

| Outcome | What the employee sees |
|---|---|
| A valid TapIn360 company code | The screen closes with the code, exactly like a camera scan (company lookup, then login). |
| QR codes found, none is a TapIn360 code | The existing notice `scan.not_tapin`. |
| No QR code found, or the picture cannot be read | New notice `scan.no_qr`. |
| Picker closed without a picture | Nothing. |

5. While the picker is open or a picture is being read, camera detections are ignored and the
   button cannot be pressed again.
6. The picture is not uploaded or kept: the picker's temporary copy in the app's cache is deleted
   after reading. Only the company code is used.

## Texts (EN / AR)

| Key | English | Arabic |
|---|---|---|
| `scan.gallery` (new) | Choose from gallery | اختيار من المعرض |
| `scan.no_qr` (new) | No QR code found in this picture. | لم يتم العثور على رمز QR في هذه الصورة. |
| `scan.camera_denied` (changed) | Camera access is needed to scan the QR code. Allow it in Settings, or choose the QR picture from your gallery. | يلزم إذن الكاميرا لمسح رمز QR. اسمح به من الإعدادات، أو اختر صورة الرمز من المعرض. |

## Structure

- `lib/features/company/gallery_qr.dart` (new): `readCompanyQrFromGallery({pickImagePath, readQrTexts})`
  returns a `GalleryQrResult` (`found(code)`, `notTapIn`, `noQr`, `cancelled`). The two platform
  calls are passed in, so the decision logic is unit-tested on the host without plugins. The default
  implementations use `ImagePicker().pickImage(source: gallery, requestFullMetadata: false)` and
  `MobileScannerController.analyzeImage`. An error thrown by either call (for example a picture
  the picker cannot convert) gives `noQr`; it never crashes the screen.
- `QrScanScreen` takes the gallery function as an optional constructor argument (default: the real
  one), shows the button, ignores camera detections while busy and shows the notice.

## Dependencies and platform settings

- Add `image_picker: ^1.2.4` (2026-10-06). Repository rule: no package version published less than
  two weeks before the change. No override is needed: `image_picker_ios` resolves to `0.8.13+10`
  (2026-10-08), the newest that supports Dart 3.12 / Flutter 3.44 (0.8.13+12 and later need
  Dart 3.13). Do not force a newer one: 0.8.13+15 resolved but failed to compile.
- iOS `Info.plist`: add `NSPhotoLibraryUsageDescription` ("Lets you choose a picture of your
  company's QR code."). Apple requires the key when the picker code is in the app, even though
  PHPicker never asks for permission. English only, like the existing camera, location and NFC
  texts (the app has no `InfoPlist.strings`).
- Android: no new permission. The manifest already removes READ/WRITE_EXTERNAL_STORAGE; confirm the
  merged release manifest has the same permission list as 1.0.0 (4).

## Privacy and store forms

- Website privacy policy (`TapIn360-Website/data/legal/app-privacy.ts`, EN and AR): the QR sentence
  becomes "If you choose to scan your company's QR code, the app reads it with the back camera or
  from a picture you choose from your gallery. Only the company code in the QR code is used; no
  picture is kept or sent." Website deploy is a separate step, with the owner's OK.
- Google Play Data safety and Apple App Privacy: no change (the picture never leaves the phone).

## Tests

- Unit (`test/features/company/gallery_qr_test.dart`): valid TapIn360 QR → `found(code)`; first QR
  foreign and second valid → `found`; only foreign QRs → `notTapIn`; no QR / null capture →
  `noQr`; reader throws → `noQr`; picker returns null → `cancelled`; picker throws → `noQr`.
- `test/core/l10n_keys_test.dart` keeps EN and AR keys in sync (existing test).
- `flutter analyze` clean and the full test suite green.
- On device (iPhone and Android): screenshot of the real company QR → login screen; random photo
  → "No QR code found"; a non-TapIn360 QR → notice; camera refused → button still works.

## Out of scope

Reading the QR from PDFs or files, multiple-picture selection, any change to the company screen
itself.
