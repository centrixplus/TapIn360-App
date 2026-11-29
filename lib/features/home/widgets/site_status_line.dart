import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../../app/tokens.dart';
import '../../../core/api/api_models.dart';
import '../../../core/location/site_status.dart';
import '../../common/tapin_widgets.dart';
import '../home_state.dart';

/// "At Centrix Office" / "1.2 km from Centrix Office" / "Outside sites · …" / "Finding your location…"
/// under the status card (check-in methods §5.3). Nothing while location is off (the banner says why).
/// Card or GPS in a company without any site: "no sites yet" (the server would answer `no_sites`).
class SiteStatusLine extends StatelessWidget {
  const SiteStatusLine({super.key, required this.state});

  final HomeState state;

  @override
  Widget build(BuildContext context) {
    final noSites = state.checkinMethod == CheckinMethod.cardOrGps && state.sites.isEmpty;
    final (text, color, icon) = noSites
        ? ('home.site_none'.tr(), TapInColors.warning, Icons.info_outline_rounded)
        : switch (state.siteStatus) {
            SiteAt(:final site) => (
              'home.site_at'.tr(namedArgs: {'site': site.name}),
              TapInColors.successStrong,
              Icons.where_to_vote_rounded,
            ),
            SiteNear(:final site, :final distanceM) => (
              'home.site_near'.tr(namedArgs: {'distance': distanceLabel(distanceM), 'site': site.name}),
              TapInColors.warning,
              Icons.near_me_outlined,
            ),
            SiteOutside(site: final site?, distanceM: final distance?) => (
              'home.site_outside'.tr(namedArgs: {'distance': distanceLabel(distance), 'site': site.name}),
              TapInColors.inkMuted,
              Icons.public_rounded,
            ),
            SiteOutside() => ('home.site_outside_none'.tr(), TapInColors.inkMuted, Icons.public_rounded),
            SiteNoFix() => ('home.site_finding'.tr(), TapInColors.inkMuted, Icons.location_searching_rounded),
            SiteLocationOff() => (null, TapInColors.inkMuted, Icons.location_off_outlined),
          };
    if (text == null) return const SizedBox.shrink();
    return Row(
      key: const Key('home.site_status'),
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TapInText.bodySmall(arabic: isArabic(context)).copyWith(color: color),
          ),
        ),
      ],
    );
  }
}

/// "350 m" / "1.2 km" (Arabic «350 م» / «1.2 كم»).
String distanceLabel(double meters) {
  final parts = distanceParts(meters);
  return parts.key.tr(namedArgs: {'n': parts.n});
}
