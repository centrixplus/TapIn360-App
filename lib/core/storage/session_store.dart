import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../api/api_models.dart';
import '../directory/company.dart';
import '../session/session.dart';
import 'key_value_store.dart';

/// Persists the [Session] fields (token and device ID live in secure storage,
/// spec §6.5).
class SessionStore {
  SessionStore(this._kv, {required this._newDeviceId});

  static const _kServerUrl = 'server_url';
  static const _kToken = 'token';
  static const _kEmployee = 'employee';
  static const _kPunchMode = 'punch_mode';
  static const _kPhotoRequired = 'photo_required';
  static const _kCompany = 'company';
  static const _kDeviceId = 'device_id';
  static const _kSwitchedOff = 'access_switched_off';
  static const _kCheckinMethod = 'checkin_method';
  static const _kSites = 'sites';
  static const _kFaceCheck = 'face_check';

  final KeyValueStore _kv;
  final String Function() _newDeviceId;

  /// Loads the session, creating the device ID on first launch. If storage is
  /// unreadable (Android can lose the keystore key after a restore) it is
  /// wiped and the app starts from Server setup.
  Future<Session> load() async {
    try {
      return await _read();
    } catch (error) {
      debugPrint('Session storage unreadable, resetting: $error');
      try {
        await _kv.clear();
        return await _read();
      } catch (_) {
        return Session(deviceId: _newDeviceId());
      }
    }
  }

  Future<Session> _read() async {
    var deviceId = await _kv.read(_kDeviceId);
    if (deviceId == null || deviceId.isEmpty) {
      deviceId = _newDeviceId();
      await _kv.write(_kDeviceId, deviceId);
    }
    final employeeJson = await _kv.read(_kEmployee);
    final companyJson = await _kv.read(_kCompany);
    final token = await _kv.read(_kToken);
    return Session(
      deviceId: deviceId,
      serverUrl: await _kv.read(_kServerUrl),
      token: token,
      employee: employeeJson == null ? null : Employee.fromJson(jsonDecode(employeeJson)),
      punchMode: PunchMode.parse(await _kv.read(_kPunchMode)),
      photoRequired: await _kv.read(_kPhotoRequired) == 'true',
      checkinMethod: CheckinMethod.parse(await _kv.read(_kCheckinMethod)),
      sites: _decodeSites(await _kv.read(_kSites)),
      faceCheck: _decodeFaceCheck(await _kv.read(_kFaceCheck)),
      company: companyJson == null ? null : Company.fromJson(jsonDecode(companyJson)),
      // Kept across restarts: taps stay blocked until a /status succeeds.
      accessSwitchedOff: token != null && await _kv.read(_kSwitchedOff) == 'true',
    );
  }

  /// Corrupt `sites` JSON → no sites (the rest of the session is kept).
  static List<Site> _decodeSites(String? json) {
    if (json == null) return const [];
    try {
      return Site.listFromJson(jsonDecode(json));
    } on FormatException {
      return const [];
    }
  }

  /// Missing (the app before face check) or corrupt `face_check` → off (the rest is kept).
  static FaceCheck _decodeFaceCheck(String? json) {
    if (json == null) return FaceCheck.off;
    try {
      return FaceCheck.fromJson(jsonDecode(json));
    } on FormatException {
      return FaceCheck.off;
    }
  }

  Future<void> saveSwitchedOff(bool off) => _kv.write(_kSwitchedOff, off ? 'true' : null);

  Future<void> saveServerUrl(String url) => _kv.write(_kServerUrl, url);

  /// The company picked by code, or null for a custom server URL.
  Future<void> saveCompany(Company? company) =>
      _kv.write(_kCompany, company == null ? null : jsonEncode(company.toJson()));

  /// Change company: forget the server and the company.
  Future<void> clearServer() async {
    await _kv.write(_kServerUrl, null);
    await _kv.write(_kCompany, null);
  }

  Future<void> saveLogin({
    required String token,
    required Employee employee,
    required PunchMode punchMode,
    bool photoRequired = false,
    CheckinMethod checkinMethod = CheckinMethod.card,
    List<Site> sites = const [],
    FaceCheck faceCheck = FaceCheck.off,
  }) async {
    await _kv.write(_kToken, token);
    await saveEmployee(
      employee: employee,
      punchMode: punchMode,
      photoRequired: photoRequired,
      checkinMethod: checkinMethod,
      sites: sites,
      faceCheck: faceCheck,
    );
  }

  /// Employee and the company settings from `/login` or `/status`.
  Future<void> saveEmployee({
    required Employee employee,
    required PunchMode punchMode,
    bool photoRequired = false,
    CheckinMethod checkinMethod = CheckinMethod.card,
    List<Site> sites = const [],
    FaceCheck faceCheck = FaceCheck.off,
  }) async {
    await _kv.write(_kEmployee, jsonEncode(employee.toJson()));
    await _kv.write(_kPunchMode, punchMode.name);
    await _kv.write(_kPhotoRequired, '$photoRequired');
    await _kv.write(_kCheckinMethod, checkinMethod.wire);
    await _kv.write(_kSites, jsonEncode([for (final site in sites) site.toJson()]));
    await _kv.write(_kFaceCheck, jsonEncode(faceCheck.toJson()));
  }

  /// Face check changed without a `/status` (face registered, or a punch said registration is
  /// required); [photoRequired] when photos change with it.
  Future<void> saveFaceCheck(FaceCheck faceCheck, {bool? photoRequired}) async {
    await _kv.write(_kFaceCheck, jsonEncode(faceCheck.toJson()));
    if (photoRequired != null) await _kv.write(_kPhotoRequired, '$photoRequired');
  }

  Future<void> clearLogin() async {
    await _kv.write(_kToken, null);
    await _kv.write(_kEmployee, null);
    await _kv.write(_kSwitchedOff, null);
    // The company's site points are not kept after logout or Change company.
    await _kv.write(_kCheckinMethod, null);
    await _kv.write(_kSites, null);
    await _kv.write(_kFaceCheck, null);
  }
}
