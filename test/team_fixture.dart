import 'dart:io';

import 'package:devvault/data/providers.dart';
import 'package:devvault/data/sync_setup.dart';
import 'package:devvault/data/team_vaults.dart';
import 'package:devvault/data/vault_session.dart';
import 'package:devvault/services/credential_store.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:vault_core/vault_core.dart';
import 'package:vault_s3/vault_s3.dart' show AwsCredentials;

import 'sample_vault.dart';
import 'test_overrides.dart';

/// Team vaults in widget tests and goldens: a bucket in memory, and other
/// people to share it with. The private team package's tests use it too.
class TeamFixture {
  final bucket = MemoryBackend();
  final credentials = MemoryCredentialStore();

  static const settings = SyncSettings(
    accountId: '0123456789abcdef0123456789abcdef',
    bucket: 'acme-devvault',
  );
  static const keys = AwsCredentials(
    accessKeyId: 'AKTEAMKEY',
    secretAccessKey: 'team-storage-secret',
  );

  List<Override> get overrides => [
    teamVaultsEnabledProvider.overrideWithValue(true),
    ...storage,
  ];

  /// The bucket and keychain only, for tests that plug in team features.
  List<Override> get storage => [
    credentialStoreProvider.overrideWithValue(credentials),
    storageBackendFactoryProvider.overrideWithValue((_, _) => bucket),
    storageProbeProvider.overrideWithValue(
      (_, _, _) async => StorageCapabilities.full,
    ),
  ];

  TeamVaults _teams(WidgetTester tester) =>
      appContainer(tester).read(teamVaultsProvider.notifier);

  /// A team vault made by this device's person. Returns its id.
  Future<String> create(
    WidgetTester tester, {
    String name = 'Acme mobile',
    String me = 'Ana',
    bool sample = false,
  }) async => (await tester.runAsync(() async {
    final container = appContainer(tester);
    container.listen(teamVaultsProvider, (_, _) {});
    final id = await _teams(tester).create(
      vaultName: name,
      memberName: me,
      settings: settings,
      credentials: keys,
    );
    if (sample) {
      final vault = _vault(tester, id);
      await seedSampleVault(vault, testNow);
      await container.read(vaultSessionProvider.notifier).reload(vault);
      await _teams(tester).syncNow(id);
    }
    return id;
  }))!;

  TeamVault _vault(WidgetTester tester, String id) =>
      (appContainer(tester).read(vaultSessionProvider) as Unlocked)
              .entry(id)!
              .vault
          as TeamVault;

  /// Somebody else, added to [id] by this person.
  Future<IdentityKeys> add(
    WidgetTester tester,
    String id,
    String name, {
    TeamRole role = TeamRole.editor,
  }) async => (await tester.runAsync(() async {
    final them = IdentityKeys.generate(_crypto(tester));
    await _teams(tester).addMember(
      id,
      JoinRequest.create(them, name),
      confirmedFingerprint: them.publicKeys.fingerprint,
      role: role,
    );
    return them;
  }))!;

  VaultCrypto _crypto(WidgetTester tester) =>
      appContainer(tester).read(cryptoProvider);

  /// What the storage can do, for tests where it can't do enough.
  Override probing(StorageCapabilities capabilities) =>
      storageProbeProvider.overrideWithValue((_, _, _) async => capabilities);

  TeamSyncEngine? _theirs;

  /// The invitation to a vault that belongs to somebody else (Maya), who has
  /// added this person (Ana) as [role]. Not joined yet.
  Future<Invitation> invited(
    WidgetTester tester, {
    String name = 'Acme mobile',
    TeamRole role = TeamRole.viewer,
    bool sample = false,
  }) async => (await tester.runAsync(() async {
    final crypto = _crypto(tester);
    final container = appContainer(tester);
    container.listen(teamVaultsProvider, (_, _) {});
    final owner = IdentityKeys.generate(crypto);
    final dir = container.read(appSupportDirProvider);
    final vault = await TeamVault.create(
      crypto: crypto,
      store: VaultStore(Directory('${dir.path}/somebody-else/vault')),
      identity: owner,
      vaultName: name,
      memberName: 'Maya',
      deviceId: testDeviceId,
      now: () => testNow,
    );
    if (sample) await seedSampleVault(vault, testNow);
    final engine = _theirs = TeamSyncEngine(
      vault: vault,
      backend: bucket,
      capabilities: StorageCapabilities.full,
      now: () => testNow,
    );
    await engine.sync();
    final request = await _teams(tester).joinRequest('Ana');
    await engine.addMember(
      request,
      confirmedFingerprint: request.keys.fingerprint,
      role: role,
    );
    return Invitation.create(vault.vaultId, vault.pin);
  }))!;

  /// [invited], and joined. Returns the vault's id.
  Future<String> joined(
    WidgetTester tester, {
    String name = 'Acme mobile',
    TeamRole role = TeamRole.viewer,
    bool sample = false,
  }) async {
    final invitation = await invited(
      tester,
      name: name,
      role: role,
      sample: sample,
    );
    await tester.runAsync(
      () => _teams(tester).join(
        invitation: invitation,
        confirmedFingerprint: invitation.fingerprint,
        settings: settings,
        credentials: keys,
      ),
    );
    return invitation.vaultId;
  }

  /// Maya removes this person from the vault of [joined], and this person's
  /// app finds out.
  Future<void> removeMe(WidgetTester tester) => tester.runAsync(() async {
    final engine = _theirs!;
    final ana = engine.vault.members.members.last;
    await engine.removeMembers({ana.id});
    try {
      await _teams(tester).rename(engine.vault.vaultId, 'x');
    } on RemovedFromVault {
      // What it finds.
    }
  });

  /// Puts [vaultId] in front.
  Future<void> show(WidgetTester tester, String vaultId) async {
    appContainer(tester).read(vaultSessionProvider.notifier).show(vaultId);
    await tester.pump();
  }
}
