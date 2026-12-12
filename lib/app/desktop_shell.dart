import 'package:flutter/material.dart' show Scaffold, VerticalDivider;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:vault_core/vault_core.dart' show VaultIndex;

import '../core/shortcuts.dart';
import '../data/providers.dart'
    show clockProvider, deviceIdProvider, settingsProvider;
import '../data/sync_controller.dart';
import '../data/team_vaults.dart';
import '../data/vault_filter.dart';
import '../data/vault_session.dart';
import '../features/expiry/desktop_expiry_table.dart';
import '../features/expiry/expiry_screen.dart' show ExpiryGroups;
import '../features/import/drop_import.dart';
import '../features/search/quick_open.dart';
import '../features/sync/desktop_sync_status.dart';
import '../features/updates/update_strip.dart';
import '../features/vault/desktop_inspector.dart' show itemHistory;
import '../features/vault/vault_actions.dart';
import '../features/vault/vault_switcher.dart';
import '../features/vault/vault_heading.dart';
import '../features/vault/vault_sidebar.dart';
import '../shared/desktop_ui.dart';
import 'desktop_commands.dart';
import 'routes.dart';

/// The desktop window (design frame N03): the source list down the left,
/// and beside it a toolbar (title, Import, New, search, sync, Lock) over
/// the selected branch, with a status bar along the bottom.
///
/// The shell branches are Vault, Expiry and Settings, in that order; the
/// sidebar links into them by location rather than branch index.
///
/// Keyboard: ⌘F (Ctrl+F) focuses search, ⌘K (Ctrl+K) opens quick-open,
/// ⌘I imports, ⌘N adds an item, ⌘R syncs now. On macOS the menu bar
/// handles these keys; the window binds the commands it runs.
class DesktopShell extends ConsumerStatefulWidget {
  const DesktopShell({
    super.key,
    required this.navigationShell,
    required this.uri,
  });

  final StatefulNavigationShell navigationShell;

  /// The current location, which the sidebar and search reflect.
  final Uri uri;

  @override
  ConsumerState<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends ConsumerState<DesktopShell> {
  final _searchFocus = FocusNode(debugLabel: 'vault search');
  bool _quickOpenShowing = false;

  @override
  void initState() {
    super.initState();
    // A global handler rather than Shortcuts: it works wherever focus is,
    // including nowhere after a click on empty space.
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  DesktopCommands? _commands;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final commands = DesktopCommands.maybeOf(context);
    if (commands == _commands) return;
    _commands?.unbind();
    _commands = commands
      ?..bind(
        find: _inFront(_find),
        newItem: _inFront(_newItem),
        newSecureNote: _inFront(_newSecureNote),
        importFile: _inFront(() => openImport(context)),
        quickOpen: _inFront(_quickOpen),
      );
  }

  /// [action], run only while the window is in front: not under a dialog
  /// or another screen.
  VoidCallback _inFront(VoidCallback action) => () {
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) action();
  };

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _commands?.unbind();
    _searchFocus.dispose();
    super.dispose();
  }

  /// To the search field; from Settings, whose toolbar has none (P7-05),
  /// back to the vault first.
  void _find() {
    final section = ShellSection.values[widget.navigationShell.currentIndex];
    if (section == ShellSection.settings) {
      context.go(Routes.vault());
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _searchFocus.requestFocus(),
      );
      return;
    }
    _searchFocus.requestFocus();
  }

  /// A new item where the user is looking: in the selected app, platform,
  /// environment or tag.
  void _newItem() => createItem(
    context,
    ShellSection.values[widget.navigationShell.currentIndex] ==
            ShellSection.vault
        ? VaultFilter.fromUri(widget.uri)
        : const VaultFilter(),
  );

  /// A new secure note where the user is looking, as [_newItem].
  void _newSecureNote() => createSecureNote(
    context,
    ShellSection.values[widget.navigationShell.currentIndex] ==
            ShellSection.vault
        ? VaultFilter.fromUri(widget.uri)
        : const VaultFilter(),
  );

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted) return false;
    // The macOS menu bar owns these keys there.
    if (platformMenusActive(context)) return false;
    // Not while a dialog or another screen is on top.
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final keyboard = HardwareKeyboard.instance;
    if (!(keyboard.isMetaPressed || keyboard.isControlPressed) ||
        keyboard.isAltPressed) {
      return false;
    }
    if (keyboard.isShiftPressed) {
      if (event.logicalKey != LogicalKeyboardKey.keyN) return false;
      _newSecureNote();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyF) {
      _find();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyK) {
      _quickOpen();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyI) {
      openImport(context);
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyN) {
      _newItem();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyR &&
        ref.read(frontSyncStatusProvider) is! SyncOff) {
      syncFrontNow(ref);
      return true;
    }
    return false;
  }

  Future<void> _quickOpen() async {
    if (_quickOpenShowing) return;
    _quickOpenShowing = true;
    try {
      final id = await showQuickOpen(context);
      if (id != null && mounted) context.go(Routes.vault(item: id));
    } finally {
      _quickOpenShowing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.desktopColors;
    final section = ShellSection.values[widget.navigationShell.currentIndex];
    final uri = widget.uri;
    return Scaffold(
      backgroundColor: colors.window,
      body: ImportDropTarget(
        child: DesktopWindow(
          sidebarBuilder: (context) => VaultSidebar(section: section, uri: uri),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ShellToolbar(
                section: section,
                uri: uri,
                searchFocus: _searchFocus,
              ),
              const UpdateStrip(),
              const VaultStrip(),
              Expanded(child: widget.navigationShell),
              ShellStatusBar(section: section, uri: uri),
            ],
          ),
        ),
      ),
    );
  }
}

/// What the toolbar and status bar say about the current list: its title,
/// the path to it, and how many items it holds (null outside the vault).
({String title, String path, int? count}) _describe(
  ShellSection section,
  Uri uri,
  VaultIndex? index,
) {
  switch (section) {
    case ShellSection.expiry:
      return (
        title: 'Expiry',
        path: 'Every date is from a file or from you',
        count: null,
      );
    case ShellSection.settings:
      return (title: 'Settings', path: '', count: null);
    case ShellSection.vault:
      final filter = VaultFilter.fromUri(uri);
      if (index == null) return (title: 'All items', path: '', count: null);
      final heading = vaultHeading(filter, index.apps);
      return (
        title: heading.title,
        path: heading.path.join(' › '),
        count: filter.view == VaultView.quarantine
            ? index.quarantined.length
            : filter.apply(index).length,
      );
  }
}

String _items(int count) => count == 1 ? '1 item' : '$count items';

/// The window's unified toolbar: the list's title, path and count, Import
/// and New, search (⌘F), the sync status and Lock.
class ShellToolbar extends ConsumerStatefulWidget {
  const ShellToolbar({
    super.key,
    required this.section,
    required this.uri,
    required this.searchFocus,
  });

  final ShellSection section;
  final Uri uri;
  final FocusNode searchFocus;

  @override
  ConsumerState<ShellToolbar> createState() => _ToolbarState();
}

class _ToolbarState extends ConsumerState<ShellToolbar> {
  /// New's menu: everything you can create.
  final _newMenu = GlobalKey<DesktopContextMenuState>();

  late final _search = TextEditingController(text: _query ?? '');

  String? get _query => widget.section == ShellSection.vault
      ? VaultFilter.fromUri(widget.uri).q
      : null;

  @override
  void didUpdateWidget(ShellToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Follow the location (back, forward, a sidebar link) unless it already
    // says what the field does.
    final query = _query ?? '';
    if (query.trim() != _search.text.trim()) _search.text = query;
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  VaultFilter get _filter => widget.section == ShellSection.vault
      ? VaultFilter.fromUri(widget.uri)
      : const VaultFilter();

  /// Searches within the current filter; from Expiry or Settings it
  /// searches the whole vault.
  void _onSearch(String text) {
    final item = widget.section == ShellSection.vault
        ? widget.uri.queryParameters['item']
        : null;
    context.go(_filter.withQuery(text).location(item: item));
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.desktopColors;
    final session = ref.watch(vaultSessionProvider);
    final index = session is Unlocked ? session.index : null;
    final about = _describe(widget.section, widget.uri, index);
    final settings = widget.section == ShellSection.settings;
    final canEdit = ref.watch(frontEditBlockProvider) == null;
    final count = about.count;
    final subtitle = [
      if (about.path.isNotEmpty) about.path,
      if (count != null) _items(count),
    ].join(' · ');
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.toolbar,
        border: Border(bottom: BorderSide(color: colors.separator, width: 0.5)),
      ),
      child: SizedBox(
        height: DesktopMetrics.toolbarHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            spacing: 6,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 140, maxWidth: 240),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      about.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: DesktopMetrics.bodySize,
                        fontWeight: FontWeight.w600,
                        color: colors.text,
                      ),
                    ),
                    if (subtitle.isNotEmpty)
                      Text(
                        subtitle,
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
              // Settings has its own toolbar: its title, the sync status
              // and Lock; none of the vault's tools, which do nothing there
              // (P7-05).
              if (!settings) ...[
                const SizedBox(width: 8),
                if (canEdit) ...[
                  // Labelled, so the two ways in are easy to find (P7-02).
                  DesktopButton(
                    label: 'Import',
                    icon: DesktopSymbol.importFile,
                    onPressed: () => openImport(context),
                  ),
                  // One node for screen readers: the button "New", with its
                  // menu's commands as actions.
                  MergeSemantics(
                    child: DesktopContextMenu(
                      key: _newMenu,
                      actions: [
                        DesktopMenuAction(
                          'Item…',
                          macSymbol: 'doc.badge.plus',
                          () => createItem(context, _filter),
                        ),
                        DesktopMenuAction(
                          'Secure note…',
                          macSymbol: 'note.text.badge.plus',
                          () => createSecureNote(context, _filter),
                        ),
                        DesktopMenuAction(
                          'App…',
                          macSymbol: 'plus.app',
                          () => createApp(context),
                          startsGroup: true,
                        ),
                        DesktopMenuAction(
                          'Organization…',
                          macSymbol: 'building.2',
                          () => createOrganization(context, ref),
                        ),
                      ],
                      child: DesktopButton(
                        label: 'New',
                        icon: DesktopSymbol.add,
                        kind: DesktopButtonKind.primary,
                        menu: true,
                        onPressed: () => _newMenu.currentState?.openBelow(),
                      ),
                    ),
                  ),
                ],
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 320),
                      child: DesktopSearchField(
                        controller: _search,
                        focusNode: widget.searchFocus,
                        placeholder: 'Search items, key IDs, fingerprints',
                        onChanged: _onSearch,
                      ),
                    ),
                  ),
                ),
              ] else
                const Spacer(),
              const DesktopSyncStatus(),
              DesktopIconButton(
                symbol: DesktopSymbol.lock,
                tooltip: 'Lock now (${shortcutLabel('L')})',
                size: DesktopMetrics.toolbarIconSize,
                onPressed: () => ref.read(vaultSessionProvider.notifier).lock(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The window's status bar: how many items the list holds, when the
/// selected item was created and changed (and on which device), and that
/// the vault is end-to-end encrypted. On Expiry (N06) it counts dated and
/// undated items instead, and says whether reminders are on.
class ShellStatusBar extends ConsumerWidget {
  const ShellStatusBar({super.key, required this.section, required this.uri});

  final ShellSection section;
  final Uri uri;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = context.desktopColors;
    final session = ref.watch(vaultSessionProvider);
    final index = session is Unlocked ? session.index : null;
    final expiry = section == ShellSection.expiry;
    final String? summary;
    if (expiry) {
      summary = index == null
          ? null
          : DesktopExpiryTable.status(
              ExpiryGroups(index.all, ref.watch(clockProvider)()),
              onlyExpired: uri.queryParameters['show'] == 'expired',
            );
    } else {
      final count = _describe(section, uri, index).count;
      summary = count == null ? null : _items(count);
    }
    final itemId = section == ShellSection.vault
        ? uri.queryParameters['item']
        : null;
    final item = itemId == null ? null : index?.items[itemId];
    final thisDevice = ref.watch(deviceIdProvider);
    final style = TextStyle(
      fontSize: DesktopMetrics.secondarySize,
      color: colors.secondaryText,
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.bar,
        border: Border(top: BorderSide(color: colors.separator, width: 0.5)),
      ),
      child: SizedBox(
        height: DesktopMetrics.statusBarHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              if (summary != null) Text(summary, style: style),
              // The selected item's history, right-aligned beside the
              // encryption note (as in N03).
              Expanded(
                child: item == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(left: 12, right: 24),
                        child: Text(
                          itemHistory(
                            item,
                            onThisDevice: item.deviceId == thisDevice,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: style,
                        ),
                      ),
              ),
              if (expiry) ...[
                DesktopIcon(DesktopSymbol.reminders, size: 10),
                const SizedBox(width: 5),
                Text(
                  DesktopExpiryTable.reminders(
                    on: ref.watch(
                      settingsProvider.select((s) => s.expiryReminders),
                    ),
                  ),
                  style: style,
                ),
              ] else ...[
                Text('End-to-end encrypted', style: style),
                const SizedBox(width: 5),
                DesktopIcon(DesktopSymbol.lock, size: 10),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The vault branch on desktop: the item table and the inspector side by
/// side.
class VaultPanes extends StatelessWidget {
  const VaultPanes({super.key, required this.list, required this.detail});

  final Widget list;
  final Widget detail;

  @override
  Widget build(BuildContext context) {
    final colors = context.desktopColors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(width: DesktopMetrics.tableWidth, child: list),
        VerticalDivider(width: 1, thickness: 0.5, color: colors.separator),
        Expanded(child: detail),
      ],
    );
  }
}
