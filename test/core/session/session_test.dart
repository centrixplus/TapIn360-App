import 'package:flutter_test/flutter_test.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/session/session.dart';

void main() {
  const url = 'https://acme.tapin360.co/nfc/api/v1';
  const employee = Employee(id: 17, name: 'Ahmed Ali');
  const loggedIn = Session(deviceId: 'dev-1', serverUrl: url, token: 'tok', employee: employee);
  const needsFace = Session(
    deviceId: 'dev-1',
    serverUrl: url,
    token: 'tok',
    employee: employee,
    photoRequired: true,
    faceCheck: FaceCheck(isRequired: true),
  );

  test('needs registration: logged in, face check on, no face', () {
    expect(needsFace.needsFaceRegistration, isTrue);
    expect(loggedIn.needsFaceRegistration, isFalse, reason: 'face check off');
    expect(
      needsFace.withFaceCheck(const FaceCheck(isRequired: true, isRegistered: true)).needsFaceRegistration,
      isFalse,
    );
  });

  test('not while switched off, logging out or logged out', () {
    expect(needsFace.switchedOff().needsFaceRegistration, isFalse);
    expect(needsFace.beginLogout().needsFaceRegistration, isFalse);
    expect(needsFace.loggedOut(expired: false).needsFaceRegistration, isFalse);
  });

  test('login and status carry face check; withFaceCheck keeps the rest and can switch photos on', () {
    final login = const Session(deviceId: 'dev-1', serverUrl: url).withLogin(
      token: 't',
      employee: employee,
      punchMode: PunchMode.auto,
      photoRequired: true,
      faceCheck: const FaceCheck(isRequired: true),
    );
    expect(login.faceCheck, const FaceCheck(isRequired: true));
    final status = login.withStatus(employee: employee, punchMode: PunchMode.auto, photoRequired: false);
    expect(status.faceCheck, FaceCheck.off, reason: 'a /status without face_check: off');
    final flagged = status.withFaceCheck(const FaceCheck(isRequired: true), photoRequired: true);
    expect((flagged.faceCheck, flagged.photoRequired, flagged.token), (const FaceCheck(isRequired: true), true, 't'));
  });

  test('Not now: remembered on the logged-out session until the next login', () {
    final declined = needsFace.loggedOut(expired: false, faceDeclined: true);
    expect((declined.isLoggedIn, declined.faceDeclined, declined.expired), (false, true, false));
    final again = declined.withLogin(token: 't2', employee: employee, punchMode: PunchMode.auto, photoRequired: false);
    expect(again.faceDeclined, isFalse);
    expect(needsFace.loggedOut(expired: true).faceDeclined, isFalse);
  });
}
