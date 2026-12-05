import '../../core/api/api_models.dart';

/// User intents raised by [HomeView]; implemented by the Home screen.
abstract interface class HomeActions {
  void scan();
  void selectAction(PunchAction action);
  void cancelAction();

  /// Check in / Check out button (check-in methods §5.3); null in automatic mode.
  void checkIn(PunchAction? action);

  /// Result screen **Try again** after `face_mismatch` (face check §4.2).
  void retryFace();
  void openHistory();
  void openSettings();
  void allowLocation();
  void openAppSettings();
  void openLocationSettings();
  void openNfcSettings();
  void logIn();
  void dismissResult();
  Future<void> refresh();

  /// Debug builds only: behaves as if the test card had been read.
  void simulateTap();
}
