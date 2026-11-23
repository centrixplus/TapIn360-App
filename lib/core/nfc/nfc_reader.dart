import 'dart:convert';
import 'dart:io' show Platform;

import 'package:nfc_manager/ndef_record.dart';
import 'package:nfc_manager/nfc_manager.dart';
import 'package:nfc_manager/nfc_manager_android.dart';
import 'package:nfc_manager/nfc_manager_ios.dart';

import 'card_uid.dart';

/// Thin wrapper over nfc_manager 4.2.1.
/// Android: reader mode stays on until [stop] (and while it is on, Android does
/// not dispatch the card's NDEF to the browser). The OS turns reader mode off
/// when the activity pauses, so callers restart it on resume.
/// iOS: shows the system sheet and ends after one read.
class NfcReader {
  Future<NfcAvailability> availability() => NfcManager.instance.checkAvailability();

  Future<void> start({
    required Future<void> Function(NfcTag tag) onTag,
    required void Function(String message) onError,
    String alertMessageIos = 'Hold your iPhone near the card',
    void Function()? onCancelIos,
  }) async {
    if (Platform.isIOS) {
      // nfc_manager 4.2.1 forgets its iOS session only when the app stops it, so after the
      // sheet was closed, timed out or lost the card, the next start failed with
      // session_already_exists. Clear a leftover session first (no sheet is open here).
      try {
        await NfcManager.instance.stopSession();
      } catch (_) {
        // No session to clear.
      }
    }
    var delivered = false;
    return NfcManager.instance.startSession(
      pollingOptions: {NfcPollingOption.iso14443},
      alertMessageIos: alertMessageIos,
      // iOS: keep polling when the card slips away mid-read ("Tag connection lost") instead
      // of leaving the sheet waiting; the first card read ends the session (callers stop it).
      invalidateAfterFirstReadIos: false,
      onDiscovered: (tag) async {
        if (Platform.isIOS) {
          if (delivered) return; // polling restarted while the first read was handled
          delivered = true;
        }
        try {
          await onTag(tag);
        } catch (e) {
          onError(e.toString());
        }
      },
      onSessionErrorIos: (error) {
        if (_isCancel(error.code)) {
          onCancelIos?.call();
        } else {
          onError(error.message);
        }
      },
    );
  }

  /// iOS: [alertMessageIos] / [errorMessageIos] are shown as the sheet closes.
  Future<void> stop({String? alertMessageIos, String? errorMessageIos}) =>
      NfcManager.instance.stopSession(alertMessageIos: alertMessageIos, errorMessageIos: errorMessageIos);

  static bool _isCancel(NfcReaderErrorCodeIos code) =>
      code == NfcReaderErrorCodeIos.readerSessionInvalidationErrorUserCanceled ||
      code == NfcReaderErrorCodeIos.readerSessionInvalidationErrorSessionTimeout ||
      code == NfcReaderErrorCodeIos.readerSessionInvalidationErrorFirstNDEFTagRead;
}

/// The tag's UID (`04DB8FE23B1590`), or null if the platform exposes none.
String? uidOf(NfcTag tag) {
  if (Platform.isAndroid) {
    final id = NfcTagAndroid.from(tag)?.id;
    return (id == null || id.isEmpty) ? null : formatCardUid(id);
  }
  if (Platform.isIOS) {
    final id = MiFareIos.from(tag)?.identifier;
    return (id == null || id.isEmpty) ? null : formatCardUid(id);
  }
  return null;
}

/// Android-only debug text: technologies and NDEF record types on the tag.
String describeTag(NfcTag tag) {
  if (!Platform.isAndroid) return '';
  final techs = NfcTagAndroid.from(tag)?.techList.map((t) => t.split('.').last).join('/') ?? '?';
  final records = NdefAndroid.from(tag)?.cachedNdefMessage?.records ?? const <NdefRecord>[];
  final types = records
      .map((r) => '${r.typeNameFormat.name}:${ascii.decode(r.type, allowInvalid: true)}')
      .join(', ');
  return 'tech=$techs ndef=[$types]';
}
