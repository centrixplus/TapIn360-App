import 'dart:async';
import 'dart:typed_data';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/tokens.dart';
import '../../core/api/api_outcome.dart';
import '../../core/api/error_codes.dart';
import '../../core/device/local_ip.dart';
import '../../core/photo/camera_plugin_session.dart';
import '../../core/photo/camera_session.dart';
import '../../core/photo/face_finder.dart';
import '../../core/photo/mlkit_face_finder.dart';
import '../../core/photo/photo_compressor.dart';
import '../common/tapin_widgets.dart';
import 'face_guide_camera.dart';

enum _Step { consent, camera, sending, registered, refused }

/// What **Try again** does after a refusal.
enum _Retry {
  /// A photo problem (`no_face`, `two_faces`, `face_photos_differ`, …): a new guide.
  guide,

  /// No answer, or the phone or the seat was refused: the same photos again.
  resend,
}

FaceFinder _faceFinderWithEyes() => MlKitFaceFinder(eyes: true);

/// Face check registration (face check §4.1), shown by the router while face check is on and the
/// employee has no face registered: consent → camera guide → `POST /face/register` → "Face
/// registered". **Not now** logs out (Login then says "Ask HR about face check."). Every refusal
/// is shown with **Try again**. Opening the flow (and coming back to the app on it) reads
/// `/status` first: the flow ends at once when no registration is needed any more.
class FaceRegistrationScreen extends ConsumerStatefulWidget {
  const FaceRegistrationScreen({
    super.key,
    required this.onDone,
    this.newCamera = CameraPluginSession.new,
    this.newFaceFinder = _faceFinderWithEyes,
    this.encode = compressPhotoInBackground,
    this.localIp = localIpv4,
  });

  /// "Face registered" → **Continue**, or the server says none is needed: on to Home.
  final VoidCallback onDone;

  /// A fresh camera and face finder for each guide (the guide closes them when it ends).
  final CameraSession Function() newCamera;
  final FaceFinder Function() newFaceFinder;
  final Future<Uint8List> Function(Uint8List jpeg) encode;

  /// The phone's IPv4 now (`device.local_ip`, as for punches).
  final Future<String?> Function() localIp;

  @override
  ConsumerState<FaceRegistrationScreen> createState() => _FaceRegistrationScreenState();
}

class _FaceRegistrationScreenState extends ConsumerState<FaceRegistrationScreen> with WidgetsBindingObserver {
  _Step _step = _Step.consent;
  CameraSession? _camera;
  FaceFinder? _faceFinder;
  List<Uint8List> _photos = const [];
  String _message = '';
  _Retry _retry = _Retry.guide;

  /// The spinner is for `/status`, not for the photos ("Registering your face…" hidden).
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_leaveIfNotNeeded());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_leaveIfNotNeeded());
  }

  void _startGuide() {
    setState(() {
      _camera = widget.newCamera();
      _faceFinder = widget.newFaceFinder();
      _step = _Step.camera;
    });
  }

  Future<void> _decline() => ref.read(sessionProvider.notifier).declineFaceCheck();

  Future<void> _register(List<Uint8List> photos) async {
    setState(() {
      _photos = photos;
      _step = _Step.sending;
      _checking = false;
    });
    final localIp = await widget.localIp();
    final outcome = await ref.read(sessionProvider.notifier).registerFace(photos, localIp: localIp);
    if (!mounted) return;
    if (outcome case ApiRejected(code: ErrorCodes.faceCheckOff)) return _faceCheckOff();
    setState(() {
      switch (outcome) {
        // `already_registered`: an earlier registration went through (its reply was lost).
        case ApiOk() || ApiRejected(code: ErrorCodes.alreadyRegistered):
          _step = _Step.registered;
        case ApiRejected(:final code, :final message):
          _refused(
            message.isNotEmpty ? message : 'face.failed'.tr(namedArgs: {'code': code}),
            switch (code) {
              ErrorCodes.deviceNotAllowed || ErrorCodes.accessSwitchedOff => _Retry.resend,
              _ => _Retry.guide,
            },
          );
        case ApiUnreachable():
          _refused('login.unreachable'.tr(), _Retry.resend);
      }
    });
  }

  void _refused(String message, _Retry retry) {
    _step = _Step.refused;
    _message = message;
    _retry = retry;
  }

  Future<void> _tryAgain() async {
    switch (_retry) {
      case _Retry.guide:
        _startGuide();
      case _Retry.resend:
        await _register(_photos);
    }
  }

  /// `GET /status` into the session; a 401 ends it, other failures change nothing.
  Future<void> _refreshStatus() async {
    final session = ref.read(sessionProvider.notifier);
    final outcome = await ref.read(apiProvider).status();
    switch (outcome) {
      case ApiOk(:final value):
        await session.applyStatus(value);
      case ApiRejected(isUnauthorized: true):
        await session.expire();
      case ApiRejected() || ApiUnreachable():
        break;
    }
  }

  /// Opening the flow, or back in the app on it: the face may have been registered meanwhile (a
  /// lost reply), or HR exempted the employee or switched face check off. Not while the photos
  /// are being sent (their answer decides) or once "Face registered" shows (it leaves by itself).
  Future<void> _leaveIfNotNeeded() async {
    if (_step == _Step.sending || _step == _Step.registered) return;
    await _refreshStatus();
    if (!mounted || _step == _Step.sending || _step == _Step.registered) return;
    final session = ref.read(sessionProvider);
    if (session.isLoggedIn && !session.needsFaceRegistration) widget.onDone();
  }

  /// `409 face_check_off` (face check is off for this employee now; the session already knows):
  /// `/status` brings the rest of the settings, then on to Home. Should the server ask for a
  /// face again after all, the flow starts over.
  Future<void> _faceCheckOff() async {
    setState(() {
      _step = _Step.sending;
      _checking = true;
    });
    await _refreshStatus();
    if (!mounted || !ref.read(sessionProvider).isLoggedIn) return;
    if (ref.read(sessionProvider).needsFaceRegistration) {
      setState(() => _step = _Step.consent);
    } else {
      widget.onDone();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_step == _Step.camera) {
      return FaceGuideCamera(
        key: ObjectKey(_camera),
        camera: _camera!,
        faceFinder: _faceFinder!,
        encode: widget.encode,
        onPhotos: (photos) => unawaited(_register([for (final photo in photos) photo.jpeg])),
        onCancel: () => setState(() => _step = _Step.consent),
        onOpenSettings: ref.read(locationGatewayProvider).openAppSettings,
      );
    }
    final arabic = isArabic(context);
    return Scaffold(
      body: SafeArea(
        child: switch (_step) {
          _Step.sending => _sending(arabic),
          _Step.registered => _registered(arabic),
          _Step.refused => _refusedView(arabic),
          _Step.consent || _Step.camera => _consent(arabic),
        },
      ),
    );
  }

  Widget _consent(bool arabic) => BottomAnchoredColumn(
    top: [
      const _Badge(icon: Icons.face_rounded, circle: TapInColors.surface, color: TapInColors.ink),
      Text('face.consent_title'.tr(), style: TapInText.title(arabic: arabic)),
      Text('face.consent_body'.tr(), style: TapInText.body(arabic: arabic)),
    ],
    bottom: [
      FilledButton(key: const Key('face.agree'), onPressed: _startGuide, child: Text('face.agree'.tr())),
      OutlinedButton(key: const Key('face.not_now'), onPressed: _decline, child: Text('face.not_now'.tr())),
    ],
  );

  Widget _sending(bool arabic) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(),
        if (!_checking) ...[
          const SizedBox(height: TapInSpace.s4),
          Text('face.sending'.tr(), style: TapInText.body(arabic: arabic)),
        ],
      ],
    ),
  );

  Widget _registered(bool arabic) => BottomAnchoredColumn(
    top: [
      const _Badge(icon: Icons.check_rounded, circle: TapInColors.success, color: TapInColors.ink),
      Text('face.registered'.tr(), style: TapInText.title(arabic: arabic)),
      Text('face.registered_body'.tr(), style: TapInText.body(arabic: arabic)),
    ],
    bottom: [
      FilledButton(key: const Key('face.continue'), onPressed: widget.onDone, child: Text('face.continue'.tr())),
    ],
  );

  Widget _refusedView(bool arabic) => BottomAnchoredColumn(
    top: [
      const _Badge(icon: Icons.close_rounded, circle: TapInColors.danger, color: TapInColors.surfaceRaised),
      Text('face.consent_title'.tr(), style: TapInText.title(arabic: arabic)),
      NoticeCard(key: const Key('face.refused'), kind: NoticeKind.danger, title: _message),
    ],
    bottom: [
      FilledButton(key: const Key('face.try_again'), onPressed: _tryAgain, child: Text('common.try_again'.tr())),
      OutlinedButton(key: const Key('face.not_now'), onPressed: _decline, child: Text('face.not_now'.tr())),
    ],
  );
}

/// Round icon at the top of the consent, success and refusal views.
class _Badge extends StatelessWidget {
  const _Badge({required this.icon, required this.circle, required this.color});

  final IconData icon;
  final Color circle;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Container(
        width: 72,
        height: 72,
        decoration: BoxDecoration(color: circle, shape: BoxShape.circle),
        child: Icon(icon, size: 36, color: color),
      ),
    );
  }
}
