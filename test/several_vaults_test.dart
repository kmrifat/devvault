import 'dart:io';
import 'dart:typed_data';

import 'package:devvault/data/providers.dart';
import 'package:devvault/data/vault_session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault_core/vault_core.dart';

import 'test_overrides.dart';

/// P8-08: a personal vault and team vaults open side by side.
void main() {
  late Directory dir;
  late ProviderContainer container;
  late IdentityKeys ana;

  VaultCrypto crypto() => container.read(cryptoProvider);
  VaultSessionNotifier session() =>
      container.read(vaultSessionProvider.notifier);
  Unlocked open() => container.read(vaultSessionProvider) as Unlocked;

  setUpAll(loadTestCrypto);
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('several_vaults_');
    container = ProviderContainer(overrides: testOverrides(supportDir: dir));
    (await session().create(testPassword)).dispose();
    ana = IdentityKeys.generate(crypto());
  });
  tearDown(() {
    container.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<TeamVault> team(String name) async {
    final id = VaultKeys.uuidV4(crypto());
    final vault = await TeamVault.create(
      crypto: crypto(),
      store: VaultStore(Directory('${dir.path}/team-vaults/$id')),
      identity: ana,
      vaultName: name,
      memberName: 'Ana',
      deviceId: container.read(deviceIdProvider),
      now: container.read(clockProvider),
      vaultId: id,
    );
    await session().attach(vault);
    return vault;
  }

  Item secret(String title) => session().newItem(ItemType.genericSecret, title);

  List<String> titles(VaultEntry entry) => [
    for (final i in entry.index.all) i.title,
  ];

  test('a team vault joins behind the personal one, under its name', () async {
    final vault = await team('Acme');
    expect(open().vaults, hasLength(2));
    expect(open().front.isPersonal, isTrue);
    expect(open().entry(vault.vaultId)!.name, 'Acme');
    expect(open().personal.vaultId, open().front.id);
  });

  test('edits go to the vault in front, and only there', () async {
    final vault = await team('Acme');
    await session().saveItem(secret('Mine'));
    session().show(vault.vaultId);
    await session().saveItem(secret('Ours'));
    expect(titles(open().front), ['Ours']);
    expect(titles(open().vaults.first), ['Mine']);
    session().show(open().personal.vaultId);
    expect(titles(open().front), ['Mine']);
  });

  test('switching vaults in the middle of a change does not move it', () async {
    final vault = await team('Acme');
    session().show(vault.vaultId);
    final a = await session().saveApp(
      session().newApp('A').copyWith(organization: 'Old'),
    );
    final b = await session().saveApp(
      session().newApp('B').copyWith(organization: 'Old'),
    );
    final rename = session().renameOrganization('Old', 'New');
    session().show(open().personal.vaultId);
    await rename;
    expect(open().vaults.first.index.apps, isEmpty);
    expect(open().vaults.first.index.organizations, isEmpty);
    final apps = open().entry(vault.vaultId)!.index.apps;
    expect(apps[a.id]!.organization, 'New');
    expect(apps[b.id]!.organization, 'New');
  });

  test('one vault does not wait for another', () async {
    final vault = await team('Acme');
    final order = <String>[];
    final slow = session().exclusive(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      order.add('team');
    }, vault: vault);
    await session().saveItem(secret('Mine'));
    order.add('personal');
    await slow;
    expect(order, ['personal', 'team']);
  });

  test('a viewer can not change anything', () async {
    final ben = IdentityKeys.generate(crypto());
    final vault = await team('Acme');
    final bucket = MemoryBackend();
    final engine = TeamSyncEngine(
      vault: vault,
      backend: bucket,
      capabilities: StorageCapabilities.full,
    );
    await engine.sync();
    await engine.addMember(
      JoinRequest.create(ben, 'Ben'),
      confirmedFingerprint: ben.publicKeys.fingerprint,
      role: TeamRole.viewer,
    );
    final invitation = Invitation.create(vault.vaultId, vault.pin);
    session().detach(vault.vaultId);
    expect(vault.isLocked, isTrue);
    final theirs = await TeamSyncEngine.join(
      crypto: crypto(),
      store: VaultStore(Directory('${dir.path}/ben/${vault.vaultId}')),
      identity: ben,
      backend: bucket,
      invitation: invitation,
      confirmedFingerprint: invitation.fingerprint,
      deviceId: container.read(deviceIdProvider),
      now: container.read(clockProvider),
    );
    await session().attach(theirs);
    expect(container.read(frontEditBlockProvider), isNull);
    session().show(theirs.vaultId);
    expect(container.read(frontEditBlockProvider), contains('viewer'));
    final item = secret('No');
    expect(() => session().saveItem(item), throwsA(isA<VaultReadOnly>()));
    expect(() => session().deleteItem('x'), throwsA(isA<VaultReadOnly>()));
    expect(open().front.index.items, isEmpty);
  });

  test('closing the vault in front brings the personal one back', () async {
    final vault = await team('Acme');
    session().show(vault.vaultId);
    session().detach(vault.vaultId);
    expect(open().front.isPersonal, isTrue);
    session().detach(open().personal.vaultId); // never the personal one
    expect(open().vaults, hasLength(1));
  });

  test('locking locks them all; unlocking opens the personal one', () async {
    final vault = await team('Acme');
    final personal = open().personal;
    session().show(vault.vaultId);
    session().lock();
    expect(vault.isLocked, isTrue);
    expect(personal.isLocked, isTrue);
    final locked = container.read(vaultSessionProvider) as Locked;
    expect(locked.header!.vaultId, personal.vaultId);
    await session().unlock(testPassword);
    expect(open().vaults.single.id, personal.vaultId);
  });

  test('the password, recovery key and key rotation stay with the personal '
      'vault', () async {
    final vault = await team('Acme');
    session().show(vault.vaultId);
    final vkId = open().personal.header.vkId;
    final teamVkId = vault.header.current.vkId;
    (await session().rotateVaultKey(testPassword)).dispose();
    await session().changePassword('another password');
    expect(open().front.id, vault.vaultId);
    expect(open().personal.header.vkId, isNot(vkId));
    expect(vault.header.current.vkId, teamVkId);
    expect(
      container.read(vaultFactsProvider)!.vaultId,
      open().personal.vaultId,
    );
    session().lock();
    await session().unlock('another password');
  });

  test(
    'a team vault in its own folder is never taken for the personal one',
    () async {
      await team('Acme');
      final found = findVault(container.read(vaultsDirProvider))!;
      expect((await found.readHeader()).vaultId, open().personal.vaultId);
    },
  );

  test('an id that is in both vaults means the personal item', () async {
    final vault = await team('Acme');
    final mine = await session().saveItem(secret('Mine'));
    await vault.putItem(
      Item(
        id: mine.id,
        typeName: 'generic_secret',
        title: 'Theirs',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        rev: Hlc.zero(vault.deviceId),
        deviceId: vault.deviceId,
      ),
    );
    await session().reload(vault);
    expect(open().entryWithItem(mine.id)!.isPersonal, isTrue);
  });

  group('copying an item to another vault', () {
    final file = Uint8List.fromList(List.generate(2000, (i) => i % 251));

    Future<(Item, AppRecord)> keystore() async {
      final app = await session().saveApp(
        session().newApp('Kitchenly').copyWith(organization: 'Acme'),
      );
      final personal = open().personal;
      final item = await session().saveItem(
        secret('Upload key').copyWith(
          appId: app.id,
          platform: 'android',
          tags: ['release'],
          fields: const {
            'password': ItemField(
              value: 's3cr3t',
              source: FieldSource.user,
              secret: true,
            ),
          },
          attachments: [
            await personal.addAttachment(file, filename: 'upload.jks'),
          ],
          expiresAt: DateTime.utc(2030),
          expiresSource: ExpirySource.file,
          notes: 'Only for uploads.',
        ),
      );
      return (item, app);
    }

    test('everything arrives, under new ids', () async {
      final vault = await team('Acme');
      final (item, app) = await keystore();
      final from = open().personal.vaultId;
      final id = await session().copyItem(
        item.id,
        from: from,
        to: vault.vaultId,
      );
      final there = open().entry(vault.vaultId)!.index;
      final copy = there.items[id]!;
      expect(id, isNot(item.id));
      expect(copy.title, item.title);
      expect(copy.fields['password']!.value, 's3cr3t');
      expect(copy.fields['password']!.secret, isTrue);
      expect(copy.expiresAt, item.expiresAt);
      expect(copy.expiresSource, ExpirySource.file);
      expect(copy.notes, item.notes);
      expect(copy.tags, item.tags);
      expect(copy.appId, isNot(app.id));
      expect(there.apps[copy.appId]!.name, 'Kitchenly');
      expect(there.apps[copy.appId]!.organization, 'Acme');
      expect(
        copy.attachments.single.blobId,
        isNot(item.attachments.single.blobId),
      );
      expect(await vault.readAttachment(copy.attachments.single), file);
      expect(open().vaults.first.index.items.keys, [item.id]);

      // A second item of that app joins the app that is there now.
      final other = await session().saveItem(
        secret('Second').copyWith(appId: app.id),
      );
      await session().copyItem(other.id, from: from, to: vault.vaultId);
      expect(open().entry(vault.vaultId)!.index.apps, hasLength(1));
    });

    test('moving deletes the original last', () async {
      final vault = await team('Acme');
      final (item, _) = await keystore();
      final from = open().personal.vaultId;
      await session().copyItem(
        item.id,
        from: from,
        to: vault.vaultId,
        move: true,
      );
      expect(open().vaults.first.index.items, isEmpty);
      expect(titles(open().entry(vault.vaultId)!), ['Upload key']);
    });

    test('a damaged file stops it before anything is written', () async {
      final vault = await team('Acme');
      final (item, _) = await keystore();
      final blob = item.attachments.single.blobId;
      await open().personal.store.delete(ObjectType.blob, blob);
      await expectLater(
        session().copyItem(
          item.id,
          from: open().personal.vaultId,
          to: vault.vaultId,
          move: true,
        ),
        throwsA(isA<AttachmentCorrupt>()),
      );
      expect(open().vaults.first.index.items, hasLength(1));
      expect(open().entry(vault.vaultId)!.index.items, isEmpty);
      expect(open().entry(vault.vaultId)!.index.apps, isEmpty);
    });

    test('not into a vault that can not be edited, and not out of one by '
        'moving', () async {
      final vault = await team('Acme');
      final (item, _) = await keystore();
      final from = open().personal.vaultId;
      final policy = container.read(editPolicyProvider);
      final id = await session().copyItem(
        item.id,
        from: from,
        to: vault.vaultId,
      );
      policy.rule = (_) => 'The trial has ended.';
      await expectLater(
        session().copyItem(item.id, from: from, to: vault.vaultId),
        throwsA(isA<VaultReadOnly>()),
      );
      await expectLater(
        session().copyItem(id, from: vault.vaultId, to: from, move: true),
        throwsA(isA<VaultReadOnly>()),
      );
      // Copying out always works: nobody loses their secrets.
      await session().copyItem(id, from: vault.vaultId, to: from);
      expect(open().vaults.first.index.items, hasLength(2));
    });
  });
}
