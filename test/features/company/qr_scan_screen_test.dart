import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:nfc_attendance/app/tokens.dart';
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
Future<String? Function()> _openScanner(
  WidgetTester tester,
  GalleryQrResult galleryResult, {
  Locale locale = const Locale('en'),
}) async {
  _fakeCameraRefused(tester);
  String? popped;
  await pumpLocalized(
    tester,
    Builder(
      builder: (context) => TextButton(
        onPressed: () async {
          popped = await Navigator.of(context).push<String?>(
            MaterialPageRoute(
              builder: (_) => QrScanScreen(readFromGallery: (MobileScannerController _) async => galleryResult),
            ),
          );
        },
        child: const Text('open'),
      ),
    ),
    locale: locale,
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

  testWidgets('Arabic: the gallery button fits', (tester) async {
    await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.cancelled), locale: const Locale('ar'));
    expect(find.text('اختيار من المعرض'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('new design: light page, back button closes without a code', (tester) async {
    // Owner, device test 2026-11-28: the dark page with two text links did not match the new
    // design (mockup qr-scan.png): light page, back button, camera card, full-width gallery button.
    final popped = await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.cancelled));
    final scaffold = tester.widget<Scaffold>(
      find.descendant(of: find.byType(QrScanScreen), matching: find.byType(Scaffold)),
    );
    expect(scaffold.backgroundColor, TapInColors.bg);
    expect(find.widgetWithText(OutlinedButton, 'Choose from gallery'), findsOneWidget);
    expect(find.text('Cancel'), findsNothing);
    await tester.tap(find.byKey(const Key('scan.back')));
    await tester.pumpAndSettle();
    expect(find.byType(QrScanScreen), findsNothing);
    expect(popped(), isNull);
  });

  testWidgets('closing the picker changes nothing', (tester) async {
    await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.cancelled));
    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();
    expect(find.byType(QrScanScreen), findsOneWidget);
    expect(find.text('No QR code found in this picture.'), findsNothing);
  });

  testWidgets('the camera reads only QR codes inside the white frame', (tester) async {
    // Device test 2026-11-28: a QR elsewhere in view (a computer screen behind) was read at once
    // and closed the scanner. The scan window must be exactly the frame the employee aims with.
    await _openScanner(tester, const GalleryQrResult(GalleryQrStatus.cancelled));
    final scanner = find.byType(MobileScanner);
    final frame = tester.getRect(find.byKey(const Key('scan.frame')));
    final window = tester.widget<MobileScanner>(scanner).scanWindow;
    expect(window, isNotNull);
    expect(window!.shift(tester.getTopLeft(scanner)), frame);
  });
}
