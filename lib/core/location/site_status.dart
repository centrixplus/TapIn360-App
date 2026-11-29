import 'dart:math' as math;

import '../api/api_models.dart';
import 'gps_fix.dart';

/// Same constants as the server (nfc_attendance `nfc_api.py`).
const earthRadiusM = 6371008.8;
const accuracyCapM = 50.0;

double haversineM(double lat1, double lng1, double lat2, double lng2) {
  double rad(double degrees) => degrees * math.pi / 180;
  final phi1 = rad(lat1);
  final phi2 = rad(lat2);
  final dPhi = phi2 - phi1;
  final dLambda = rad(lng2 - lng1);
  final a =
      math.pow(math.sin(dPhi / 2), 2) + math.cos(phi1) * math.cos(phi2) * math.pow(math.sin(dLambda / 2), 2);
  return 2 * earthRadiusM * math.asin(math.sqrt(math.min(1.0, a.toDouble())));
}

/// Where the phone is, for the Home status line (check-in methods spec §5.2).
sealed class SiteStatus {
  const SiteStatus();
}

/// Inside [site]'s radius: the button records this site.
final class SiteAt extends SiteStatus {
  const SiteAt(this.site);
  final Site site;
}

/// Card or GPS, outside every site: [site] is the one whose area is nearest, [distanceM] how far
/// outside that area (distance minus radius).
final class SiteNear extends SiteStatus {
  const SiteNear(this.site, this.distanceM);
  final Site site;
  final double distanceM;
}

/// Anywhere outside every site (or Card or GPS with no site at all): [site] is the one whose area
/// is nearest and [distanceM] how far outside it; both null when the company has none.
final class SiteOutside extends SiteStatus {
  const SiteOutside(this.site, this.distanceM);
  final Site? site;
  final double? distanceM;
}

/// No fresh GPS fix yet.
final class SiteNoFix extends SiteStatus {
  const SiteNoFix();
}

/// Location permission or service off (the location banner explains).
final class SiteLocationOff extends SiteStatus {
  const SiteLocationOff();
}

/// The server's rule (`_nfc_button_place`): inside = distance ≤ radius + min(accuracy, 50 m); among
/// the sites holding the phone the nearest wins; outside every site the site whose AREA is nearest is
/// named, with how far outside it (distance − radius; owner, device test 2026-11-28).
/// Equal distances (sites on the same point): the lower id, like the server.
SiteStatus siteStatusOf({
  required CheckinMethod method,
  required List<Site> sites,
  required GpsFix? fix,
  required bool locationOff,
}) {
  if (locationOff) return const SiteLocationOff();
  if (fix == null) return const SiteNoFix();
  final allowance = math.min(fix.accuracyM, accuracyCapM);
  bool nearer(double distance, Site site, double? bestM, Site? best) =>
      bestM == null || distance < bestM || (distance == bestM && site.id < best!.id);
  Site? nearest;
  double? nearestM;
  Site? inside;
  double? insideM;
  for (final site in sites) {
    final distance = haversineM(site.lat, site.lng, fix.lat, fix.lng);
    final outsideM = math.max(0.0, distance - site.radiusM);
    if (nearer(outsideM, site, nearestM, nearest)) {
      nearest = site;
      nearestM = outsideM;
    }
    if (distance <= site.radiusM + allowance && nearer(distance, site, insideM, inside)) {
      inside = site;
      insideM = distance;
    }
  }
  if (inside != null) return SiteAt(inside);
  if (method == CheckinMethod.cardOrGps && nearest != null) return SiteNear(nearest, nearestM!);
  return SiteOutside(nearest, nearestM);
}

/// Translation key and number for a distance: under 1,000 m "350 m", from 1 km "1.2 km".
({String key, String n}) distanceParts(double meters) {
  final rounded = meters.round();
  return rounded < 1000
      ? (key: 'home.distance_m', n: '$rounded')
      : (key: 'home.distance_km', n: (meters / 1000).toStringAsFixed(1));
}
