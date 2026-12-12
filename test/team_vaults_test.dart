import 'dart:io';

import 'package:devvault/data/agent_bridge.dart';
import 'package:devvault/data/providers.dart';
import 'package:devvault/data/start_over.dart';
import 'package:devvault/data/sync_controller.dart';
import 'package:devvault/data/sync_setup.dart';
import 'package:devvault/data/team_vaults.dart';
import 'package:devvault/data/vault_session.dart';
import 'package:devvault/services/credential_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault_core/vault_core.dart';
import 'package:vault_s3/vault_s3.dart' show AwsCredentials;

import 'test_overrides.dart';

const _settings = SyncSettings(
  provider: StorageProvider.minio,
  endpoint: 'http://localhost:9000',
  bucket: 'acme',
);
const _keys = AwsCredentials(
  accessKeyId: 'AKTEAM',
  secretAccessKey: 'team-storage-secret',
);

/// One person's computer.
class _Computer {
  _Computer(this.dir, this.bucket, this.personal, {this.enabled = true});

  final Directory dir;
  final MemoryBackend bucket;

  /// Where this person's own vault syncs.
  final MemoryBackend personal;
  final bool enabled;
  final credentials = MemoryCredentialStore();
  StorageCapabilities capabilities = StorageCapabilities.full;
  late ProviderContainer container = open();

  ProviderContainer open() {
    final c = ProviderContainer(
      overrides: [
        ...testOverrides(supportDir: dir),
        teamVaultsEnabledProvider.overrideWithValue(enabled),
        credentialStoreProvider.overrideWithValue(credentials),
        storageBackendFactoryProvider.overrideWithValue(
          (settings, _) => settings.bucket == 'acme' ? bucket : personal,
        ),
        storageProbeProvider.overrideWithValue((_, _, _) async => capabilities),
      ],
    );
    c.listen(teamVaultsProvider, (_, _) {});
    c.listen(syncControllerProvider, (_, _) {});
    return c;
  }

  Future<void> restart() async {
    container.dispose();
    container = open();
    await session.unlock(testPassword);
    await teams.ready;
  }

  VaultSessionNotifier get session =>
      container.read(vaultSessionProvider.notifier);
  Unlocked get unlocked => container.read(vaultSessionProvider) as Unlocked;
  TeamVaults get teams => container.read(teamVaultsProvider.notifier);
  List<TeamVaultState> get states => container.read(teamVaultsProvider);

  Future<void> add(String vaultId, String title) async {
    session.show(vaultId);
    await session.saveItem(session.newItem(ItemType.genericSecret, title));
  }

  List<String> titles(String vaultId) => [
    for (final i in unlocked.entry(vaultId)!.index.all) i.title,
  ];
}

void main() {
  setUpAll(loadTestCrypto);

  late Directory root;
  late MemoryBackend bucket;
  var computers = 0;
  final open = <_Computer>[];

  setUp(() {
    root = Directory.systemTemp.createTempSync('team_vaults_');
    bucket = MemoryBackend();
  });
  tearDown(() async {
    for (final c in open) {
      c.container.dispose();
    }
    open.clear();
    root.deleteSync(recursive: true);
  });

  Future<_Computer> computer({bool enabled = true}) async {
    final dir = Directory('${root.path}/${++computers}')..createSync();
    final c = _Computer(dir, bucket, MemoryBackend(), enabled: enabled);
    open.add(c);
    (await c.session.create(testPassword)).dispose();
    return c;
  }

  Future<String> create(_Computer ana) => ana.teams.create(
    vaultName: 'Acme mobile',
    memberName: 'Ana',
    settings: _settings,
    credentials: _keys,
  );

  /// Ana adds [ben] to [vaultId], both fingerprints compared.
  Future<void> invite(
    _Computer ana,
    _Computer ben,
    String vaultId, {
    TeamRole role = TeamRole.editor,
  }) async {
    final request = await ben.teams.joinRequest('Ben');
    final invitation = await ana.teams.addMember(
      vaultId,
      JoinRequest.parse(testCrypto, request.text),
      confirmedFingerprint: request.keys.fingerprint,
      role: role,
    );
    final received = Invitation.parse(invitation.text);
    await ben.teams.join(
      invitation: received,
      confirmedFingerprint: invitation.fingerprint,
      settings: _settings,
      credentials: _keys,
    );
  }

  test('create, invite, share, and still there after a restart', () async {
    final ana = await computer(), ben = await computer();
    final id = await create(ana);
    await invite(ana, ben, id);
    await ana.add(id, 'Stripe');
    await ana.teams.syncNow(id);
    await ben.teams.syncNow(id);
    expect(ben.titles(id), ['Stripe']);
    expect(ben.states.single.name, 'Acme mobile');

    await ben.add(id, 'Sentry');
    await ben.restart();
    expect(ben.states.single.problem, isNull);
    await ben.teams.syncNow(id);
    await ana.teams.syncNow(id);
    expect(ana.titles(id), ['Sentry', 'Stripe']);
    expect(ana.unlocked.vaults.first.index.items, isEmpty);
  });

  test(
    'the identity is made once, in the personal vault, out of sight',
    () async {
      final ana = await computer();
      final first = (await ana.teams.identity()).publicKeys;
      expect((await ana.teams.identity()).publicKeys, first);
      final id = await create(ana);
      await ana.restart();
      expect((await ana.teams.identity()).publicKeys, first);

      final personal = ana.unlocked.vaults.first;
      expect(personal.index.teamItems, hasLength(2));
      expect(personal.index.items, isEmpty);
      expect(personal.index.all, isEmpty);
      expect(personal.index.tree, isEmpty);
      expect(personal.index.filter(query: 'team'), isEmpty);
      expect(personal.index.filter(query: 'acme'), isEmpty);
      expect(
        ana.unlocked.entryWithItem(personal.index.teamItems.first.id),
        isNull,
      );
      expect(id, isNot(personal.id));
    },
  );

  test('no seed and no storage key outside the encrypted vaults', () async {
    final ana = await computer();
    await create(ana);
    final seed =
        (ana.unlocked.vaults.first.index.teamItems
                    .firstWhere((i) => i.typeName == TeamItems.identityType)
                    .unknownFields['identity']!
                as Map)['seed']
            as String;
    for (final f in ana.dir.listSync(recursive: true).whereType<File>()) {
      final text = String.fromCharCodes(f.readAsBytesSync());
      expect(text, isNot(contains(seed)), reason: f.path);
      expect(text, isNot(contains('team-storage-secret')), reason: f.path);
      expect(text, isNot(contains('Acme mobile')), reason: f.path);
    }
  });

  test('a second computer of the same person gets to the vault', () async {
    final ana = await computer();
    final id = await create(ana);
    await ana.add(id, 'Stripe');
    await ana.teams.syncNow(id);
    // The personal vault reaches the second computer (P2-10's join).
    final personalId = ana.unlocked.personal.vaultId;
    ana.session.lock();
    final dir = Directory('${root.path}/second')..createSync();
    for (final f in Directory(
      '${ana.dir.path}/vaults/$personalId',
    ).listSync(recursive: true).whereType<File>()) {
      File(
          '${dir.path}/vaults/$personalId'
          '${f.path.split(personalId).last}',
        )
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(f.readAsBytesSync());
    }
    final second = _Computer(dir, bucket, MemoryBackend());
    open.add(second);
    await second.session.unlock(testPassword);
    await second.teams.ready;
    expect(second.states.single.name, 'Acme mobile');
    expect(second.states.single.problem!.kind, TeamProblemKind.notHere);
    await second.teams.fetch(id, settings: _settings, credentials: _keys);
    expect(second.titles(id), ['Stripe']);
    expect(second.states.single.problem, isNull);
  });

  test('removing a member: they are told, and the rest goes on', () async {
    final ana = await computer(), ben = await computer();
    final id = await create(ana);
    await ana.add(id, 'Stripe');
    await invite(ana, ben, id);
    final benId = ana.unlocked.entry(id)!.vault as TeamVault;
    final exposed = await ana.teams.removeMember(
      id,
      benId.members.members.last.id,
    );
    expect([for (final i in exposed) i.title], ['Stripe']);
    await ben.teams.syncNow(id);
    final problem = ben.states.single.problem!;
    expect(problem.kind, TeamProblemKind.removed);
    expect(problem.message, startsWith('Ana removed you'));
    expect(ben.states.single.status, isA<SyncFailed>());
    expect(ben.titles(id), ['Stripe'], reason: 'their copy stays');

    await ben.teams.forget(id);
    expect(ben.states, isEmpty);
    expect(ben.unlocked.vaults, hasLength(1));
    expect(Directory('${ben.dir.path}/team-vaults/$id').existsSync(), isFalse);
    expect(ben.credentials.values, isEmpty);
    await ben.restart();
    expect(ben.states, isEmpty);
  });

  test('the pin follows a change of owners into the personal vault', () async {
    final ana = await computer(), ben = await computer();
    final id = await create(ana);
    await invite(ana, ben, id);
    TeamLink link(_Computer c) => TeamLink.of(
      c.unlocked.vaults.first.index.teamItems.firstWhere(
        (i) => i.typeName == TeamItems.vaultType,
      ),
    );
    final before = link(ben).pin.version;
    final vault = ana.unlocked.entry(id)!.vault as TeamVault;
    await ana.teams.changeRole(
      id,
      vault.members.members.last.id,
      TeamRole.owner,
    );
    await ben.teams.syncNow(id);
    expect(link(ben).pin.version, greaterThan(before));
    expect(link(ben).pin.owners, hasLength(2));
    expect(link(ana).pin.owners, hasLength(2));
  });

  test('a tampered member list stops that vault and no other', () async {
    final ana = await computer();
    final id = await create(ana);
    final other = await ana.teams.create(
      vaultName: 'Other',
      memberName: 'Ana',
      settings: _settings,
      credentials: _keys,
    );
    final old = (await bucket.get('$id/vault.json'))!.bytes;
    await ana.teams.rotateKey(id);
    await bucket.put('$id/vault.json', old);
    await ana.teams.syncNow(id);
    await ana.teams.syncNow(other);
    final states = {for (final s in ana.states) s.vaultId: s};
    expect(states[id]!.problem!.kind, TeamProblemKind.rolledBack);
    expect(states[other]!.problem, isNull);
    await ana.session.saveItem(
      ana.session.newItem(ItemType.genericSecret, 'Still works'),
    );
  });

  test(
    'storage that can not host a team vault leaves nothing behind',
    () async {
      final ana = await computer();
      ana.capabilities = const StorageCapabilities(
        conditionalCreate: true,
        conditionalUpdate: false,
        conditionalDelete: true,
      );
      await expectLater(create(ana), throwsA(isA<StorageNotSuitable>()));
      ana.capabilities = StorageCapabilities.full;
      bucket.failNext(StorageOp.put, const StorageUnavailable('offline'));
      await expectLater(create(ana), throwsA(isA<StorageUnavailable>()));
      expect(ana.states, isEmpty);
      expect(ana.credentials.values, isEmpty);
      final dir = Directory('${ana.dir.path}/team-vaults');
      expect(dir.existsSync() ? dir.listSync() : const [], isEmpty);
      expect(bucket.keys, isEmpty);
    },
  );

  test('an offline removal is not reported as done', () async {
    final ana = await computer(), ben = await computer();
    final id = await create(ana);
    await invite(ana, ben, id);
    final vault = ana.unlocked.entry(id)!.vault as TeamVault;
    bucket.failNext(
      StorageOp.put,
      const StorageUnavailable('timeout'),
      key: '$id/vault.json',
    );
    await expectLater(
      ana.teams.removeMember(id, vault.members.members.last.id),
      throwsA(isA<RemovalUnconfirmed>()),
    );
    expect(ana.states.single.status, isA<SyncOffline>());
    expect(vault.members.members, hasLength(2));
    await ana.teams.syncNow(id);
    expect(vault.members.members, hasLength(1));
  });

  test(
    'a build without team features keeps the items and shows nothing',
    () async {
      final ana = await computer();
      await create(ana);
      final personalId = ana.unlocked.personal.vaultId;
      ana.container.dispose();
      open.remove(ana);

      final public = _Computer(
        ana.dir,
        bucket,
        MemoryBackend(),
        enabled: false,
      );
      open.add(public);
      await public.session.unlock(testPassword);
      expect(public.states, isEmpty);
      expect(public.unlocked.vaults.single.id, personalId);
      expect(public.unlocked.index.items, isEmpty);
      expect(public.unlocked.index.teamItems, hasLength(2));
      await public.session.saveItem(
        public.session.newItem(ItemType.genericSecret, 'Mine'),
      );
      (await public.session.rotateVaultKey(testPassword)).dispose();
      expect(public.unlocked.index.teamItems, hasLength(2));
      public.container.dispose();
      open.remove(public);

      // Back in a team build, everything still opens.
      final again = _Computer(ana.dir, bucket, MemoryBackend());
      open.add(again);
      await again.session.unlock(testPassword);
      await again.teams.ready;
      expect(again.states.single.isOpen, isTrue);
    },
  );

  test('starting over erases the team vaults on this device too', () async {
    final ana = await computer();
    final id = await create(ana);
    ana.session.lock();
    final startOver = ana.container.read(startOverProvider);
    expect(startOver.teamVaults(), hasLength(1));
    await startOver();
    expect(startOver.teamVaults(), isEmpty);
    expect(Directory('${ana.dir.path}/team-vaults').listSync(), isEmpty);
    expect(ana.credentials.values, isEmpty);
    expect(bucket.keys, contains('$id/vault.json'));
    expect(ana.container.read(agentBridgeProvider).prompts, isEmpty);
  });

  test('everything lost but the paper: a printed owner gets back in', () async {
    final ana = await computer();
    final id = await create(ana);
    await ana.add(id, 'Stripe');
    await ana.teams.syncNow(id);
    final printed = IdentityKeys.generate(testCrypto);
    final paper = printed.toPrinted();
    final invitation = await ana.teams.addMember(
      id,
      JoinRequest.create(printed, 'Printed owner'),
      confirmedFingerprint: printed.publicKeys.fingerprint,
      role: TeamRole.owner,
    );
    printed.dispose();
    // Later changes don't matter: the paper's pin still leads to them.
    await ana.teams.rotateKey(id);

    final fresh = await computer();
    await expectLater(
      fresh.teams.join(
        invitation: invitation,
        confirmedFingerprint: invitation.fingerprint,
        settings: _settings,
        credentials: _keys,
      ),
      throwsA(isA<NotAMember>()),
    );
    await fresh.teams.addPrintedIdentity(paper);
    await fresh.teams.addPrintedIdentity(paper); // twice is once
    await fresh.teams.join(
      invitation: invitation,
      confirmedFingerprint: invitation.fingerprint,
      settings: _settings,
      credentials: _keys,
    );
    expect(fresh.titles(id), ['Stripe']);
    expect((fresh.unlocked.entry(id)!.vault as TeamVault).isOwner, isTrue);
    expect(fresh.unlocked.vaults.first.index.teamItems, hasLength(3));
    await expectLater(
      fresh.teams.addPrintedIdentity('not a key'),
      throwsA(isA<RecoveryKeyFormatException>()),
    );
  });

  test('the app can keep something of its own in a team vault', () async {
    final ana = await computer(), ben = await computer();
    final id = await create(ana);
    await invite(ana, ben, id, role: TeamRole.viewer);
    ana.container.read(editPolicyProvider).rule = (_) => 'The trial ended.';
    await ana.teams.saveOwnItem(
      id,
      typeName: 'team_note',
      title: 'Note',
      fields: {'note': 1},
    );
    await ben.teams.syncNow(id);
    final index = ben.unlocked.entry(id)!.index;
    expect(index.items, isEmpty);
    expect(index.teamItems.single.unknownFields['note'], 1);
    final mine = ana.unlocked.entry(id)!.index.teamItems.single;
    await ana.teams.saveOwnItem(
      id,
      typeName: 'team_note',
      title: 'Note',
      fields: {'note': 2},
      replaces: mine,
    );
    final items = ana.unlocked.entry(id)!.index.teamItems;
    expect(items.single.unknownFields['note'], 2);
    await expectLater(
      ben.teams.saveOwnItem(
        id,
        typeName: 'team_note',
        title: 'x',
        fields: const {},
      ),
      throwsA(isA<VaultReadOnly>()),
    );
  });
}
