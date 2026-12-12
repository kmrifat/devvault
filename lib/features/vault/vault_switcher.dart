import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:vault_core/vault_core.dart';

import '../../app/routes.dart';
import '../../data/providers.dart';
import '../../data/team_vaults.dart';
import '../../data/vault_session.dart';
import '../../shared/desktop_ui.dart';
import '../../shared/widgets/app_mark.dart';

/// What a vault is called wherever several are listed.
String vaultLabel(VaultEntry entry) => entry.name ?? 'Personal vault';

/// Puts [vaultId] in front and shows all its items: the list, filters and
/// selection of another vault mean nothing there.
void showVault(BuildContext context, WidgetRef ref, String vaultId) {
  ref.read(vaultSessionProvider.notifier).show(vaultId);
  context.go(Routes.vault());
}

/// The top of the sidebar: which vault is in front and how many items it
/// has. With more than one vault, or something to do with vaults
/// (`TeamFeatures.vaultActions`), it drops a menu to change vaults.
class VaultSwitcher extends ConsumerStatefulWidget {
  const VaultSwitcher({super.key});

  @override
  ConsumerState<VaultSwitcher> createState() => _VaultSwitcherState();
}

class _VaultSwitcherState extends ConsumerState<VaultSwitcher> {
  final _menu = GlobalKey<DesktopContextMenuState>();

  @override
  Widget build(BuildContext context) {
    final colors = context.desktopColors;
    final session = ref.watch(vaultSessionProvider);
    final open = session is Unlocked ? session : null;
    final front = open?.front;
    final vaults = open?.vaults ?? const <VaultEntry>[];
    final count = front?.index.items.length ?? 0;
    final items = '$count ${count == 1 ? 'item' : 'items'}';
    final actions = front == null
        ? const <DesktopMenuAction>[]
        : ref.watch(teamFeaturesProvider).vaultActions(context, ref);
    final hasMenu = vaults.length > 1 || actions.isNotEmpty;

    const padding = EdgeInsets.fromLTRB(16, 4, 16, 12);
    final header = Row(
      spacing: 10,
      children: [
        const AppMark(size: 28),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                front?.name ?? (hasMenu ? 'Personal vault' : 'DevVault'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: DesktopMetrics.bodySize,
                  fontWeight: FontWeight.w600,
                  color: colors.text,
                ),
              ),
              Text(
                switch (front?.vault) {
                  TeamVault(:final members) =>
                    '$items · ${members.members.length} '
                        '${members.members.length == 1 ? 'member' : 'members'}',
                  _ => '$items · this device',
                },
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: DesktopMetrics.secondarySize,
                  color: colors.secondaryText,
                ),
              ),
            ],
          ),
        ),
        if (hasMenu)
          DesktopIcon(
            DesktopSymbol.chevronDown,
            size: 12,
            color: colors.secondaryText,
          ),
      ],
    );
    if (!hasMenu || front == null) {
      return Padding(padding: padding, child: header);
    }

    return Padding(
      padding: padding,
      child: MergeSemantics(
        child: DesktopContextMenu(
          key: _menu,
          actions: [
            for (final vault in vaults)
              DesktopMenuAction(
                // The drawn menus have no icons, so the mark is in the text.
                DesktopNativeMenu.usedIn(context) || vault.id != front.id
                    ? vaultLabel(vault)
                    : '${vaultLabel(vault)} ✓',
                () => showVault(context, ref, vault.id),
                macSymbol: vault.id == front.id ? 'checkmark' : null,
              ),
            ...actions,
          ],
          child: Semantics(
            button: true,
            label: 'Vault: ${vaultLabel(front)}. Change vault',
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _menu.currentState?.openBelow(),
              child: header,
            ),
          ),
        ),
      ),
    );
  }
}

/// Under the toolbar, for a team vault: what stopped its sync, or why it
/// can't be edited. Nothing for the personal vault.
class VaultStrip extends ConsumerWidget {
  const VaultStrip({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(vaultSessionProvider);
    if (session is! Unlocked || session.front.isPersonal) {
      return const SizedBox.shrink();
    }
    final state = ref
        .watch(teamVaultsProvider)
        .where((v) => v.vaultId == session.front.id)
        .firstOrNull;
    final text = state?.problem?.message ?? ref.watch(frontEditBlockProvider);
    final features = ref.watch(teamFeaturesProvider);
    final notice = state == null ? null : features.notice(context, ref, state);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (text != null)
          DesktopStrip(
            text: text,
            actions: state?.problem == null
                ? const []
                : features.problemActions(context, ref, state!),
          ),
        ?notice,
      ],
    );
  }
}
