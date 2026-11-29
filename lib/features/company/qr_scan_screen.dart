import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../app/tokens.dart';
import '../../core/directory/company_code.dart';
import '../common/tapin_widgets.dart';
import 'gallery_qr.dart';

/// Opens the scanner; returns the company code from a `tapin://company/<code>` QR.
Future<String?> scanCompanyQr(BuildContext context) {
  return Navigator.of(
    context,
  ).push<String?>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => const QrScanScreen()));
}

/// Side of the white aiming frame, which is also the camera's scan window.
const _frameSize = 230.0;

/// Back camera, QR codes only. Other QR codes show a short notice.
class QrScanScreen extends StatefulWidget {
  const QrScanScreen({super.key, this.readFromGallery});

  /// Reads a company QR from a gallery picture. Null: the system photo picker and
  /// the scanner's image reader. Tests pass a fake.
  final Future<GalleryQrResult> Function(MobileScannerController controller)? readFromGallery;

  @override
  State<QrScanScreen> createState() => _QrScanScreenState();
}

class _QrScanScreenState extends State<QrScanScreen> with SingleTickerProviderStateMixin {
  final _controller = MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  late final _sweep = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));
  String? _notice;
  bool _done = false;
  bool _picking = false;
  bool _reduceMotion = false;
  Timer? _noticeTimer;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_syncSweep);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    _syncSweep();
  }

  @override
  void dispose() {
    _noticeTimer?.cancel();
    _controller.removeListener(_syncSweep);
    _sweep.dispose();
    unawaited(_controller.dispose());
    super.dispose();
  }

  /// The scan line moves only while the camera runs (not behind the camera-refused message),
  /// and not at all when the phone asks for reduced motion.
  void _syncSweep() {
    final run = _controller.value.isRunning && !_reduceMotion;
    if (run && !_sweep.isAnimating) {
      unawaited(_sweep.repeat(reverse: true));
    } else if (!run && _sweep.isAnimating) {
      _sweep.stop();
    }
  }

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

  @override
  Widget build(BuildContext context) {
    final arabic = isArabic(context);
    final white = TapInText.body(arabic: arabic).copyWith(color: TapInColors.surfaceRaised);
    // New design (mockup qr-scan.png): light page like the rest of the app, back button, a dark
    // camera card with corner marks and a moving scan line, full-width gallery button.
    return Scaffold(
      backgroundColor: TapInColors.bg,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(TapInSpace.gutter, 12, TapInSpace.gutter, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: SquareIconButton(
                  key: const Key('scan.back'),
                  icon: Icons.chevron_left_rounded,
                  tooltip: 'common.back'.tr(),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ),
              const SizedBox(height: 20),
              Text('scan.title'.tr(), style: TapInText.title(arabic: arabic)),
              const SizedBox(height: TapInSpace.s2),
              Text('scan.hint'.tr(), style: TapInText.body(arabic: arabic).copyWith(color: TapInColors.inkMuted)),
              const SizedBox(height: 20),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(TapInRadius.lg),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ColoredBox(
                        color: TapInColors.cameraWell,
                        child: LayoutBuilder(
                          builder: (context, constraints) => MobileScanner(
                            controller: _controller,
                            // Only QR codes in the white frame: one elsewhere in view (a screen or
                            // poster behind) would otherwise be read at once and close the scanner.
                            scanWindow: Rect.fromCenter(
                              center: constraints.biggest.center(Offset.zero),
                              width: _frameSize,
                              height: _frameSize,
                            ),
                            onDetect: _onDetect,
                            errorBuilder: (context, error) => Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Text('scan.camera_denied'.tr(), style: white, textAlign: TextAlign.center),
                              ),
                            ),
                          ),
                        ),
                      ),
                      IgnorePointer(
                        child: Center(
                          child: SizedBox.square(
                            key: const Key('scan.frame'),
                            dimension: _frameSize,
                            child: CustomPaint(
                              painter: const _FrameCorners(),
                              child: ListenableBuilder(
                                listenable: Listenable.merge([_sweep, _controller]),
                                builder: (context, _) => _sweep.isAnimating && _controller.value.isRunning
                                    ? Align(
                                        alignment: Alignment(0, _sweep.value * 1.6 - 0.8),
                                        child: Container(
                                          height: 2,
                                          margin: const EdgeInsets.symmetric(horizontal: 18),
                                          decoration: BoxDecoration(
                                            color: TapInColors.primary,
                                            boxShadow: [
                                              BoxShadow(
                                                color: TapInColors.primary.withValues(alpha: 0.6),
                                                blurRadius: 8,
                                              ),
                                            ],
                                          ),
                                        ),
                                      )
                                    : const SizedBox.shrink(),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (_notice != null)
                        Positioned(
                          top: 16,
                          left: 16,
                          right: 16,
                          child: Center(
                            child: Pill(
                              text: _notice!,
                              icon: Icons.error_outline_rounded,
                              foreground: TapInColors.ink,
                              iconColor: TapInColors.warning,
                              background: TapInColors.warningTint,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              OutlinedButton.icon(
                key: const Key('scan.gallery'),
                onPressed: _picking ? null : _chooseFromGallery,
                icon: const Icon(Icons.image_outlined, size: 20),
                // OutlinedButton.icon already makes the label Flexible: long labels wrap.
                label: Text('scan.gallery'.tr(), textAlign: TextAlign.center),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// White corner marks of the aiming frame (the camera's scan window).
class _FrameCorners extends CustomPainter {
  const _FrameCorners();

  @override
  void paint(Canvas canvas, Size size) {
    const arm = 34.0;
    const radius = Radius.circular(14);
    final r = radius.x;
    final w = size.width;
    final h = size.height;
    final paint = Paint()
      ..color = TapInColors.surfaceRaised
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    canvas
      ..drawPath(Path()..moveTo(0, arm)..lineTo(0, r)..arcToPoint(Offset(r, 0), radius: radius)..lineTo(arm, 0), paint)
      ..drawPath(Path()..moveTo(w - arm, 0)..lineTo(w - r, 0)..arcToPoint(Offset(w, r), radius: radius)..lineTo(w, arm), paint)
      ..drawPath(Path()..moveTo(w, h - arm)..lineTo(w, h - r)..arcToPoint(Offset(w - r, h), radius: radius)..lineTo(w - arm, h), paint)
      ..drawPath(Path()..moveTo(arm, h)..lineTo(r, h)..arcToPoint(Offset(0, h - r), radius: radius)..lineTo(0, h - arm), paint);
  }

  @override
  bool shouldRepaint(_FrameCorners oldDelegate) => false;
}
