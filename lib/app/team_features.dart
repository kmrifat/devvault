import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault_core/vault_core.dart';

import '../data/team_vaults.dart';
import '../shared/desktop/desktop_pull_down_button.dart' show DesktopMenuAction;

/// Where the team screens plug in (ADR-0008 §12).
///
/// The screens are in a private package that only official builds contain.
/// This app knows nothing about it but this interface, and is complete
/// without it. What the screens ask for is done, and checked, here and in
/// `vault_core`.
abstract class TeamFeatures {
  const TeamFeatures();

  /// Whether team vaults open at all. Without it, the app keeps what a team
  /// build left in the personal vault and shows none of it.
  bool get isAvailable;

  /// Commands about vaults, under the list in the vault switcher and in the
  /// Vault menu: members, a new team vault, joining one …
  List<DesktopMenuAction> vaultActions(BuildContext context, WidgetRef ref) =>
      const [];

  /// Commands for [item] of the vault in front, in its context menu.
  List<DesktopMenuAction> itemActions(
    BuildContext context,
    WidgetRef ref,
    Item item,
  ) => const [];

  /// Buttons beside what stopped [vault] (`TeamProblem`), such as entering
  /// its storage settings.
  List<Widget> problemActions(
    BuildContext context,
    WidgetRef ref,
    TeamVaultState vault,
  ) => const [];

  /// A strip of its own under the toolbar while a team vault is in front.
  Widget? notice(BuildContext context, WidgetRef ref, TeamVaultState vault) =>
      null;
}

/// The public app: no team features.
class NoTeamFeatures extends TeamFeatures {
  const NoTeamFeatures();

  @override
  bool get isAvailable => false;
}
