import 'dart:io';

import 'package:cred_parsers/cred_parsers.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, visibleForTesting;
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault_core/vault_core.dart';

import '../core/pairing.dart';
import 'agent_clients.dart';
import '../services/clipboard_guard.dart';
import '../services/biometric_key_store.dart';
import '../services/credential_store.dart';

import '../app/team_features.dart';
import 'app_settings.dart';
import '../services/file_export.dart';
import '../services/file_import.dart';
import '../services/file_saver.dart';
import '../services/folder_revealer.dart';
import '../services/incoming_files.dart';
import '../services/link_opener.dart';
import '../services/notifications.dart';
import '../services/recovery_kit.dart';
import '../app/settings_window_launcher.dart';
import '../services/updates.dart';
import 'updates.dart' show UpdateStatusFile;

// Every service the app depends on, in one place. Values that need I/O are
// loaded in main() before the first frame and handed in with overrides, so
// providers stay synchronous. Tests override the same providers with fakes
// (see test/test_overrides.dart).

/// The current time. Overridden with a fixed clock in tests, so expiry
/// rules and notification plans are deterministic.
final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// The app support folder: vaults, device id and sync state live here.
final appSupportDirProvider = Provider<Directory>(
  (ref) => throw UnimplementedError('Overridden in main()'),
);

/// This device's id, stamped on every record it writes.
final deviceIdProvider = Provider<String>(
  (ref) => throw UnimplementedError('Overridden in main()'),
);

/// libsodium, loaded once in main(). Tests load it too: the native library
/// is compiled for the host by the `sodium` package's build hooks.
final cryptoProvider = Provider<VaultCrypto>(
  (ref) => throw UnimplementedError('Overridden in main()'),
);

/// Where vaults live: `<app support>/vaults/<vault_id>/`.
final vaultsDirProvider = Provider<Directory>(
  (ref) => Directory('${ref.watch(appSupportDirProvider).path}/vaults'),
);

/// Argon2id cost for new vaults and password changes (ADR-0003). Tests
/// lower it to keep runs fast.
final kdfOpsLimitProvider = Provider<int>((ref) => KdfParams.defaultOpsLimit);
final kdfMemLimitProvider = Provider<int>((ref) => KdfParams.defaultMemLimit);

/// Whether the vault locks as soon as the app goes to the background.
/// main() turns it on for phones (P3-06).
final lockInBackgroundProvider = Provider<bool>((ref) => false);

/// Whether the iPhone's tab bar and screen headers are UIKit's own
/// (`native_liquid_glass`). main() turns it on for iOS 26 and later (the
/// package draws nothing before); tests can't draw a native view, so they
/// keep bc_ui's.
final nativeBarsProvider = Provider<bool>((ref) => false);

/// The system clipboard. main() swaps in [ChannelSensitiveClipboard] on
/// phones.
final clipboardAccessProvider = Provider<ClipboardAccess>(
  (ref) => const SystemClipboard(),
);

/// Copies secrets and clears them again (default after 30 seconds, and on
/// lock).
final clipboardGuardProvider = Provider<ClipboardGuard>((ref) {
  final guard = ClipboardGuard(
    clipboard: ref.read(clipboardAccessProvider),
    clearAfter: ref.read(settingsProvider).clipboardClearAfter,
  );
  // Follows the setting without dropping a clear that's already pending.
  ref.listen(
    settingsProvider.select((s) => s.clipboardClearAfter),
    (_, after) => guard.clearAfter = after,
  );
  ref.onDispose(guard.dispose);
  return guard;
});

/// Save dialogs (recovery kit, exported files).
final fileSaverProvider = Provider<FileSaver>((ref) => const SystemFileSaver());

/// Writes attachments back out byte for byte, through [fileSaverProvider].
final fileExportProvider = Provider<FileExport>(
  (ref) => FileExport(ref.watch(fileSaverProvider)),
);

/// The settings saved on this device, read in main() before the first
/// frame. Tests start from the defaults.
final initialSettingsProvider = Provider<AppSettings>(
  (ref) => const AppSettings(),
);

/// This device's preferences. Every change is saved to `settings.json`.
class SettingsNotifier extends Notifier<AppSettings> {
  @override
  AppSettings build() => ref.read(initialSettingsProvider);

  /// Saves run one after another, each writing the latest state, so quick
  /// changes can't interleave in the temp file.
  Future<void> _saving = Future.value();

  /// Completes once every change so far is on disk.
  @visibleForTesting
  Future<void> get saved => _saving;

  void update(AppSettings next) {
    if (next == state) return;
    state = next;
    final dir = ref.read(appSupportDirProvider);
    // Best effort: a failed write only means the old value returns next
    // launch, never a broken vault.
    _saving = _saving.then((_) => state.save(dir)).catchError((_) {});
  }

  void setThemeMode(ThemeMode mode) => update(state.copyWith(themeMode: mode));

  void setAutoLock(Duration? after) =>
      update(state.copyWith(autoLockAfter: () => after));

  void setClipboardClear(Duration after) =>
      update(state.copyWith(clipboardClearAfter: after));

  void setExpiryReminders(bool on) =>
      update(state.copyWith(expiryReminders: on));

  void setAgentsEnabled(bool on) => update(state.copyWith(agentsEnabled: on));

  void setAgentMetadataWithoutAsking(bool on) =>
      update(state.copyWith(agentMetadataWithoutAsking: on));

  void setKeepRunningWhenClosed(bool on) =>
      update(state.copyWith(keepRunningWhenClosed: on));

  void setUpdateChecks(bool on) => update(state.copyWith(updateChecks: on));
}

final settingsProvider = NotifierProvider<SettingsNotifier, AppSettings>(
  SettingsNotifier.new,
);

/// How long the vault stays open without input before it locks itself
/// (null: never), from [settingsProvider].
final autoLockProvider = Provider<Duration?>(
  (ref) => ref.watch(settingsProvider.select((s) => s.autoLockAfter)),
);

/// Shows folders in Finder / Explorer / the Linux file manager.
final folderRevealerProvider = Provider<FolderRevealer>(
  (ref) => const SystemFolderRevealer(),
);

/// Opens the Help menu's pages in the default browser.
final linkOpenerProvider = Provider<LinkOpener>(
  (ref) => const SystemLinkOpener(),
);

/// Open dialogs for choosing files to import.
final fileOpenerProvider = Provider<FileOpener>(
  (ref) => const SystemFileOpener(),
);

/// Reads facts out of imported files.
final credentialParsersProvider = Provider<CredentialParsers>(
  (ref) => CredentialParsers.standard(),
);

/// Storage access keys, in the OS keychain under `s3:<vault_id>`; in
/// memory for the session when this device has no keychain.
final credentialStoreProvider = Provider<CredentialStore>(
  (ref) => FallbackCredentialStore(const SystemCredentialStore()),
);

/// The vault key kept behind Face ID, Touch ID or a fingerprint (SPEC §9.1).
/// main() swaps in the native store on iOS, Android and macOS.
final biometricKeyStoreProvider = Provider<BiometricKeyStore>(
  (ref) => const NoBiometricKeyStore(),
);

/// The OS's notification service. main() swaps in the real one; tests and
/// platforms without one get [NoAlertScheduler].
final alertSchedulerProvider = Provider<AlertScheduler>(
  (ref) => NoAlertScheduler(),
);

/// The reminder ledger on disk, next to the settings.
final alertLedgerFileProvider = Provider<AlertLedgerFile>(
  (ref) => AlertLedgerFile(ref.watch(appSupportDirProvider)),
);

/// How long expiry reminders wait after the last vault change before
/// rescheduling.
final alertDebounceProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 2),
);

/// The system print dialog (recovery kit).
final documentPrinterProvider = Provider<DocumentPrinter>(
  (ref) => const SystemDocumentPrinter(),
);

/// Files other apps hand to DevVault on phones ("Open in"). main() swaps in
/// the platform channel there; desktop and tests get none.
final incomingFilesProvider = Provider<IncomingFiles>(
  (ref) => const NoIncomingFiles(),
);

/// Argon2id cost for pairing codes (P4-06). Tests lower it.
final pairingOpsLimitProvider = Provider<int>((ref) => Pairing.opsLimit);
final pairingMemLimitProvider = Provider<int>((ref) => Pairing.memLimit);

/// The AI agent bridge's socket (ADR-0006); null where agents aren't
/// supported yet. main() sets it on macOS, tests to a temp folder.
final agentSocketPathProvider = Provider<String?>((ref) => null);

/// How an MCP client runs `devvault-mcp`, for the setup command in
/// Settings › AI Agents: the helper in this app's bundle, or the AppImage
/// with [agentHelperArgsProvider]. Null when unknown. main() sets them on
/// macOS and Linux.
final agentHelperPathProvider = Provider<String?>((ref) => null);

final agentHelperArgsProvider = Provider<List<String>>((ref) => const []);

/// Brings the window forward so the user sees an agent's request. main()
/// sets it on desktop.
final bringToFrontProvider = Provider<Future<void> Function()>(
  (ref) => () async {},
);

/// Settings in its own window (⌘,). main() sets it on macOS; elsewhere,
/// and in tests, Settings is a page in the main window.
final settingsWindowProvider = Provider<SettingsWindows?>((ref) => null);

/// Input AutoLock can't see for itself: the Settings window's, which runs
/// in its own engine. Each [UserActivity.touch] counts as input.
class UserActivity extends Notifier<int> {
  @override
  int build() => 0;

  void touch() => state++;
}

final userActivityProvider = NotifierProvider<UserActivity, int>(
  UserActivity.new,
);

/// The clients paired with this device, next to the settings.
final agentClientsFileProvider = Provider<AgentClientsFile>(
  (ref) => AgentClientsFile(ref.watch(appSupportDirProvider)),
);

/// How long an agent's request waits for the user (PROTOCOL.md §5).
final agentTimeoutProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 120),
);

/// The running app's version, for update checks (ADR-0007). main() sets
/// it on desktop; null (phones, tests) means no update checks at all.
final appVersionProvider = Provider<AppVersion?>((ref) => null);

/// Where update checks ask for the latest release: GitHub.
final releaseSourceProvider = Provider<ReleaseSource>((ref) {
  final source = GitHubReleaseSource();
  ref.onDispose(source.close);
  return source;
});

/// Installs a release in place, where this build has an updater for its
/// install format (P6-04, P6-05); null links to the release page instead.
final updateInstallerProvider = Provider<UpdateInstaller?>((ref) => null);

/// What the last update checks found, next to the settings.
final updateStatusFileProvider = Provider<UpdateStatusFile>(
  (ref) => UpdateStatusFile(ref.watch(appSupportDirProvider)),
);

/// The team screens, in builds that have them (ADR-0008 §12). An official
/// build overrides this; on its own the app offers none.
final teamFeaturesProvider = Provider<TeamFeatures>(
  (ref) => const NoTeamFeatures(),
);

/// A rule from outside the vault for which team vaults can be edited, set by
/// a team build. The session asks it before every change. It is an object of
/// its own, not a provider that could depend on the session it guards.
class EditPolicy extends ChangeNotifier {
  String? Function(TeamVault vault)? _readOnlyReason;

  /// Why [vault] can't be edited, for the user, or null when it can.
  String? readOnlyReason(TeamVault vault) => _readOnlyReason?.call(vault);

  set rule(String? Function(TeamVault vault)? rule) {
    _readOnlyReason = rule;
    notifyListeners();
  }
}

final editPolicyProvider = Provider<EditPolicy>((ref) {
  final policy = EditPolicy();
  ref.onDispose(policy.dispose);
  return policy;
});
