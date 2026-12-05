import 'dart:async';
import 'dart:typed_data';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../app/tokens.dart';
import '../../core/face/face_liveness.dart';
import '../../core/photo/camera_session.dart';
import '../../core/photo/face_finder.dart';
import '../../core/photo/photo_processor.dart';
import '../../core/photo/punch_photo.dart';
import '../common/tapin_widgets.dart';
import '../photo/photo_capture_screen.dart' show CameraCoverPreview, FaceOval, photoProblemText;

enum _Phase { opening, guiding, capturing, unavailable }

/// Registration camera of face check (face check §4.1): "Look straight" → photo 1 → "Blink" →
/// photo 2 → "Turn your head to one side" → "Now turn your head to the other side", driven by
/// [RegistrationGuide] over the live preview frames, with "Step n of 4". Each photo goes through
/// the same processing and photo rule as a check-in photo (640 px JPEG). [onPhotos] gets the two
/// photos once every step passed; Cancel or Back calls [onCancel].
class FaceGuideCamera extends StatefulWidget {
  const FaceGuideCamera({
    super.key,
    required this.camera,
    required this.faceFinder,
    required this.encode,
    required this.onPhotos,
    required this.onCancel,
    this.onOpenSettings,
  });

  final CameraSession camera;

  /// Must report the eye-open probabilities (`MlKitFaceFinder(eyes: true)`).
  final FaceFinder faceFinder;
  final Future<Uint8List> Function(Uint8List jpeg) encode;
  final void Function(List<PunchPhoto> photos) onPhotos;
  final VoidCallback onCancel;

  /// Opens the app's system settings (camera permission refused).
  final VoidCallback? onOpenSettings;

  @override
  State<FaceGuideCamera> createState() => _FaceGuideCameraState();
}

class _FaceGuideCameraState extends State<FaceGuideCamera> with WidgetsBindingObserver {
  late final _processor = PhotoProcessor(faces: widget.faceFinder, encode: widget.encode);
  final _guide = RegistrationGuide();
  final _photos = <PunchPhoto>[];
  _Phase _phase = _Phase.opening;
  CameraProblem? _cameraProblem;

  /// The camera opened but streams no live frames: no live-face check is possible.
  bool _noFrames = false;

  /// What to fix (live verdict, lost face or refused photo); null: the instruction says it all.
  String? _hint;
  bool _faceGood = false;
  bool _frameBusy = false;
  bool _closedByPause = false;
  bool _finished = false;

  bool get _turning => _guide.step == GuideStep.turnOneSide || _guide.step == GuideStep.turnOtherSide;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _open();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(widget.camera.close());
    unawaited(widget.faceFinder.close());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !_closedByPause) {
      _closedByPause = true;
      unawaited(widget.camera.close());
    } else if (state == AppLifecycleState.resumed && _closedByPause) {
      _closedByPause = false;
      _open();
    }
  }

  Future<void> _open() async {
    setState(() => _phase = _Phase.opening);
    try {
      await widget.camera.open();
    } on CameraUnavailable catch (e) {
      if (mounted) {
        setState(() {
          _phase = _Phase.unavailable;
          _cameraProblem = e.problem;
        });
      }
      return;
    }
    if (mounted) await _streamFrames();
  }

  /// Live frames drive the guide; the steps already passed (and their photos) are kept.
  Future<void> _streamFrames() async {
    setState(() => _phase = _Phase.guiding);
    var streaming = false;
    try {
      streaming = await widget.camera.startFrames(_onFrame);
    } catch (_) {
      // Treated as a camera without frames.
    }
    if (!streaming && mounted) {
      setState(() {
        _phase = _Phase.unavailable;
        _noFrames = true;
      });
    }
  }

  void _onFrame(PreviewFrame frame) {
    if (_frameBusy || _phase != _Phase.guiding || _finished || !mounted) return;
    _frameBusy = true;
    unawaited(_checkFrame(frame));
  }

  /// Every frame the detector can take: a blink lasts 100–400 ms.
  Future<void> _checkFrame(PreviewFrame frame) async {
    try {
      final scan = await widget.faceFinder.scanFrame(frame);
      if (!mounted || _phase != _Phase.guiding) return;
      final event = _guide.onFrame(scan.faces, scan.imageSize);
      final problem = PhotoProblem.of(scan.quality);
      setState(() {
        _faceGood = problem == null;
        // Turning the head is the point of the last two steps: no "Face the camera" there.
        _hint = event == GuideEvent.restarted
            ? 'photo.no_face'.tr()
            : (problem == null || _turning ? null : photoProblemText(problem));
      });
      if (event == GuideEvent.capture) {
        unawaited(_capture());
      } else if (_guide.step == GuideStep.done) {
        unawaited(_finish());
      }
    } catch (_) {
      // A frame the detector could not read: the next one counts.
    } finally {
      _frameBusy = false;
    }
  }

  Future<void> _capture() async {
    setState(() => _phase = _Phase.capturing);
    await _stopFrames();
    PhotoResult result;
    try {
      final shot = await widget.camera.capture();
      result = await _processor.process(shot);
      unawaited(widget.camera.discard(shot));
    } catch (_) {
      result = const PhotoRejected(PhotoProblem.checkFailed);
    }
    if (!mounted) return;
    switch (result) {
      case PhotoAccepted(:final photo):
        _photos.add(photo);
        _guide.photoTaken();
        _hint = null;
      case PhotoRejected(:final problem):
        _guide.photoRefused();
        _hint = photoProblemText(problem);
    }
    await _streamFrames();
  }

  Future<void> _finish() async {
    if (_finished) return;
    _finished = true;
    await _stopFrames();
    if (mounted) widget.onPhotos(List.unmodifiable(_photos));
  }

  Future<void> _stopFrames() async {
    try {
      await widget.camera.stopFrames();
    } catch (_) {
      // Nothing streaming.
    }
  }

  String _instruction() => switch (_guide.step) {
    GuideStep.lookStraight => 'face.look_straight'.tr(),
    GuideStep.blink => 'face.blink'.tr(),
    GuideStep.turnOneSide => 'face.turn_one_side'.tr(),
    GuideStep.turnOtherSide || GuideStep.done => 'face.turn_other_side'.tr(),
  };

  @override
  Widget build(BuildContext context) {
    final arabic = isArabic(context);
    final white = TapInText.body(arabic: arabic).copyWith(color: TapInColors.surfaceRaised);
    final showPreview = _phase == _Phase.guiding || _phase == _Phase.capturing;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) widget.onCancel();
      },
      child: Scaffold(
        backgroundColor: TapInColors.ink,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(TapInSpace.gutter, 20, TapInSpace.gutter, 24),
            child: Column(
              children: [
                Text('face.title'.tr(), textAlign: TextAlign.center, style: white.copyWith(fontSize: 15)),
                const SizedBox(height: TapInSpace.s1),
                Text(
                  _instruction(),
                  key: const Key('face.instruction'),
                  textAlign: TextAlign.center,
                  style: TapInText.heading(arabic: arabic).copyWith(color: TapInColors.surfaceRaised),
                ),
                const SizedBox(height: TapInSpace.s4),
                _StepProgress(step: _guide.stepNumber),
                const SizedBox(height: TapInSpace.s4),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(TapInRadius.lg),
                    child: ColoredBox(
                      color: TapInColors.cameraWell,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (showPreview) CameraCoverPreview(child: widget.camera.preview()),
                          if (showPreview) IgnorePointer(child: FaceOval(good: _faceGood && !_turning)),
                          if (showPreview)
                            Positioned(
                              top: 16,
                              left: 16,
                              right: 16,
                              child: Center(child: Semantics(liveRegion: true, child: _chip())),
                            ),
                          if (!showPreview) Center(child: _centerOfWell()),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: TapInColors.surfaceRaised,
                      textStyle: const TextStyle(fontSize: 16),
                    ),
                    onPressed: widget.onCancel,
                    child: Text('common.cancel'.tr()),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _chip() {
    if (_phase == _Phase.capturing) {
      return Pill(text: 'photo.checking'.tr(), icon: Icons.hourglass_top_rounded, foreground: TapInColors.ink);
    }
    final hint = _hint;
    if (hint == null) return const SizedBox.shrink();
    return Pill(
      key: const Key('face.hint'),
      text: hint,
      icon: Icons.info_outline_rounded,
      foreground: TapInColors.ink,
      iconColor: TapInColors.warning,
      background: TapInColors.warningTint,
    );
  }

  Widget _centerOfWell() {
    if (_phase == _Phase.opening) return const CircularProgressIndicator(color: TapInColors.surfaceRaised);
    if (_noFrames) return _wellMessage('face.no_live_camera'.tr());
    final (message, button, action) = switch (_cameraProblem) {
      CameraProblem.permissionDenied => (
        'photo.camera_denied'.tr(),
        widget.onOpenSettings == null ? null : 'banner.open_settings'.tr(),
        widget.onOpenSettings,
      ),
      CameraProblem.noFrontCamera => ('photo.no_camera'.tr(), null, null),
      _ => ('photo.camera_failed'.tr(), 'photo.try_again'.tr(), _open),
    };
    return _wellMessage(message, button: button, action: action);
  }

  Widget _wellMessage(String message, {String? button, VoidCallback? action}) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message,
            textAlign: TextAlign.center,
            style: TapInText.body(arabic: isArabic(context)).copyWith(color: TapInColors.surfaceRaised),
          ),
          if (button != null) ...[
            const SizedBox(height: TapInSpace.s4),
            FilledButton(onPressed: action, child: Text(button)),
          ],
        ],
      ),
    );
  }
}

/// "Step 2 of 4" with one bar per step: passed steps green, the current one white.
class _StepProgress extends StatelessWidget {
  const _StepProgress({required this.step});

  final int step;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Row(
          children: [
            for (var i = 1; i <= RegistrationGuide.stepCount; i++) ...[
              if (i > 1) const SizedBox(width: 6),
              Expanded(
                child: Container(
                  height: 4,
                  decoration: BoxDecoration(
                    color: i < step
                        ? TapInColors.success
                        : (i == step ? TapInColors.surfaceRaised : TapInColors.borderStrong),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        Text(
          'face.step'.tr(namedArgs: {'n': '$step', 'total': '${RegistrationGuide.stepCount}'}),
          style: TapInText.tabular(
            TapInText.bodySmall(arabic: isArabic(context)).copyWith(color: TapInColors.surfaceRaised),
          ),
        ),
      ],
    );
  }
}
