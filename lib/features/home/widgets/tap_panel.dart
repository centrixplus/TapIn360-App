import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:nfc_manager/nfc_manager.dart' show NfcAvailability;

import '../../../app/tokens.dart';
import '../../../core/api/api_models.dart';
import '../../common/nfc_motif.dart';
import '../../common/tapin_widgets.dart';
import '../home_actions.dart';
import '../home_state.dart';

/// The big tap card: NFC motif, instruction, and the iPhone **Scan card** or
/// manual **Check in** / **Check out** buttons; for Card or GPS / Anywhere the
/// **Check in** / **Check out** button (check-in methods §5.3).
class TapPanel extends StatelessWidget {
  const TapPanel({super.key, required this.state, required this.actions});

  final HomeState state;
  final HomeActions actions;

  @override
  Widget build(BuildContext context) {
    final arabic = isArabic(context);
    final (title, detail) = _texts();
    final enabled = !state.blocked;
    Widget motif = NfcMotifBadge(enabled: enabled);
    if (kDebugMode && enabled) {
      // Debug builds: long-press = simulated card read (no physical card needed).
      motif = GestureDetector(key: const Key('home.motif'), onLongPress: actions.simulateTap, child: motif);
    }
    return TapInCard(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          motif,
          const SizedBox(height: 20),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TapInText.heading(arabic: arabic),
          ),
          if (detail != null) ...[
            const SizedBox(height: 6),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: TapInText.bodySmall(arabic: arabic).copyWith(fontSize: 15, color: TapInColors.inkMuted),
            ),
          ],
          if (state.processing) ...[const SizedBox(height: 20), const LinearProgressIndicator()],
          ..._buttons(),
        ],
      ),
    );
  }

  (String, String?) _texts() {
    if (state.blocked) return ('home.paused'.tr(), null);
    if (state.processing) return ('home.processing'.tr(), null);
    final photo = state.photoRequired;
    if (state.usesButton) {
      return ('home.gps_title'.tr(), photo ? 'home.gps_detail_photo'.tr() : 'home.gps_detail'.tr());
    }
    if (state.punchMode == PunchMode.manual) {
      return switch (state.selectedAction) {
        PunchAction.checkIn => (state.isIos ? 'home.selected_in_ios'.tr() : 'home.selected_in'.tr(), null),
        PunchAction.checkOut => (state.isIos ? 'home.selected_out_ios'.tr() : 'home.selected_out'.tr(), null),
        _ => ('home.manual_title'.tr(), 'home.manual_detail'.tr()),
      };
    }
    if (state.isIos) {
      return ('home.ios_title'.tr(), photo ? 'home.ios_detail_photo'.tr() : 'home.ios_detail'.tr());
    }
    return ('home.hold_card'.tr(), photo ? 'home.hold_detail_photo'.tr() : 'home.hold_detail'.tr());
  }

  List<Widget> _buttons() {
    if (state.blocked || state.processing) return const [];
    if (state.usesButton) return _checkInButtons();
    final manual = state.punchMode == PunchMode.manual;
    final selected = state.selectedAction;
    return [
      if (manual) ...[
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: _ActionButton(
                label: 'home.check_in'.tr(),
                icon: Icons.login_rounded,
                selected: selected == PunchAction.checkIn,
                onPressed: () => actions.selectAction(PunchAction.checkIn),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _ActionButton(
                label: 'home.check_out'.tr(),
                icon: Icons.logout_rounded,
                selected: selected == PunchAction.checkOut,
                onPressed: () => actions.selectAction(PunchAction.checkOut),
              ),
            ),
          ],
        ),
      ],
      if (state.isIos && (!manual || selected != null)) ...[
        const SizedBox(height: 20),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            key: const Key('home.scan'),
            onPressed: actions.scan,
            icon: const Icon(Icons.contactless_rounded),
            label: Text('home.scan_card'.tr()),
          ),
        ),
      ],
      if (manual && selected != null)
        TextButton(onPressed: actions.cancelAction, child: Text('common.cancel'.tr())),
    ];
  }

  /// Card or GPS / Anywhere: Check in / Check out (automatic: one button labelled from the status;
  /// manual: both, the expected one filled). iPhone in automatic mode keeps Scan card as a
  /// secondary button.
  List<Widget> _checkInButtons() {
    VoidCallback? press(PunchAction? action) => state.buttonEnabled ? () => actions.checkIn(action) : null;
    final manual = state.punchMode == PunchMode.manual;
    final checkedIn = state.statusKind == StatusKind.checkedIn;
    Widget manualButton(PunchAction action, {required bool primary}) {
      final key = Key(action == PunchAction.checkIn ? 'home.check_in_button' : 'home.check_out_button');
      final onPressed = press(action);
      final icon = Icon(action == PunchAction.checkIn ? Icons.login_rounded : Icons.logout_rounded);
      final label = Text(action == PunchAction.checkIn ? 'home.check_in'.tr() : 'home.check_out'.tr());
      return primary
          ? FilledButton.icon(key: key, onPressed: onPressed, icon: icon, label: label)
          : OutlinedButton.icon(key: key, onPressed: onPressed, icon: icon, label: label);
    }

    return [
      const SizedBox(height: 20),
      if (manual)
        Row(
          children: [
            Expanded(child: manualButton(PunchAction.checkIn, primary: !checkedIn)),
            const SizedBox(width: 12),
            Expanded(child: manualButton(PunchAction.checkOut, primary: checkedIn)),
          ],
        )
      else
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            key: const Key('home.check_button'),
            onPressed: press(null),
            icon: Icon(switch (state.statusKind) {
              StatusKind.checkedIn => Icons.logout_rounded,
              StatusKind.checkedOut => Icons.login_rounded,
              StatusKind.loading || StatusKind.unavailable => Icons.swap_horiz_rounded,
            }),
            // Status not known yet (e.g. started offline): the server decides (action auto).
            label: Text(switch (state.statusKind) {
              StatusKind.checkedIn => 'home.check_out'.tr(),
              StatusKind.checkedOut => 'home.check_in'.tr(),
              StatusKind.loading || StatusKind.unavailable => 'home.check_in_out'.tr(),
            }),
          ),
        ),
      // Not on an iPad or an iPhone without NFC (the button is usable there, Scan card is not).
      if (state.isIos && !manual && state.nfc != NfcAvailability.unsupported) ...[
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            key: const Key('home.scan'),
            onPressed: actions.scan,
            icon: const Icon(Icons.contactless_rounded),
            label: Text('home.scan_card'.tr()),
          ),
        ),
      ],
    ];
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onPressed,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final child = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 20),
        const SizedBox(width: 8),
        Flexible(child: Text(label)),
      ],
    );
    return selected
        ? FilledButton(onPressed: onPressed, child: child)
        : OutlinedButton(onPressed: onPressed, child: child);
  }
}
