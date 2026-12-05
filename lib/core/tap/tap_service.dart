import 'dart:async';

import '../api/api_models.dart';
import '../api/error_codes.dart';
import '../location/gps_fix.dart';
import '../photo/punch_photo.dart';
import '../queue/punch_queue.dart';
import '../queue/tap_record.dart';
import '../queue/tap_store.dart';
import 'punch_action_resolver.dart';
import 'punch_body.dart';
import 'tap_debouncer.dart';
import 'tap_outcome.dart';

/// The tap flow of spec §6.2: card read → debounce → location → store as
/// Waiting → send → outcome. When older taps are already Waiting, the new tap
/// is queued behind them (`offline: true`), the queue is flushed oldest-first
/// in the background and the outcome is Saved: a new tap never overtakes
/// waiting ones (they would be rejected as `older_than_last`).
class TapService {
  TapService({
    required this._store,
    required this._queue,
    required this._fixForTap,
    required this._newUuid,
    required this._employeeId,
    required this._hardwareId,
    required this._localIp,
    bool Function()? acceptsTaps,
    DateTime Function()? now,
    TapDebouncer? debouncer,
  }) : _acceptsTaps = acceptsTaps ?? _always,
       _now = now ?? DateTime.now,
       _debouncer = debouncer ?? TapDebouncer();

  static bool _always() => true;

  final TapStore _store;
  final PunchQueue _queue;
  final Future<GpsFix?> Function() _fixForTap;
  final String Function() _newUuid;
  final int? Function() _employeeId;
  final String _hardwareId;

  /// The phone's IPv4 now (captured at tap time).
  final Future<String?> Function() _localIp;

  /// False while logging out or switched off: a tap that finishes its photo
  /// or GPS wait then is not stored (it would be discarded or never sent).
  final bool Function() _acceptsTaps;
  final DateTime Function() _now;
  final TapDebouncer _debouncer;

  /// A read that arrives while a tap is in progress or its result is shown:
  /// not a tap, but it keeps the debounce window going (card still held).
  void noteRead(String uid, {DateTime? at}) => _debouncer.accept(uid, at ?? _now());

  /// [onAccepted] runs once the read is a real tap (before the GPS wait), so
  /// the UI can show progress only for taps that will be processed.
  Future<TapOutcome> handle(
    String uid, {
    required PunchMode mode,
    PunchAction? selected,
    bool photoRequired = false,
    Future<PunchPhoto?> Function()? takePhoto,
    void Function()? onAccepted,
  }) async {
    final action = resolvePunchAction(mode, selected);
    if (action == null) return const TapNeedsAction();
    final readAt = _now();
    if (!_debouncer.accept(uid, readAt)) return const TapIgnored();
    onAccepted?.call();
    return _record(uid, action, readAt, photoRequired: photoRequired, takePhoto: takePhoto);
  }

  /// Check in / Check out button (check-in methods §5.3): the tap flow without a card. No
  /// debounce (the button is disabled while one is processed) and no `card_uid` in the punch.
  Future<TapOutcome> handleButton({
    required PunchMode mode,
    PunchAction? selected,
    bool photoRequired = false,
    Future<PunchPhoto?> Function()? takePhoto,
    void Function()? onAccepted,
  }) async {
    final action = resolvePunchAction(mode, selected);
    if (action == null) return const TapNeedsAction();
    final pressedAt = _now();
    onAccepted?.call();
    return _record(null, action, pressedAt, photoRequired: photoRequired, takePhoto: takePhoto);
  }

  /// Photo → GPS fix → store as Waiting → send (spec §6.2 steps after the debounce).
  /// [uid] null: a button check-in.
  Future<TapOutcome> _record(
    String? uid,
    PunchAction action,
    DateTime readAt, {
    required bool photoRequired,
    Future<PunchPhoto?> Function()? takePhoto,
  }) async {
    final byButton = uid == null;
    // Spec §15.3: the GPS fix is taken while the camera is open.
    final fixWhileCamera = _fixForTap();
    PunchPhoto? photo;
    if (photoRequired) {
      photo = await takePhoto?.call();
      if (photo == null) {
        // Cancel discards the tap; the card may be tapped again at once.
        if (!byButton) _debouncer.reset();
        unawaited(fixWhileCamera);
        return const TapCancelled();
      }
    }
    var fix = await fixWhileCamera;
    // The camera can outlast the 10 s wait; a fix that arrived meanwhile counts.
    if (fix == null && photoRequired) fix = await _fixForTap();
    if (fix == null) return const TapNoGps();
    if (!_acceptsTaps()) return const TapNeedsLogin();

    final clientUuid = _newUuid();
    final localIp = await _localIp();
    final queuedBehind = await _store.waitingCount() > 0;
    await _store.insert(
      TapRecord.waiting(
        clientUuid: clientUuid,
        request: buildPunchBody(
          clientUuid: clientUuid,
          cardUid: uid,
          action: action,
          tappedAt: readAt,
          location: fix,
          hardwareId: _hardwareId,
          localIp: localIp,
          photo: photo,
          offline: queuedBehind,
        ),
        createdAt: readAt,
        employeeId: _employeeId(),
      ),
    );
    if (queuedBehind) {
      unawaited(_queue.flush());
      return TapSaved(tappedAt: readAt, photoTaken: photo != null, byButton: byButton);
    }
    await _queue.flush();
    return _outcomeOf(clientUuid, readAt, photoTaken: photo != null, byButton: byButton);
  }

  /// Face check **Try again** (face check §4.2): the tap the server refused with `face_mismatch`
  /// is sent again — same `client_uuid`, time, place and device — with a new photo. The server
  /// did not keep its `client_uuid`, so it is not a replay. Taps waiting by then go first and
  /// the retry is marked offline (offline mismatches are saved for HR review, never refused).
  Future<TapOutcome> retryFace(String clientUuid, {required Future<PunchPhoto?> Function() takePhoto}) async {
    final row = await _store.byUuid(clientUuid);
    if (row == null || row.status != TapStatus.rejected || row.resultCode != ErrorCodes.faceMismatch) {
      return const TapIgnored();
    }
    final photo = await takePhoto();
    if (photo == null) return const TapCancelled();
    if (!_acceptsTaps()) return const TapNeedsLogin();
    final queuedBehind = await _store.waitingCount() > 0;
    await _store.requeue(
      clientUuid,
      request: {
        ...row.request,
        'offline': queuedBehind,
        'photo': photo.toJson(),
        'face': {'blink': photo.blinked},
      },
    );
    final readAt = row.tappedAt ?? row.createdAt;
    final byButton = !row.request.containsKey('card_uid');
    if (queuedBehind) {
      unawaited(_queue.flush());
      return TapSaved(tappedAt: readAt, photoTaken: true, byButton: byButton);
    }
    await _queue.flush();
    return _outcomeOf(clientUuid, readAt, photoTaken: true, byButton: byButton);
  }

  /// What the stored row of [clientUuid] says after its send (spec §6.2).
  Future<TapOutcome> _outcomeOf(
    String clientUuid,
    DateTime readAt, {
    required bool photoTaken,
    required bool byButton,
  }) async {
    final row = await _store.byUuid(clientUuid);
    return switch (row?.status) {
      TapStatus.sent => TapSent(
        result: row!.resultCode ?? '',
        message: row.resultMessage ?? '',
        site: row.resultSite,
        time: row.resultTime,
        tappedAt: readAt,
        photoTaken: photoTaken,
        byButton: byButton,
        faceReview: row.faceReview,
      ),
      TapStatus.rejected => TapRejected(
        code: row!.resultCode ?? '',
        message: row.resultMessage ?? '',
        clientUuid: clientUuid,
        triesLeft: row.triesLeft,
      ),
      _ when row?.lastError == ErrorCodes.accessSwitchedOff => TapSaved(
        tappedAt: readAt,
        photoTaken: photoTaken,
        heldBy: ErrorCodes.accessSwitchedOff,
        byButton: byButton,
      ),
      _ =>
        _queue.isPaused
            ? const TapNeedsLogin()
            : TapSaved(tappedAt: readAt, photoTaken: photoTaken, byButton: byButton),
    };
  }
}
