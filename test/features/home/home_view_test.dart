import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:nfc_attendance/app/tokens.dart';
import 'package:nfc_attendance/core/api/api_models.dart';
import 'package:nfc_attendance/core/location/gps_fix.dart';
import 'package:nfc_attendance/core/location/location_gateway.dart';
import 'package:nfc_attendance/core/tap/tap_outcome.dart';
import 'package:nfc_attendance/features/home/home_actions.dart';
import 'package:nfc_attendance/features/home/home_state.dart';
import 'package:nfc_attendance/features/home/home_view.dart';
import 'package:nfc_attendance/features/result/result_overlay.dart';
import 'package:nfc_manager/nfc_manager.dart';

import '../../helpers/localized.dart';
import '../../helpers/site_fixtures.dart';

class RecordingActions implements HomeActions {
  final calls = <String>[];

  @override
  void scan() => calls.add('scan');
  @override
  void selectAction(PunchAction action) => calls.add('select:${action.wire}');
  @override
  void cancelAction() => calls.add('cancel');
  @override
  void checkIn(PunchAction? action) => calls.add('checkIn:${action?.wire ?? 'auto'}');
  @override
  void retryFace() => calls.add('retryFace');
  @override
  void openHistory() => calls.add('history');
  @override
  void openSettings() => calls.add('settings');
  @override
  void allowLocation() => calls.add('allowLocation');
  @override
  void openAppSettings() => calls.add('appSettings');
  @override
  void openLocationSettings() => calls.add('locationSettings');
  @override
  void openNfcSettings() => calls.add('nfcSettings');
  @override
  void logIn() => calls.add('login');
  @override
  void dismissResult() => calls.add('dismiss');
  @override
  Future<void> refresh() async => calls.add('refresh');
  @override
  void simulateTap() => calls.add('simulate');
}

final since = DateTime.utc(2026, 11, 17, 5, 2);
String hm(DateTime t) => DateFormat.Hm('en').format(t.toLocal());

HomeState state({
  PunchMode mode = PunchMode.auto,
  bool ios = false,
  bool loggedIn = true,
  LocationAccess location = LocationAccess.granted,
  NfcAvailability nfc = NfcAvailability.enabled,
  StatusKind status = StatusKind.checkedIn,
  int waiting = 0,
  PunchAction? selected,
  TapOutcome? result,
  GpsKind gps = GpsKind.fix,
  bool photo = false,
  DateTime? lastTapAt,
  String? lastTapSite,
  bool switchedOff = false,
  CheckinMethod method = CheckinMethod.card,
  List<Site> sites = const [],
  GpsFix? fix,
}) {
  return HomeState(
    employeeName: 'Ahmed Ali',
    companyName: 'Acme Trading Co.',
    punchMode: mode,
    isIos: ios,
    loggedIn: loggedIn,
    locationAccess: location,
    nfc: nfc,
    statusKind: status,
    since: status == StatusKind.checkedIn ? since : null,
    site: status == StatusKind.checkedIn ? 'Head Office' : null,
    gpsKind: gps,
    gpsAccuracy: 19.4,
    waitingCount: waiting,
    selectedAction: selected,
    result: result,
    photoRequired: photo,
    lastTapAt: lastTapAt,
    lastTapSite: lastTapSite,
    accessSwitchedOff: switchedOff,
    checkinMethod: method,
    sites: sites,
    gpsFix: fix,
  );
}

void main() {
  late RecordingActions actions;
  setUp(() => actions = RecordingActions());

  Future<void> pump(WidgetTester tester, HomeState s, {Locale locale = const Locale('en'), bool settle = true}) =>
      pumpLocalized(tester, HomeView(state: s, actions: actions), locale: locale, settle: settle);

  group('tap screen (AppHome)', () {
    testWidgets('auto mode on Android: greeting, company, status, motif, hold prompt, GPS pill', (
      tester,
    ) async {
      await pump(tester, state());
      expect(find.text('Acme Trading Co.'), findsOneWidget);
      expect(find.text('Hello, Ahmed'), findsOneWidget);
      expect(find.text('Checked in'), findsOneWidget);
      expect(find.text('Since ${hm(since)} · Head Office'), findsOneWidget);
      expect(find.text('Hold your phone to the card'), findsOneWidget);
      expect(find.text('Touch the back of the phone to the TapIn360 card at the entrance.'), findsOneWidget);
      expect(find.text('GPS ready · ±19 m'), findsOneWidget);
      expect(find.text('Scan card'), findsNothing);
      expect(find.text('Check in'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('photo required: "The camera opens next."', (tester) async {
      await pump(tester, state(photo: true));
      expect(
        find.text('Touch the back of the phone to the TapIn360 card at the entrance. The camera opens next.'),
        findsOneWidget,
      );
    });

    testWidgets('iPhone: Scan card button starts the NFC sheet', (tester) async {
      await pump(tester, state(ios: true));
      expect(find.text('Scan the card'), findsOneWidget);
      await tester.tap(find.text('Scan card'));
      expect(actions.calls, ['scan']);
    });

    testWidgets('checked out: last tap from this phone', (tester) async {
      final at = DateTime.now();
      await pump(tester, state(status: StatusKind.checkedOut, lastTapAt: at, lastTapSite: 'Warehouse 2'));
      expect(find.text('Checked out'), findsOneWidget);
      expect(find.text('Last tap today ${hm(at)} · Warehouse 2'), findsOneWidget);
    });

    testWidgets('checked out with no taps yet', (tester) async {
      await pump(tester, state(status: StatusKind.checkedOut));
      expect(find.text('No taps on this phone yet'), findsOneWidget);
    });

    testWidgets('manual mode: Check in / Check out first, then the hold prompt with Cancel', (tester) async {
      await pump(tester, state(mode: PunchMode.manual));
      expect(find.text('Check in or check out?'), findsOneWidget);
      await tester.tap(find.text('Check in'));
      await tester.tap(find.text('Check out'));
      expect(actions.calls, ['select:check_in', 'select:check_out']);

      await pump(tester, state(mode: PunchMode.manual, selected: PunchAction.checkIn));
      expect(find.text('Check in: hold your phone to the card'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      expect(actions.calls.last, 'cancel');
    });

    testWidgets('History and Settings buttons', (tester) async {
      await pump(tester, state());
      await tester.tap(find.byKey(const Key('home.history')));
      await tester.tap(find.byKey(const Key('home.settings')));
      expect(actions.calls, ['history', 'settings']);
    });

    testWidgets('debug builds: long-press on the motif simulates a card read', (tester) async {
      await pump(tester, state());
      await tester.longPress(find.byKey(const Key('home.motif')));
      expect(actions.calls, ['simulate']);
    });
  });

  group('banners and pills', () {
    testWidgets('location permission off: banner with Allow, taps paused', (tester) async {
      await pump(tester, state(location: LocationAccess.denied));
      expect(find.text('Location is needed to record attendance.'), findsOneWidget);
      expect(find.text('Taps are paused'), findsOneWidget);
      expect(find.text('Hold your phone to the card'), findsNothing);
      await tester.tap(find.text('Allow'));
      expect(actions.calls, ['allowLocation']);
    });

    testWidgets('location refused for good: Open settings', (tester) async {
      await pump(tester, state(location: LocationAccess.deniedForever));
      await tester.tap(find.text('Open settings'));
      expect(actions.calls, ['appSettings']);
    });

    testWidgets('approximate location only: "Allow precise location", Open settings, taps paused', (tester) async {
      await pump(tester, state(location: LocationAccess.approximate));
      expect(
        find.text("Allow precise location: approximate location can't confirm you are at the site."),
        findsOneWidget,
      );
      expect(find.text('Taps are paused'), findsOneWidget);
      expect(find.text('Hold your phone to the card'), findsNothing);
      await tester.tap(find.text('Open settings'));
      expect(actions.calls, ['appSettings']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('access switched off by TapIn360: blocking banner, taps paused, Check again', (tester) async {
      await pump(tester, state(switchedOff: true));
      expect(find.text('Your access is switched off. Contact your HR.'), findsOneWidget);
      expect(find.text('Taps are paused'), findsOneWidget);
      expect(find.text('Hold your phone to the card'), findsNothing);
      await tester.tap(find.text('Check again'));
      expect(actions.calls, ['refresh']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('switched off, in Arabic', (tester) async {
      await pump(tester, state(switchedOff: true), locale: const Locale('ar'));
      expect(find.text('تم إيقاف وصولك. تواصل مع الموارد البشرية.'), findsOneWidget);
      expect(find.text('تحقّق مجددًا'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('location services off: Turn on', (tester) async {
      await pump(tester, state(location: LocationAccess.serviceOff));
      expect(find.text('Location is off. Turn it on to record attendance.'), findsOneWidget);
      await tester.tap(find.text('Turn on'));
      expect(actions.calls, ['locationSettings']);
    });

    testWidgets('NFC off on Android: banner; not on iPhone', (tester) async {
      await pump(tester, state(nfc: NfcAvailability.disabled));
      expect(find.text('NFC is off. Turn it on to tap the card.'), findsOneWidget);
      await tester.tap(find.text('Turn on'));
      expect(actions.calls, ['nfcSettings']);
      await pump(tester, state(ios: true, nfc: NfcAvailability.disabled));
      expect(find.text('NFC is off. Turn it on to tap the card.'), findsNothing);
    });

    testWidgets('no NFC on iPad / old iPhone: banner, Scan card hidden', (tester) async {
      await pump(tester, state(ios: true, nfc: NfcAvailability.unsupported));
      expect(find.text('This phone has no NFC. Use another phone.'), findsOneWidget);
      expect(find.text('Scan card'), findsNothing);
      await pump(tester, state(ios: true));
      expect(find.text('This phone has no NFC. Use another phone.'), findsNothing);
      expect(find.text('Scan card'), findsOneWidget);
    });

    testWidgets('not logged in: banner with Log in', (tester) async {
      await pump(tester, state(loggedIn: false));
      expect(find.text('You are not logged in.'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Log in'));
      expect(actions.calls, ['login']);
    });

    testWidgets('waiting pill: one / many, opens History; hidden at 0', (tester) async {
      await pump(tester, state(waiting: 1));
      expect(find.text('1 tap waiting to send'), findsOneWidget);
      await pump(tester, state(waiting: 3));
      await tester.tap(find.text('3 taps waiting to send'));
      expect(actions.calls, ['history']);
      await pump(tester, state());
      expect(find.byKey(const Key('home.waiting')), findsNothing);
    });

    testWidgets('GPS pill: searching and off', (tester) async {
      await pump(tester, state(gps: GpsKind.searching));
      expect(find.text('Finding GPS…'), findsOneWidget);
      await pump(tester, state(gps: GpsKind.off));
      expect(find.text('GPS off'), findsOneWidget);
    });
  });

  group('result (AppResult)', () {
    final at = DateTime.utc(2026, 11, 17, 5, 2);

    testWidgets('checked in: time · site, check rows, Done; closes after 4 s', (tester) async {
      await pump(
        tester,
        state(
          result: TapSent(result: 'check_in', message: 'x', site: 'Head Office', time: at, photoTaken: true),
        ),
      );
      expect(find.text('Checked in'), findsWidgets);
      expect(find.text('${hm(at)} · Head Office'), findsOneWidget);
      expect(find.text('Within range of the card'), findsOneWidget);
      expect(find.text('Photo taken, one face'), findsOneWidget);
      expect(find.text('Closes by itself in 4 s'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 3500));
      expect(actions.calls, isEmpty);
      await tester.pump(const Duration(milliseconds: 600));
      expect(actions.calls, ['dismiss']);
    });

    testWidgets('Done closes at once', (tester) async {
      await pump(
        tester,
        state(
          result: const TapSent(result: 'check_out', message: 'Checked out at 17:31'),
        ),
      );
      expect(find.text('Checked out'), findsWidgets);
      await tester.tap(find.byKey(const Key('result.done')));
      expect(actions.calls, ['dismiss']);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('rejected: "Not recorded", server message, reason row', (tester) async {
      await pump(
        tester,
        state(
          result: const TapRejected(
            code: 'out_of_range',
            message: 'You are 340 m from Head Office. Move closer to the card and tap again.',
          ),
        ),
      );
      expect(find.text('Not recorded'), findsOneWidget);
      expect(
        find.text('You are 340 m from Head Office. Move closer to the card and tap again.'),
        findsOneWidget,
      );
      expect(find.text('Outside the allowed area'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('saved offline: "Saved", tap time, waiting row', (tester) async {
      await pump(tester, state(result: TapSaved(tappedAt: at, photoTaken: true)));
      expect(find.text('Saved'), findsOneWidget);
      expect(find.text('Your tap at ${hm(at)} is saved and will be sent automatically.'), findsOneWidget);
      expect(find.text('Card, location and photo recorded'), findsOneWidget);
      expect(find.text('Waiting to send · shown in History'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('saved because access is switched off: reason row, still waiting', (tester) async {
      await pump(tester, state(result: TapSaved(tappedAt: at, heldBy: 'access_switched_off')));
      expect(find.text('Saved'), findsOneWidget);
      expect(find.text('Your access is switched off'), findsOneWidget);
      expect(find.text('Waiting to send · shown in History'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('button check-in sent: "Location recorded", not "Within range of the card"', (tester) async {
      await pump(
        tester,
        state(
          result: TapSent(result: 'check_in', message: 'x', site: 'Outside sites', time: at, byButton: true),
        ),
      );
      expect(find.text('${hm(at)} · Outside sites'), findsOneWidget);
      expect(find.text('Location recorded'), findsOneWidget);
      expect(find.text('Within range of the card'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('button check-in saved offline: "Location and photo recorded"', (tester) async {
      await pump(tester, state(result: TapSaved(tappedAt: at, photoTaken: true, byButton: true)));
      expect(find.text('Location and photo recorded'), findsOneWidget);
      expect(find.text('Card, location and photo recorded'), findsNothing);
      await pump(tester, state(result: TapSaved(tappedAt: at, byButton: true)));
      expect(find.text('Location recorded'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('card_required and no_sites: reason rows', (tester) async {
      await pump(
        tester,
        state(
          result: const TapRejected(
            code: 'card_required',
            message: 'Your check-in method is the NFC card. Tap the card or ask HR.',
          ),
        ),
      );
      expect(find.text('NFC card required'), findsOneWidget);
      await pump(
        tester,
        state(
          result: const TapRejected(code: 'no_sites', message: 'Your company has no sites set up yet. Ask HR.'),
        ),
      );
      expect(find.text('No sites set up'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('no GPS: nothing recorded', (tester) async {
      await pump(tester, state(result: const TapNoGps()));
      expect(find.text('No GPS signal. Move near a window and tap again.'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('face_mismatch: message, reason, Try again; stays until a button is pressed', (tester) async {
      await pump(
        tester,
        state(
          result: const TapRejected(
            code: 'face_mismatch',
            message: "Your face doesn't match. Face the camera in good light and try again.",
            clientUuid: 'u1',
            triesLeft: 1,
          ),
        ),
      );
      expect(find.text('Not recorded'), findsOneWidget);
      expect(find.text("Your face doesn't match. Face the camera in good light and try again."), findsOneWidget);
      expect(find.text("Face doesn't match"), findsOneWidget);
      expect(find.text("If it doesn't match again, it will be saved and sent to HR for review."), findsNothing);
      expect(find.text('Closes by itself in 4 s'), findsNothing);
      await tester.pump(const Duration(seconds: 10));
      expect(actions.calls, isEmpty, reason: 'no automatic close');
      await tester.tap(find.byKey(const Key('result.retry')));
      await tester.tap(find.byKey(const Key('result.done')));
      expect(actions.calls, ['retryFace', 'dismiss']);
    });

    testWidgets('face_mismatch with no tries left: the next failure goes to HR', (tester) async {
      await pump(
        tester,
        state(
          result: const TapRejected(
            code: 'face_mismatch',
            message: 'No face found in the photo. Face the camera and try again.',
            clientUuid: 'u1',
            triesLeft: 0,
          ),
        ),
      );
      expect(find.text('No face found in the photo. Face the camera and try again.'), findsOneWidget);
      expect(find.text("If it doesn't match again, it will be saved and sent to HR for review."), findsOneWidget);
      expect(find.byKey(const Key('result.retry')), findsOneWidget);
    });

    testWidgets('face review: recorded, warning look, the server message, "Photo sent to HR"', (tester) async {
      const message = "Checked in at 08:59 — Head Office\nYour face didn't match: sent to HR for review.";
      await pump(
        tester,
        state(
          result: TapSent(
            result: 'check_in',
            message: message,
            site: 'Head Office',
            time: at,
            photoTaken: true,
            faceReview: true,
          ),
        ),
      );
      final title = find.descendant(of: find.byType(ResultOverlay), matching: find.text('Checked in'));
      expect(tester.widget<Text>(title).style!.color, TapInColors.warning);
      expect(find.text(message), findsOneWidget);
      expect(find.text('Photo sent to HR for review'), findsOneWidget);
      expect(find.text('${hm(at)} · Head Office'), findsNothing, reason: 'the server message says it all');
      expect(find.byKey(const Key('result.retry')), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(actions.calls, ['dismiss'], reason: 'recorded: closes by itself as usual');
    });

    testWidgets('update_app (an app without face check): the plain server message', (tester) async {
      await pump(
        tester,
        state(result: const TapRejected(code: 'update_app', message: 'Update the TapIn360 app to check in.')),
      );
      expect(find.text('Update the TapIn360 app to check in.'), findsOneWidget);
      expect(find.byKey(const Key('result.retry')), findsNothing);
      expect(find.text('Closes by itself in 4 s'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('any other refusal: no Try again, closes by itself', (tester) async {
      await pump(tester, state(result: const TapRejected(code: 'too_soon', message: 'Too soon', clientUuid: 'u1')));
      expect(find.byKey(const Key('result.retry')), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(actions.calls, ['dismiss']);
    });

    testWidgets('face_mismatch in Arabic fits', (tester) async {
      await pump(
        tester,
        state(
          result: const TapRejected(
            code: 'face_mismatch',
            message: 'وجهك غير مطابق. وجّه وجهك نحو الكاميرا في إضاءة جيدة وحاول مرة أخرى.',
            clientUuid: 'u1',
            triesLeft: 0,
          ),
        ),
        locale: const Locale('ar'),
      );
      expect(find.text('الوجه غير مطابق'), findsOneWidget);
      expect(
        find.text('إذا لم يتطابق الوجه مرة أخرى، فسيُحفظ التسجيل ويُرسل إلى الموارد البشرية للمراجعة.'),
        findsOneWidget,
      );
      expect(find.text('حاول مرة أخرى'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('check-in methods', () {
    testWidgets('card method: unchanged (no site line, no Check in button)', (tester) async {
      await pump(tester, state());
      expect(find.byKey(const Key('home.site_status')), findsNothing);
      expect(find.byKey(const Key('home.check_button')), findsNothing);
    });

    testWidgets('Card or GPS at a site: "At Centrix Office", Check out (checked in) enabled', (tester) async {
      await pump(tester, state(method: CheckinMethod.cardOrGps, sites: const [office], fix: north(20)));
      expect(find.text('At Centrix Office'), findsOneWidget);
      expect(find.text('Record your attendance'), findsOneWidget);
      expect(find.text('Press the button below.'), findsOneWidget);
      final button = find.byKey(const Key('home.check_button'));
      expect(find.descendant(of: button, matching: find.text('Check out')), findsOneWidget);
      await tester.tap(button);
      expect(actions.calls, ['checkIn:auto']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('checked out: the button says Check in', (tester) async {
      await pump(
        tester,
        state(
          method: CheckinMethod.cardOrGps,
          sites: const [office],
          fix: north(20),
          status: StatusKind.checkedOut,
        ),
      );
      final button = find.byKey(const Key('home.check_button'));
      expect(find.descendant(of: button, matching: find.text('Check in')), findsOneWidget);
    });

    testWidgets('Card or GPS outside: "1.1 km outside Centrix Office", button disabled', (tester) async {
      await pump(
        tester,
        state(
          method: CheckinMethod.cardOrGps,
          sites: const [office],
          fix: north(1234),
          status: StatusKind.checkedOut,
        ),
      );
      expect(find.text('1.1 km outside Centrix Office'), findsOneWidget); // 1,234 m − 100 m radius
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNull);
    });

    testWidgets('Anywhere outside: "Outside sites · 250 m outside Centrix Office", button enabled', (tester) async {
      await pump(
        tester,
        state(
          method: CheckinMethod.anywhere,
          sites: const [office],
          fix: north(350),
          status: StatusKind.checkedOut,
        ),
      );
      expect(find.text('Outside sites · 250 m outside Centrix Office'), findsOneWidget); // 350 m − 100 m
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNotNull);
    });

    testWidgets('Anywhere, company without sites: "Outside sites"', (tester) async {
      await pump(tester, state(method: CheckinMethod.anywhere, fix: north(0)));
      expect(find.text('Outside sites'), findsOneWidget);
    });

    testWidgets('Card or GPS, company without sites: says so, button disabled', (tester) async {
      await pump(tester, state(method: CheckinMethod.cardOrGps, fix: north(0)));
      expect(find.text('Your company has no sites yet. Ask HR.'), findsOneWidget);
      expect(find.text('Outside sites'), findsNothing);
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNull);
    });

    testWidgets('Card or GPS, company without sites, Arabic (also before the first GPS fix)', (tester) async {
      await pump(tester, state(method: CheckinMethod.cardOrGps, gps: GpsKind.searching), locale: const Locale('ar'));
      expect(find.text('لم تُعِدّ شركتك أي موقع بعد. راجع قسم الموارد البشرية.'), findsOneWidget);
    });

    testWidgets('no fix yet: "Finding your location…", button disabled', (tester) async {
      await pump(tester, state(method: CheckinMethod.anywhere, sites: const [office], gps: GpsKind.searching));
      expect(find.text('Finding your location…'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNull);
    });

    testWidgets('processing: progress, no button', (tester) async {
      await pump(
        tester,
        HomeState(
          employeeName: 'Ahmed Ali',
          punchMode: PunchMode.auto,
          isIos: false,
          locationAccess: LocationAccess.granted,
          gpsKind: GpsKind.fix,
          gpsFix: north(0),
          checkinMethod: CheckinMethod.anywhere,
          processing: true,
        ),
        settle: false,
      );
      expect(find.text('Recording…'), findsOneWidget);
      expect(find.byKey(const Key('home.check_button')), findsNothing);
    });

    testWidgets('location denied: banner, no site line, no button', (tester) async {
      await pump(tester, state(method: CheckinMethod.anywhere, location: LocationAccess.denied));
      expect(find.text('Location is needed to record attendance.'), findsOneWidget);
      expect(find.byKey(const Key('home.site_status')), findsNothing);
      expect(find.byKey(const Key('home.check_button')), findsNothing);
    });

    testWidgets('manual mode: two buttons that check in / out directly', (tester) async {
      await pump(tester, state(mode: PunchMode.manual, method: CheckinMethod.anywhere, fix: north(0)));
      await tester.tap(find.byKey(const Key('home.check_in_button')));
      await tester.tap(find.byKey(const Key('home.check_out_button')));
      expect(actions.calls, ['checkIn:check_in', 'checkIn:check_out']);
      expect(find.byKey(const Key('home.scan')), findsNothing);
      // brand colour only on the expected action: checked in → Check out
      expect(tester.widget(find.byKey(const Key('home.check_out_button'))), isA<FilledButton>());
      expect(tester.widget(find.byKey(const Key('home.check_in_button'))), isA<OutlinedButton>());
      expect(tester.takeException(), isNull);
    });

    testWidgets('iPhone automatic: Scan card stays as a secondary button', (tester) async {
      await pump(tester, state(ios: true, method: CheckinMethod.cardOrGps, sites: const [office], fix: north(0)));
      expect(find.byKey(const Key('home.check_button')), findsOneWidget);
      expect(find.byKey(const Key('home.scan')), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, 'Scan card'), findsOneWidget);
      await tester.tap(find.byKey(const Key('home.scan')));
      expect(actions.calls, ['scan']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('phone without NFC: no banner, the button still works', (tester) async {
      await pump(
        tester,
        state(ios: true, nfc: NfcAvailability.unsupported, method: CheckinMethod.anywhere, fix: north(0)),
      );
      expect(find.text('This phone has no NFC. Use another phone.'), findsNothing);
      expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNotNull);
      expect(find.byKey(const Key('home.scan')), findsNothing, reason: 'an iPad cannot scan a card');
    });

    testWidgets('status not known yet: neutral "Check in / out" (the server decides)', (tester) async {
      for (final status in [StatusKind.loading, StatusKind.unavailable]) {
        await pump(tester, state(method: CheckinMethod.anywhere, fix: north(0), status: status));
        expect(
          find.descendant(of: find.byKey(const Key('home.check_button')), matching: find.text('Check in / out')),
          findsOneWidget,
        );
      }
    });

    testWidgets('status not known yet, Arabic', (tester) async {
      await pump(tester, state(method: CheckinMethod.anywhere, fix: north(0), status: StatusKind.unavailable),
          locale: const Locale('ar'));
      expect(find.text('تسجيل الدخول / الخروج'), findsOneWidget);
    });

    test('manual mode, card read before choosing: button methods are told to use the buttons', () {
      expect(state(mode: PunchMode.manual).needActionHint, 'home.need_action');
      expect(state(mode: PunchMode.manual, method: CheckinMethod.cardOrGps).needActionHint, 'home.use_buttons');
      expect(state(mode: PunchMode.manual, method: CheckinMethod.anywhere).needActionHint, 'home.use_buttons');
    });

    testWidgets('NFC switched off on Android: no banner for button methods, the button still works', (
      tester,
    ) async {
      for (final method in [CheckinMethod.cardOrGps, CheckinMethod.anywhere]) {
        await pump(
          tester,
          state(nfc: NfcAvailability.disabled, method: method, sites: const [office], fix: north(0)),
        );
        expect(find.text('NFC is off. Turn it on to tap the card.'), findsNothing);
        expect(tester.widget<FilledButton>(find.byKey(const Key('home.check_button'))).onPressed, isNotNull);
      }
    });

    testWidgets('photo required: "the camera opens next"', (tester) async {
      await pump(tester, state(photo: true, method: CheckinMethod.anywhere, fix: north(0)));
      expect(
        find.text('Press the button below; the camera opens next.'),
        findsOneWidget,
      );
    });

    testWidgets('Arabic', (tester) async {
      await pump(
        tester,
        state(method: CheckinMethod.cardOrGps, sites: const [office], fix: north(1234)),
        locale: const Locale('ar'),
      );
      expect(find.text('1.1 كم خارج نطاق Centrix Office'), findsOneWidget);
      // existing ar.json value of home.check_out (do not change existing keys)
      expect(
        find.descendant(of: find.byKey(const Key('home.check_button')), matching: find.text('تسجيل الخروج')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('no overflow at 390 × 844: iPhone, photo, waiting, long site name (EN and AR)', (tester) async {
      const longName = Site(
        id: 8,
        name: 'Centrix Plus Head Office — Sharq, Khalid Bin Al Waleed Street',
        lat: 29.3759,
        lng: 47.9774,
        radiusM: 100,
      );
      for (final locale in const [Locale('en'), Locale('ar')]) {
        for (final mode in PunchMode.values) {
          await pump(
            tester,
            state(
              ios: true,
              photo: true,
              waiting: 3,
              mode: mode,
              method: CheckinMethod.anywhere,
              sites: const [longName],
              fix: north(1234),
            ),
            locale: locale,
          );
          expect(tester.takeException(), isNull, reason: '$locale $mode');
        }
      }
    });
  });

  group('Arabic (AppHomeAr)', () {
    testWidgets('right-to-left tap screen', (tester) async {
      await pump(tester, state(waiting: 1), locale: const Locale('ar'));
      expect(Directionality.of(tester.element(find.byType(HomeView))), TextDirection.rtl);
      expect(find.text('مرحباً، Ahmed'), findsOneWidget);
      expect(find.text('قرّب هاتفك من البطاقة'), findsOneWidget);
      expect(find.text('تسجيل واحد بانتظار الإرسال'), findsOneWidget);
      expect(find.text('الموقع جاهز · ±19 م'), findsOneWidget);
      final width = tester.getSize(find.byType(HomeView)).width;
      expect(
        tester.getCenter(find.byKey(const Key('home.settings'))).dx,
        lessThan(width / 2),
        reason: 'header buttons sit on the left in RTL',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('Arabic result screen', (tester) async {
      await pump(
        tester,
        state(
          result: const TapSent(result: 'check_in', message: '', site: 'المكتب الرئيسي'),
        ),
        locale: const Locale('ar'),
      );
      expect(find.text('تم تسجيل الدخول'), findsWidgets);
      expect(find.text('ضمن نطاق البطاقة'), findsOneWidget);
      expect(find.text('تم'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 5));
    });
  });
}
