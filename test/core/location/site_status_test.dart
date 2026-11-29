import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/location/gps_fix.dart';
import 'package:nfc_attendance/core/location/site_status.dart';

import '../../helpers/site_fixtures.dart';

void main() {
  SiteStatus status(
    GpsFix? fix, {
    List<Site> sites = const [office],
    CheckinMethod method = CheckinMethod.cardOrGps,
    bool locationOff = false,
  }) => siteStatusOf(method: method, sites: sites, fix: fix, locationOff: locationOff);

  test('haversine matches the server (1,234 m due north)', () {
    final fix = north(1234);
    expect(haversineM(office.lat, office.lng, fix.lat, fix.lng), closeTo(1234, 0.01));
  });

  test('inside = distance ≤ radius + min(accuracy, 50 m)', () {
    expect(status(north(99.7)), isA<SiteAt>());
    expect(status(north(100.3)), isA<SiteNear>());
    expect(status(north(119.7, accuracy: 20)), isA<SiteAt>());
    expect(status(north(149.7, accuracy: 80)), isA<SiteAt>(), reason: 'accuracy capped at 50 m');
    expect(status(north(150.3, accuracy: 80)), isA<SiteNear>());
  });

  test('Card or GPS outside → near(site, how far outside its area = distance − radius)', () {
    final near = status(north(1234)) as SiteNear;
    expect(near.site, office);
    expect(near.distanceM, closeTo(1134, 0.01));
  });

  test('Anywhere outside → outside(nearest site, distance); no sites → outside()', () {
    final outside = status(north(1234), method: CheckinMethod.anywhere) as SiteOutside;
    expect(outside.site, office);
    expect(outside.distanceM, closeTo(1134, 0.01));
    final none = status(north(5), method: CheckinMethod.anywhere, sites: const []) as SiteOutside;
    expect(none.site, isNull);
    expect(none.distanceM, isNull);
  });

  test('nearest in-range site wins, even when a nearer site does not hold the phone', () {
    final gate = Site(id: 8, name: 'Gate', lat: north(40).lat, lng: office.lng, radiusM: 100);
    expect((status(north(50), sites: [office, gate]) as SiteAt).site, gate);
    final kiosk = Site(id: 9, name: 'Kiosk', lat: north(650).lat, lng: office.lng, radiusM: 20);
    final campus = Site(id: 10, name: 'Campus', lat: north(900).lat, lng: office.lng, radiusM: 400);
    expect((status(north(600), sites: [office, kiosk, campus]) as SiteAt).site, campus);
  });

  test('outside every site: the site whose AREA is nearest, like the server (owner, 2026-11-28)', () {
    // phone 2,000 m north: Small 300 m away (radius 20) is 280 m off, Big 700 m away (radius 600) 100 m
    final small = Site(id: 11, name: 'Small', lat: north(2300).lat, lng: office.lng, radiusM: 20);
    final big = Site(id: 12, name: 'Big', lat: north(2700).lat, lng: office.lng, radiusM: 600);
    final near = status(north(2000), sites: [office, small, big]) as SiteNear;
    expect(near.site, big);
    expect(near.distanceM, closeTo(100, 0.01));
    final outside = status(north(2000), sites: [office, small, big], method: CheckinMethod.anywhere) as SiteOutside;
    expect(outside.site, big);
  });

  test('two sites on the same point: the lower id, like the server (sorted by distance, id)', () {
    const yard = Site(id: 3, name: 'Yard', lat: 29.3759, lng: 47.9774, radiusM: 100);
    expect((status(north(10), sites: const [office, yard]) as SiteAt).site, yard);
    final far = north(1234);
    expect((status(far, sites: const [office, yard]) as SiteNear).site, yard);
  });

  test('no fix → noFix; location off wins', () {
    expect(status(null), isA<SiteNoFix>());
    expect(status(north(0), locationOff: true), isA<SiteLocationOff>());
  });

  test('distance text parts: metres under 1,000 m, else km with one decimal', () {
    expect(distanceParts(350.4), (key: 'home.distance_m', n: '350'));
    expect(distanceParts(999.4), (key: 'home.distance_m', n: '999'));
    expect(distanceParts(999.6), (key: 'home.distance_km', n: '1.0'));
    expect(distanceParts(1234), (key: 'home.distance_km', n: '1.2'));
  });
}
