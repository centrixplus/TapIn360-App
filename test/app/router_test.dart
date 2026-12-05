import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/app/router.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/session/session.dart';

void main() {
  const url = 'https://acme.tapin360.co/nfc/api/v1';
  const employee = Employee(id: 17, name: 'Ahmed Ali');
  const loggedIn = Session(deviceId: 'dev-1', serverUrl: url, token: 'tok', employee: employee);
  final needsFace = loggedIn.withFaceCheck(const FaceCheck(isRequired: true), photoRequired: true);

  test('without face check, unchanged: company → login → home', () {
    expect(redirectFor(const Session(deviceId: 'dev-1'), Routes.home), Routes.company);
    expect(redirectFor(const Session(deviceId: 'dev-1'), Routes.customServer), isNull);
    expect(redirectFor(const Session(deviceId: 'dev-1', serverUrl: url), Routes.home), Routes.login);
    expect(redirectFor(loggedIn, Routes.login), Routes.home);
    expect(redirectFor(loggedIn, Routes.company), Routes.home);
    expect(redirectFor(loggedIn, Routes.home), isNull);
    expect(redirectFor(loggedIn, Routes.settings), isNull);
  });

  test('face check on, no face: every page goes to the registration flow', () {
    for (final location in [Routes.home, Routes.history, Routes.settings, Routes.login, Routes.company]) {
      expect(redirectFor(needsFace, location), Routes.face, reason: location);
    }
    expect(redirectFor(needsFace, Routes.face), isNull);
  });

  test('registered: the flow stays open for "Face registered" (it leaves by itself); Home is open', () {
    final done = needsFace.withFaceCheck(const FaceCheck(isRequired: true, isRegistered: true));
    expect(redirectFor(done, Routes.face), isNull);
    expect(redirectFor(done, Routes.home), isNull);
  });

  test('Not now → logged out → login; switched off → Home shows that block', () {
    expect(redirectFor(needsFace.loggedOut(expired: false, faceDeclined: true), Routes.face), Routes.login);
    expect(redirectFor(needsFace.switchedOff(), Routes.home), isNull);
  });
}
