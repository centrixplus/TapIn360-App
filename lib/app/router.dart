import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/session/session.dart';
import '../features/company/company_screen.dart';
import '../features/face/face_registration_screen.dart';
import '../features/history/history_screen.dart';
import '../features/home/home_screen.dart';
import '../features/login/login_screen.dart';
import '../features/settings/settings_screen.dart';
import '../features/setup/server_setup_screen.dart';
import 'providers.dart';

abstract final class Routes {
  static const company = '/company';
  static const customServer = '/company/custom';
  static const login = '/login';
  static const home = '/home';
  static const history = '/home/history';
  static const settings = '/home/settings';
  static const face = '/face';
}

/// Where the router sends [session] at [location] (null: stay). Company (or custom server) →
/// Login → Home; while face check needs a face, the registration flow instead of everything
/// else (face check §4.1). The flow leaves by itself ("Face registered" → Continue), so
/// `/face` stays open once the face is registered.
String? redirectFor(Session session, String location) {
  if (!session.hasServer) return location.startsWith(Routes.company) ? null : Routes.company;
  if (!session.isLoggedIn) return location == Routes.login ? null : Routes.login;
  if (session.needsFaceRegistration) return location == Routes.face ? null : Routes.face;
  if (location.startsWith(Routes.company) || location == Routes.login) return Routes.home;
  return null;
}

/// Company (or custom server) → Login → Home. A 401, logout or "Change
/// company" moves back automatically.
final routerProvider = Provider<GoRouter>((ref) {
  final refresh = ValueNotifier(0);
  ref.listen<Session>(sessionProvider, (previous, next) {
    if (previous?.isLoggedIn != next.isLoggedIn ||
        previous?.hasServer != next.hasServer ||
        previous?.needsFaceRegistration != next.needsFaceRegistration) {
      refresh.value++;
    }
  });
  ref.onDispose(refresh.dispose);

  return GoRouter(
    initialLocation: Routes.home,
    refreshListenable: refresh,
    redirect: (context, state) => redirectFor(ref.read(sessionProvider), state.matchedLocation),
    routes: [
      GoRoute(
        path: Routes.company,
        builder: (_, _) => const CompanyScreen(),
        routes: [GoRoute(path: 'custom', builder: (_, _) => const ServerSetupScreen())],
      ),
      GoRoute(path: Routes.login, builder: (_, _) => const LoginScreen()),
      GoRoute(
        path: Routes.face,
        builder: (context, _) => FaceRegistrationScreen(onDone: () => context.go(Routes.home)),
      ),
      GoRoute(
        path: Routes.home,
        builder: (_, _) => const HomeScreen(),
        routes: [
          GoRoute(path: 'history', builder: (_, _) => const HistoryScreen()),
          GoRoute(path: 'settings', builder: (_, _) => const SettingsScreen()),
        ],
      ),
    ],
  );
});
