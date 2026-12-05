import '../time/iso_time.dart';

/// Company setting: server toggles (auto) or the employee picks (manual).
enum PunchMode {
  auto,
  manual;

  static PunchMode parse(Object? value) => value == 'manual' ? manual : auto;
}

/// `action` of `POST /punch`.
enum PunchAction {
  auto('auto'),
  checkIn('check_in'),
  checkOut('check_out');

  const PunchAction(this.wire);
  final String wire;

  static PunchAction? parse(Object? value) {
    for (final action in values) {
      if (action.wire == value) return action;
    }
    return null;
  }
}

enum AttendanceState { checkedIn, checkedOut }

/// Employee setting `settings.checkin_method` (check-in methods spec §4.1).
enum CheckinMethod {
  card('card'),
  cardOrGps('card_or_gps'),
  anywhere('anywhere');

  const CheckinMethod(this.wire);
  final String wire;

  /// Checks in with the app's button (Card or GPS, Anywhere).
  bool get usesButton => this != card;

  /// Missing or unknown (a server without the feature) → [card].
  static CheckinMethod parse(Object? value) {
    for (final method in values) {
      if (method.wire == value) return method;
    }
    return card;
  }
}

/// A site of the company with a map point (`settings.sites`); never carries a card UID.
class Site {
  const Site({
    required this.id,
    required this.name,
    required this.lat,
    required this.lng,
    required this.radiusM,
  });

  final int id;
  final String name;
  final double lat;
  final double lng;
  final double radiusM;

  static Site? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final name = json['name'];
    final lat = json['lat'];
    final lng = json['lng'];
    final radius = json['radius_m'];
    if (id is! int || name is! String || lat is! num || lng is! num || radius is! num) return null;
    return Site(id: id, name: name, lat: lat.toDouble(), lng: lng.toDouble(), radiusM: radius.toDouble());
  }

  /// `settings.sites`; entries that are not a usable site are skipped.
  static List<Site> listFromJson(Object? json) =>
      json is List ? [for (final item in json) ?Site.fromJson(item)] : const [];

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'lat': lat, 'lng': lng, 'radius_m': radiusM};

  @override
  bool operator ==(Object other) =>
      other is Site &&
      other.id == id &&
      other.name == name &&
      other.lat == lat &&
      other.lng == lng &&
      other.radiusM == radiusM;

  @override
  int get hashCode => Object.hash(id, name, lat, lng, radiusM);
}

/// `settings.face_check` of `/login` and `/status` (face check §3.7). [isRequired]: the company
/// switch is on and the employee is not exempt; [isRegistered]: the employee's face is registered;
/// [isExempt]: HR exempted the employee (absent on older servers → false).
/// Absent (a server without face check) → [off].
class FaceCheck {
  const FaceCheck({this.isRequired = false, this.isRegistered = false, this.isExempt = false});

  static const off = FaceCheck();

  final bool isRequired;
  final bool isRegistered;
  final bool isExempt;

  /// The registration flow comes before anything else (face check §4.1).
  bool get needsRegistration => isRequired && !isRegistered;

  /// Exempt (e.g. a face covering): the check-in photo is taken without the face rule, with
  /// however many faces are found (0 included); HR still gets the photo. Face check keeps the rule.
  bool get photoWithoutFaceRule => isExempt && !isRequired;

  static FaceCheck fromJson(Object? json) => json is Map
      ? FaceCheck(
          isRequired: json['required'] == true,
          isRegistered: json['registered'] == true,
          isExempt: json['exempt'] == true,
        )
      : off;

  Map<String, Object?> toJson() => {'required': isRequired, 'registered': isRegistered, 'exempt': isExempt};

  @override
  bool operator ==(Object other) =>
      other is FaceCheck &&
      other.isRequired == isRequired &&
      other.isRegistered == isRegistered &&
      other.isExempt == isExempt;

  @override
  int get hashCode => Object.hash(isRequired, isRegistered, isExempt);
}

class Employee {
  const Employee({required this.id, required this.name});

  final int id;
  final String name;

  static Employee? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final name = json['name'];
    if (id is! int || name is! String) return null;
    return Employee(id: id, name: name);
  }

  Map<String, Object?> toJson() => {'id': id, 'name': name};
}

/// `device` block of `POST /login` (spec §5.2 + §14.1).
class DeviceInfo {
  const DeviceInfo({
    required this.id,
    required this.platform,
    required this.model,
    required this.appVersion,
    required this.hardwareId,
    required this.osVersion,
  });

  /// App-install UUID.
  final String id;
  final String platform;
  final String model;
  final String appVersion;

  /// Android `ANDROID_ID` / iOS `identifierForVendor` (survives reinstalls).
  final String hardwareId;

  /// e.g. `16` (Android) or `18.1` (iOS).
  final String osVersion;

  Map<String, Object?> toJson() => {
    'id': id,
    'platform': platform,
    'model': model,
    'app_version': appVersion,
    'hardware_id': hardwareId,
    'os_version': osVersion,
  };
}

class LoginResult {
  const LoginResult({
    required this.token,
    required this.employee,
    required this.punchMode,
    this.photoRequired = false,
    this.checkinMethod = CheckinMethod.card,
    this.sites = const [],
    this.faceCheck = FaceCheck.off,
    this.serverTime,
  });

  final String token;
  final Employee employee;
  final PunchMode punchMode;

  /// `settings.photo_required` (spec §15.1); absent → false.
  final bool photoRequired;

  /// `settings.checkin_method` / `settings.sites` (check-in methods §4.1); absent → card, none.
  final CheckinMethod checkinMethod;
  final List<Site> sites;

  /// `settings.face_check` (face check §3.7); absent → off.
  final FaceCheck faceCheck;
  final DateTime? serverTime;

  static LoginResult? fromJson(Map<String, Object?> json) {
    final token = json['token'];
    final employee = Employee.fromJson(json['employee']);
    if (token is! String || token.isEmpty || employee == null) return null;
    final settings = json['settings'];
    return LoginResult(
      token: token,
      employee: employee,
      punchMode: PunchMode.parse(settings is Map ? settings['punch_mode'] : null),
      photoRequired: settings is Map && settings['photo_required'] == true,
      checkinMethod: CheckinMethod.parse(settings is Map ? settings['checkin_method'] : null),
      sites: Site.listFromJson(settings is Map ? settings['sites'] : null),
      faceCheck: FaceCheck.fromJson(settings is Map ? settings['face_check'] : null),
      serverTime: parseServerTime(json['server_time']),
    );
  }
}

class PunchResult {
  const PunchResult({required this.result, required this.message, this.time, this.site, this.faceReview = false});

  /// `check_in` or `check_out`.
  final String result;
  final String message;
  final DateTime? time;
  final String? site;

  /// `face_review`: recorded, but the face did not match; saved for HR review (face check §3.4).
  final bool faceReview;

  /// Any 200 means the server recorded the tap, so parsing is lenient.
  static PunchResult fromJson(Map<String, Object?> json) {
    final result = json['result'];
    final message = json['message'];
    final site = json['site'];
    return PunchResult(
      result: result is String ? result : '',
      message: message is String ? message : '',
      time: parseServerTime(json['time']),
      site: site is String ? site : null,
      faceReview: json['face_review'] == true,
    );
  }

  Map<String, Object?> toJson() => {
    'result': result,
    'message': message,
    'time': time?.toIso8601String(),
    'site': site,
    if (faceReview) 'face_review': true,
  };
}

class StatusResult {
  const StatusResult({
    required this.employee,
    required this.state,
    required this.punchMode,
    this.photoRequired = false,
    this.checkinMethod = CheckinMethod.card,
    this.sites = const [],
    this.faceCheck = FaceCheck.off,
    this.since,
    this.site,
    this.serverTime,
  });

  final Employee employee;
  final AttendanceState state;
  final PunchMode punchMode;

  /// `settings.photo_required` (§15.1; top-level `photo_required` also read).
  final bool photoRequired;

  /// `settings.checkin_method` / `settings.sites` (check-in methods §4.1); absent → card, none.
  final CheckinMethod checkinMethod;
  final List<Site> sites;

  /// `settings.face_check` (face check §3.7); absent → off.
  final FaceCheck faceCheck;
  final DateTime? since;
  final String? site;
  final DateTime? serverTime;

  static StatusResult? fromJson(Map<String, Object?> json) {
    final employee = Employee.fromJson(json['employee']);
    final state = switch (json['state']) {
      'checked_in' => AttendanceState.checkedIn,
      'checked_out' => AttendanceState.checkedOut,
      _ => null,
    };
    if (employee == null || state == null) return null;
    final site = json['site'];
    final settings = json['settings'];
    return StatusResult(
      employee: employee,
      state: state,
      punchMode: PunchMode.parse(json['punch_mode']),
      photoRequired:
          (settings is Map && settings['photo_required'] == true) || json['photo_required'] == true,
      checkinMethod: CheckinMethod.parse(settings is Map ? settings['checkin_method'] : null),
      sites: Site.listFromJson(settings is Map ? settings['sites'] : null),
      faceCheck: FaceCheck.fromJson(settings is Map ? settings['face_check'] : null),
      since: parseServerTime(json['since']),
      site: site is String ? site : null,
      serverTime: parseServerTime(json['server_time']),
    );
  }
}
