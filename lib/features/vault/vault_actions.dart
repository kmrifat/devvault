import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:vault_core/vault_core.dart';

import '../../app/routes.dart';
import '../../data/vault_filter.dart';
import '../../data/vault_session.dart';
import '../../shared/ui.dart';
import '../app_editor/app_editor.dart';
import '../export/export_attachment.dart';
import '../import/import_dialog.dart';
import '../item_editor/item_editor.dart';
import 'organization_sheet.dart';

/// Whether the vault in front can be edited; says why not when it can't.
/// Everything that changes the vault starts here, whichever button, menu,
/// key or drop asked for it.
bool canEditFront(BuildContext context) {
  final reason = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(frontEditBlockProvider);
  if (reason == null) return true;
  showAppToast(
    context,
    BCToastData(title: 'This vault is read-only', description: reason),
  );
  return false;
}

/// Opens the import dialog (design frame D04) for files the user chooses.
Future<void> openImport(BuildContext context) async {
  if (canEditFront(context)) await showImportDialog(context);
}

/// Swaps [item]'s file for a new one, keeping the item (P4-04).
Future<void> replaceFile(BuildContext context, Item item) async {
  if (canEditFront(context)) await showReplaceFileDialog(context, item);
}

/// Saves [attachment] of [item] to a file the user picks, byte for byte
/// (P1-19, [exportAttachment]).
Future<void> exportFile(
  BuildContext context,
  WidgetRef ref,
  Item item,
  Attachment attachment,
) => exportAttachment(context, ref, item, attachment);

/// Opens the form for a new item of [type], placed where [filter] is
/// looking (or in [app], when given), and selects it once saved.
Future<void> createItem(
  BuildContext context,
  VaultFilter filter, {
  String? app,
  ItemType type = ItemType.genericSecret,
}) async {
  if (!canEditFront(context)) return;
  String? place(String? value) => value == VaultFilter.none ? null : value;
  final id = await showItemEditor(
    context,
    type: type,
    app: app ?? place(filter.app),
    platform: place(filter.platform),
    env: place(filter.env),
  );
  if (id != null && context.mounted) context.go(filter.location(item: id));
}

/// Opens the form for a new secure note, placed as [createItem] places an
/// item.
Future<void> createSecureNote(
  BuildContext context,
  VaultFilter filter, {
  String? app,
}) => createItem(context, filter, app: app, type: ItemType.secureNote);

/// Opens the form for [item].
Future<void> editItem(BuildContext context, Item item) async {
  if (canEditFront(context)) await showItemEditor(context, item: item);
}

/// Asks, then deletes [item] and clears the selection.
Future<void> deleteItem(BuildContext context, WidgetRef ref, Item item) async {
  if (!canEditFront(context)) return;
  final confirmed = await showConfirmDialog(
    context,
    title: 'Delete “${item.title}”?',
    message: item.attachments.isEmpty
        ? 'It will be removed from this vault, and from your other devices '
              'when they sync.'
        : 'It and its files will be removed from this vault, and from your '
              'other devices when they sync.',
    confirmLabel: 'Delete',
    destructive: true,
  );
  if (!confirmed || !context.mounted) return;
  final location = GoRouterState.of(context).uri;
  await ref.read(vaultSessionProvider.notifier).deleteItem(item.id);
  if (!context.mounted) return;
  context.go(VaultFilter.fromUri(location).location());
  showAppToast(
    context,
    BCToastData(
      title: '“${item.title}” deleted',
      variant: BCToastVariant.success,
    ),
  );
}

/// Opens the form for a new app, in [organization] when started from one,
/// and shows it once saved.
Future<void> createApp(BuildContext context, {String? organization}) async {
  if (!canEditFront(context)) return;
  final id = await showAppEditor(context, organization: organization);
  if (id != null && context.mounted) context.go(Routes.vault(app: id));
}

/// Opens the form for [app].
Future<void> editApp(BuildContext context, AppRecord app) async {
  if (canEditFront(context)) await showAppEditor(context, app: app);
}

/// Asks, then deletes [app]. Its [itemCount] items stay in the vault,
/// under "No app".
Future<void> deleteApp(
  BuildContext context,
  WidgetRef ref,
  AppRecord app, {
  required int itemCount,
}) async {
  if (!canEditFront(context)) return;
  final confirmed = await showConfirmDialog(
    context,
    title: 'Delete “${app.name}”?',
    message: itemCount == 0
        ? 'The app is removed from this vault.'
        : 'The app is removed, but its ${itemCount == 1 ? 'item stays' : '$itemCount items stay'} '
              'in the vault under “No app”.',
    confirmLabel: 'Delete app',
    destructive: true,
  );
  if (!confirmed || !context.mounted) return;
  await ref.read(vaultSessionProvider.notifier).deleteApp(app.id);
  if (!context.mounted) return;
  context.go(Routes.vault());
  showAppToast(
    context,
    BCToastData(
      title: '“${app.name}” deleted',
      variant: BCToastVariant.success,
    ),
  );
}

/// Moves [item] to [place] in the tree (dropped on a sidebar row), with
/// Undo in the toast. Nothing else about the item changes.
Future<void> moveItem(
  BuildContext context,
  WidgetRef ref,
  Item item,
  TreePlace place,
) async {
  if (!canEditFront(context)) return;
  final session = ref.read(vaultSessionProvider);
  if (session is! Unlocked) return;
  // As stored now: a sync may have changed it since the drag began.
  final current = session.index.items[item.id];
  if (current == null || current.isReadOnly) return;
  if (place.holds(current, session.index)) return;
  final notifier = ref.read(vaultSessionProvider.notifier);
  final from = TreePlace.of(current);
  final to = place.label(session.index);
  final saved = await notifier.saveItem(place.applyTo(current));
  if (!context.mounted) return;
  showAppToast(
    context,
    BCToastData(
      title: '“${current.title}” moved to $to',
      variant: BCToastVariant.success,
      actionLabel: 'Undo',
      onAction: () async {
        final current = ref.read(vaultSessionProvider);
        final now = current is Unlocked ? current.index.items[saved.id] : null;
        if (now != null) await notifier.saveItem(from.applyTo(now));
      },
    ),
  );
}

/// Moves [app] into [organization], or out of its own when null
/// ("Personal"), with Undo in the toast.
Future<void> moveApp(
  BuildContext context,
  WidgetRef ref,
  AppRecord app,
  String? organization,
) async {
  if (!canEditFront(context)) return;
  final session = ref.read(vaultSessionProvider);
  if (session is! Unlocked) return;
  // As stored now: a sync may have changed it since the drag began.
  final current = session.index.apps[app.id];
  if (current == null || current.organization == organization) return;
  final notifier = ref.read(vaultSessionProvider.notifier);
  final from = current.organization;
  // An empty string clears it.
  final saved = await notifier.saveApp(
    current.copyWith(organization: organization ?? ''),
  );
  if (!context.mounted) return;
  showAppToast(
    context,
    BCToastData(
      title: organization == null
          ? '“${current.name}” moved out of $from'
          : '“${current.name}” moved to $organization',
      variant: BCToastVariant.success,
      actionLabel: 'Undo',
      onAction: () async {
        final current = ref.read(vaultSessionProvider);
        final now = current is Unlocked ? current.index.apps[saved.id] : null;
        if (now != null) {
          await notifier.saveApp(now.copyWith(organization: from ?? ''));
        }
      },
    ),
  );
}

/// Opens [organization] in the organization sheet: a new name renames it
/// (its records and every app that names it; a name another organization
/// already has merges the two), and its notes are saved as edited.
Future<void> editOrganization(
  BuildContext context,
  WidgetRef ref,
  String organization,
) async {
  if (!canEditFront(context)) return;
  final session = ref.read(vaultSessionProvider);
  if (session is! Unlocked) return;
  final before = organizationNotes(session.index, organization) ?? '';
  final draft = await showOrganizationSheet(
    context,
    organization: organization,
    notes: before,
  );
  if (draft == null || !context.mounted) return;
  if (ref.read(vaultSessionProvider) is! Unlocked) return;
  final notifier = ref.read(vaultSessionProvider.notifier);
  final renamed = draft.name != organization;
  if (renamed) await notifier.renameOrganization(organization, draft.name);
  if (draft.notes.trim() != before.trim()) {
    await notifier.setOrganizationNotes(draft.name, draft.notes);
  }
  if (!context.mounted || (!renamed && draft.notes.trim() == before.trim())) {
    return;
  }
  final location = VaultFilter.fromUri(GoRouterState.of(context).uri);
  if (renamed && location.org == organization) {
    context.go(VaultFilter(org: draft.name).withQuery(location.q).location());
  }
  showAppToast(
    context,
    BCToastData(
      title: renamed
          ? '“$organization” renamed to “${draft.name}”'
          : '“$organization” saved',
      variant: BCToastVariant.success,
    ),
  );
}

/// Asks for a name and notes, then creates an organization with no apps,
/// ready for apps to be dragged in, and lists it. A name the vault already
/// has just lists that organization (and adds the notes to it when it had
/// none).
Future<void> createOrganization(BuildContext context, WidgetRef ref) async {
  if (!canEditFront(context)) return;
  final draft = await showOrganizationSheet(context);
  if (draft == null || !context.mounted) return;
  final session = ref.read(vaultSessionProvider);
  if (session is! Unlocked) return;
  final notifier = ref.read(vaultSessionProvider.notifier);
  if (!session.index.organizations.contains(draft.name)) {
    await notifier.saveOrganization(
      notifier.newOrganization(draft.name, notes: draft.notes),
    );
  } else if (draft.notes.trim().isNotEmpty &&
      organizationNotes(session.index, draft.name) == null) {
    await notifier.setOrganizationNotes(draft.name, draft.notes);
  }
  if (!context.mounted) return;
  context.go(Routes.vault(org: draft.name));
}

/// Asks, then deletes [organization]. Its [appCount] apps and their items
/// stay, under Personal.
Future<void> deleteOrganization(
  BuildContext context,
  WidgetRef ref,
  String organization, {
  required int appCount,
}) async {
  if (!canEditFront(context)) return;
  final confirmed = await showConfirmDialog(
    context,
    title: 'Delete “$organization”?',
    message: appCount == 0
        ? 'The organization is removed from this vault.'
        : 'The organization is removed, but its '
              '${appCount == 1 ? 'app stays' : '$appCount apps stay'}, with '
              'their items, under Personal.',
    confirmLabel: 'Delete organization',
    destructive: true,
  );
  if (!confirmed || !context.mounted) return;
  await ref
      .read(vaultSessionProvider.notifier)
      .deleteOrganization(organization);
  if (!context.mounted) return;
  if (VaultFilter.fromUri(GoRouterState.of(context).uri).org == organization) {
    context.go(Routes.vault());
  }
  showAppToast(
    context,
    BCToastData(
      title: '“$organization” deleted',
      variant: BCToastVariant.success,
    ),
  );
}
