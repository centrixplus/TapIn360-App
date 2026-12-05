import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/api/error_codes.dart';

void main() {
  const office = Site(id: 7, name: 'Centrix Office', lat: 29.3759, lng: 47.9774, radiusM: 100);
  Map<String, Object?> login(Object? settings) => {
    'token': 't0k3n',
    'employee': {'id': 17, 'name': 'Ahmed Ali'},
    'settings': settings,
  };

  test('login: checkin_method and sites', () {
    final result = LoginResult.fromJson(
      login({
        'punch_mode': 'auto',
        'photo_required': false,
        'checkin_method': 'card_or_gps',
        'sites': [
          {'id': 7, 'name': 'Centrix Office', 'lat': 29.3759, 'lng': 47.9774, 'radius_m': 100},
        ],
      }),
    )!;
    expect(result.checkinMethod, CheckinMethod.cardOrGps);
    expect(result.sites, [office]);
  });

  test('a server without the feature: card, no sites', () {
    final result = LoginResult.fromJson(login({'punch_mode': 'auto', 'photo_required': true}))!;
    expect(result.checkinMethod, CheckinMethod.card);
    expect(result.sites, isEmpty);
  });

  test('unknown method → card; unusable site entries are skipped', () {
    final result = LoginResult.fromJson(
      login({
        'checkin_method': 'teleport',
        'sites': [
          {'id': 7, 'name': 'Centrix Office', 'lat': 29.3759, 'lng': 47.9774, 'radius_m': 100},
          {'id': 'x', 'name': 'Bad'},
          'nonsense',
        ],
      }),
    )!;
    expect(result.checkinMethod, CheckinMethod.card);
    expect(result.sites, [office]);
  });

  test('status: same parsing', () {
    final status = StatusResult.fromJson({
      'employee': {'id': 17, 'name': 'Ahmed Ali'},
      'state': 'checked_out',
      'punch_mode': 'auto',
      'settings': {'checkin_method': 'anywhere', 'sites': <Object?>[]},
    })!;
    expect(status.checkinMethod, CheckinMethod.anywhere);
    expect(status.sites, isEmpty);
  });

  test('Site JSON round trip; usesButton', () {
    expect(Site.fromJson(office.toJson()), office);
    expect(CheckinMethod.card.usesButton, isFalse);
    expect(CheckinMethod.cardOrGps.usesButton, isTrue);
    expect(CheckinMethod.anywhere.usesButton, isTrue);
  });

  group('face check (face check §3.7)', () {
    test('login: settings.face_check is read', () {
      final result = LoginResult.fromJson(login({
        'punch_mode': 'auto',
        'photo_required': true,
        'face_check': {'required': true, 'registered': false},
      }))!;
      expect(result.faceCheck, const FaceCheck(isRequired: true));
      expect(result.faceCheck.needsRegistration, isTrue);
    });

    test('a server without face check (or a garbled value): off', () {
      final result = LoginResult.fromJson(login({'punch_mode': 'auto', 'photo_required': true}))!;
      expect(result.faceCheck, FaceCheck.off);
      expect(result.faceCheck.needsRegistration, isFalse);
      expect(LoginResult.fromJson(login({'face_check': 'yes'}))!.faceCheck, FaceCheck.off);
      expect(LoginResult.fromJson(login(null))!.faceCheck, FaceCheck.off);
    });

    test('status: same parsing; registered → no registration needed', () {
      final status = StatusResult.fromJson({
        'employee': {'id': 17, 'name': 'Ahmed Ali'},
        'state': 'checked_out',
        'settings': {
          'photo_required': true,
          'face_check': {'required': true, 'registered': true},
        },
      })!;
      expect(status.faceCheck, const FaceCheck(isRequired: true, isRegistered: true));
      expect(status.faceCheck.needsRegistration, isFalse);
    });

    test('FaceCheck JSON round trip', () {
      const check = FaceCheck(isRequired: true);
      expect(check.toJson(), {'required': true, 'registered': false, 'exempt': false});
      expect(FaceCheck.fromJson(check.toJson()), check);
      const exempt = FaceCheck(isExempt: true);
      expect(FaceCheck.fromJson(exempt.toJson()), exempt);
    });

    test('exempt: read; absent (older servers) → false; only without face check it lifts the photo face rule', () {
      final result = LoginResult.fromJson(login({
        'punch_mode': 'auto',
        'photo_required': true,
        'face_check': {'required': false, 'registered': false, 'exempt': true},
      }))!;
      expect(result.faceCheck, const FaceCheck(isExempt: true));
      expect(result.faceCheck.photoWithoutFaceRule, isTrue);
      final older = LoginResult.fromJson(login({
        'punch_mode': 'auto',
        'photo_required': true,
        'face_check': {'required': true, 'registered': true},
      }))!;
      expect(older.faceCheck.isExempt, isFalse);
      expect(older.faceCheck.photoWithoutFaceRule, isFalse);
      expect(FaceCheck.off.photoWithoutFaceRule, isFalse);
      expect(const FaceCheck(isRequired: true, isExempt: true).photoWithoutFaceRule, isFalse);
    });

    test('punch 200: face_review is read; absent → false', () {
      final review = PunchResult.fromJson({'result': 'check_in', 'message': 'x', 'face_review': true});
      expect(review.faceReview, isTrue);
      expect(PunchResult.fromJson({'result': 'check_in', 'message': 'x'}).faceReview, isFalse);
    });

    test('the new punch codes are known', () {
      expect(ErrorCodes.all, containsAll(['update_app', 'face_registration_required', 'face_mismatch']));
    });
  });
}
