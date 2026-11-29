import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/api/api_models.dart';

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
}
