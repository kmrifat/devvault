import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vault_core/vault_core.dart';

void main() {
  late VaultCrypto crypto;
  late Directory dir;
  late List<String> writes;
  var clock = DateTime.utc(2026, 10, 7, 9);
  const device = '2530b979-e992-4aaf-8aac-52a2ce7abaf4';
  const password = 'correct horse battery staple';

  setUpAll(() async => crypto = await VaultCrypto.init());
  setUp(() {
    dir = Directory.systemTemp.createTempSync('vault_');
    writes = [];
    clock = DateTime.utc(2026, 10, 7, 9);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  VaultStore store() => VaultStore(dir, onWrite: writes.add);
  DateTime now() => clock = clock.add(const Duration(seconds: 1));

  Future<(Vault, RecoveryKey)> create() => Vault.create(
    crypto: crypto,
    store: store(),
    password: password,
    deviceId: device,
    now: now,
    opsLimit: 1,
    memLimit: KdfParams.minMemLimit,
  );

  Future<Vault> unlock([String pw = password]) => Vault.unlock(
    crypto: crypto,
    store: store(),
    password: pw,
    deviceId: device,
    now: now,
  );

  final jks = Uint8List.fromList(List.generate(2614, (i) => (i * 7) % 256));

  Future<Item> addKeystore(Vault vault) async {
    final attachment = await vault.addAttachment(
      jks,
      filename: 'kitchenly-upload.jks',
    );
    final item = vault.newItem(
      type: ItemType.androidKeystore,
      title: 'Upload keystore',
      fields: const {
        'alias': ItemField(value: 'upload', source: FieldSource.file),
        'store_password': ItemField(
          value: 'hunter2-store',
          source: FieldSource.user,
          secret: true,
        ),
      },
    );
    return vault.putItem(
      item.copyWith(
        attachments: [attachment],
        expiresAt: DateTime.utc(2051, 1, 14),
        expiresSource: ExpirySource.file,
      ),
    );
  }

  test('create, write, lock, unlock: everything comes back', () async {
    final (vault, recoveryKey) = await create();
    final saved = await addKeystore(vault);
    vault.lock();
    recoveryKey.dispose();

    final reopened = await unlock();
    final contents = await reopened.loadAll();
    expect(contents.quarantined, isEmpty);
    final item = contents.items[saved.id]!;
    expect(item.toJson(), saved.toJson());
    expect(item.deviceId, device);
    expect(await reopened.readAttachment(item.attachments.single), jks);
  });

  test('nothing readable lands on disk', () async {
    final (vault, _) = await create();
    await addKeystore(vault);
    for (final file in dir.listSync(recursive: true).whereType<File>()) {
      final bytes = file.readAsBytesSync();
      final text = latin1.decode(bytes);
      for (final secret in [
        'hunter2',
        'Upload keystore',
        'upload',
        'kitchenly',
      ]) {
        expect(text, isNot(contains(secret)), reason: file.path);
      }
    }
  });

  test('every write gets a later rev, this device and the time', () async {
    final (vault, _) = await create();
    final first = await addKeystore(vault);
    final second = await vault.putItem(first.copyWith(title: 'Renamed'));
    expect(second.rev > first.rev, isTrue);
    expect(second.updatedAt.isAfter(first.updatedAt), isTrue);
    expect(second.createdAt, first.createdAt);
  });

  test('newApp + putApp saves an app that loads back', () async {
    final (vault, _) = await create();
    final app = await vault.putApp(
      vault.newApp(name: 'Kitchenly', bundleIds: ['com.kitchenly.app']),
    );
    final loaded = (await vault.loadAll()).apps[app.id]!;
    expect(loaded.name, 'Kitchenly');
    expect(loaded.bundleIds, ['com.kitchenly.app']);
    expect(loaded.deviceId, vault.deviceId);
  });

  test('newOrganization + putOrganization saves one that loads back', () async {
    final (vault, _) = await create();
    final fresh = vault.newOrganization(name: '  Acme Corp ');
    expect(fresh.name, 'Acme Corp');
    expect(fresh.id, isNot(vault.newOrganization(name: 'Acme Corp').id));
    writes.clear();
    final saved = await vault.putOrganization(fresh);
    expect(writes, ['organizations/${fresh.id}.enc']);
    expect(saved.rev > fresh.rev, isTrue);
    final loaded = (await vault.loadAll()).organizations[fresh.id]!;
    expect(loaded.name, 'Acme Corp');
    expect(loaded.deviceId, vault.deviceId);
    expect(loaded.rev, saved.rev);

    final renamed = await vault.putOrganization(loaded.copyWith(name: 'Acme'));
    expect(renamed.rev > saved.rev, isTrue);
    expect((await vault.loadAll()).organizations[fresh.id]!.name, 'Acme');
  });

  test('a read-only organization is never rewritten', () async {
    final (vault, _) = await create();
    final newer = OrganizationRecord.fromJson({
      ...vault.newOrganization(name: 'Acme').toJson(),
      'schema': recordSchema + 1,
    });
    expect(() => vault.putOrganization(newer), throwsStateError);
  });

  test('deleting an organization writes a tombstone and removes it', () async {
    final (vault, _) = await create();
    final org = await vault.putOrganization(
      vault.newOrganization(name: 'Acme'),
    );
    writes.clear();
    final tombstone = await vault.delete(org.id, TombstoneKind.organization);
    expect(writes, [
      'tombstones/${org.id}.enc',
      '-organizations/${org.id}.enc',
    ]);
    final contents = await vault.loadAll();
    expect(contents.organizations, isEmpty);
    expect(contents.tombstones[org.id]!.kind, TombstoneKind.organization);
    expect(contents.tombstones[org.id]!.rev, tombstone.rev);
  });

  test('a damaged organization is quarantined', () async {
    final (vault, _) = await create();
    final a = await vault.putOrganization(vault.newOrganization(name: 'A'));
    final b = await vault.putOrganization(vault.newOrganization(name: 'B'));
    File('${vault.store.root.path}/organizations/${a.id}.enc')
        .copySync('${vault.store.root.path}/organizations/${b.id}.enc');
    final contents = await vault.loadAll();
    expect(contents.organizations.keys, [a.id]);
    expect(contents.quarantined.single.type, ObjectType.organization);
    expect(contents.quarantined.single.objectId, b.id);
  });

  test('revs keep growing after unlocking on a later run', () async {
    final (vault, _) = await create();
    final first = await addKeystore(vault);
    vault.lock();
    clock = DateTime.utc(2026, 1, 1); // device clock went backwards
    final reopened = await unlock();
    await reopened.loadAll();
    final edited = await reopened.putItem(first.copyWith(title: 'Edited'));
    expect(edited.rev > first.rev, isTrue);
  });

  test('delete writes a tombstone and removes the item', () async {
    final (vault, _) = await create();
    final item = await addKeystore(vault);
    writes.clear();
    final tombstone = await vault.delete(item.id, TombstoneKind.item);
    expect(writes, ['tombstones/${item.id}.enc', '-items/${item.id}.enc']);
    final contents = await vault.loadAll();
    expect(contents.items, isEmpty);
    expect(contents.tombstones[item.id]!.rev, tombstone.rev);
    expect(await vault.readItem(item.id), isNull);
  });

  group('password change', () {
    test('rewrites vault.json and nothing else', () async {
      final (vault, _) = await create();
      await addKeystore(vault);
      writes.clear();
      await vault.changePassword('a brand new password');
      expect(writes, ['vault.json']);
    });

    test(
      'after a recovery-key unlock, the reset writes only vault.json',
      () async {
        final (vault, recoveryKey) = await create();
        await addKeystore(vault);
        vault.lock();
        final recovered = await Vault.unlockWithRecovery(
          crypto: crypto,
          store: store(),
          recoveryKey: recoveryKey,
          deviceId: device,
          now: now,
        );
        writes.clear();
        await recovered.changePassword('a brand new password');
        expect(writes, ['vault.json']);
      },
    );

    test('old password stops working, new one and recovery key work', () async {
      final (vault, recoveryKey) = await create();
      final item = await addKeystore(vault);
      await vault.changePassword('a brand new password');
      vault.lock();

      await expectLater(unlock(), throwsA(isA<WrongPassword>()));
      final byPassword = await unlock('a brand new password');
      expect((await byPassword.readItem(item.id))!.title, 'Upload keystore');

      final byRecovery = await Vault.unlockWithRecovery(
        crypto: crypto,
        store: store(),
        recoveryKey: recoveryKey,
        deviceId: device,
        now: now,
      );
      expect((await byRecovery.readItem(item.id))!.title, 'Upload keystore');
    });
  });

  group('damaged or moved objects', () {
    test('an item copied over another is quarantined, not trusted', () async {
      final (vault, _) = await create();
      final a = await addKeystore(vault);
      final b = await addKeystore(vault);
      File('${dir.path}/items/${a.id}.enc')
          .copySync('${dir.path}/items/${b.id}.enc');

      final contents = await vault.loadAll();
      expect(contents.items.keys, [a.id]);
      expect(contents.quarantined.single.objectId, b.id);
      await expectLater(vault.readItem(b.id), throwsA(isA<DecryptionFailed>()));
    });

    test('a blob that does not match its sha256 is refused', () async {
      final (vault, _) = await create();
      final item = await addKeystore(vault);
      final other = await vault.addAttachment(
        Uint8List.fromList([1, 2, 3]),
        filename: 'other.bin',
      );
      // Point the item's attachment at a different, valid blob.
      final swapped = Attachment(
        blobId: other.blobId,
        filename: 'kitchenly-upload.jks',
        mime: 'application/octet-stream',
        size: item.attachments.single.size,
        sha256: item.attachments.single.sha256,
      );
      await expectLater(
        vault.readAttachment(swapped),
        throwsA(isA<AttachmentCorrupt>()),
      );
    });

    test('a missing or tampered blob is refused', () async {
      final (vault, _) = await create();
      final attachment = (await addKeystore(vault)).attachments.single;
      final blobFile = File('${dir.path}/blobs/${attachment.blobId}.enc');
      final bytes = blobFile.readAsBytesSync()..[40] ^= 1;
      blobFile.writeAsBytesSync(bytes);
      await expectLater(
        vault.readAttachment(attachment),
        throwsA(isA<AttachmentCorrupt>()),
      );
      blobFile.deleteSync();
      await expectLater(
        vault.readAttachment(attachment),
        throwsA(isA<AttachmentCorrupt>()),
      );
    });
  });

  group('device-bound unlock', () {
    Future<Vault> unlockWithKey(Uint8List bytes) => Vault.unlockWithKey(
      crypto: crypto,
      store: store(),
      vaultKey: crypto.keyFromBytes(bytes),
      deviceId: device,
      now: now,
    );

    test('the raw vault key opens the vault', () async {
      final (vault, recovery) = await create();
      recovery.dispose();
      final item = await addKeystore(vault);
      final bytes = vault.withVaultKeyBytes(Uint8List.fromList);
      vault.lock();

      final reopened = await unlockWithKey(bytes);
      expect((await reopened.readItem(item.id))?.title, 'Upload keystore');
    });

    test('a key from before a rotation is refused', () async {
      final (vault, recovery) = await create();
      recovery.dispose();
      final old = vault.withVaultKeyBytes(Uint8List.fromList);
      (await vault.rotateVaultKey(password)).dispose();
      vault.lock();

      await expectLater(unlockWithKey(old), throwsA(isA<VaultKeyMismatch>()));
    });

    test('any other key is refused', () async {
      final (vault, recovery) = await create();
      recovery.dispose();
      vault.lock();
      await expectLater(
        unlockWithKey(crypto.randomBytes(VaultCrypto.keyBytes)),
        throwsA(isA<VaultKeyMismatch>()),
      );
    });
  });

  test('attachments over 25 MiB are refused', () async {
    final (vault, _) = await create();
    await expectLater(
      vault.addAttachment(
        Uint8List(Vault.maxAttachmentBytes + 1),
        filename: 'huge.bin',
      ),
      throwsA(isA<AttachmentTooLarge>()),
    );
  });

  test('a locked vault refuses to work', () async {
    final (vault, _) = await create();
    vault.lock();
    expect(vault.isLocked, isTrue);
    expect(
      () => vault.newItem(type: ItemType.genericSecret, title: 'x'),
      returnsNormally,
      reason: 'building an unsaved item needs no key',
    );
    await expectLater(
      vault.putItem(vault.newItem(type: ItemType.genericSecret, title: 'x')),
      throwsStateError,
    );
  });

  test('refuses to create over an existing vault', () async {
    await create();
    await expectLater(create(), throwsStateError);
  });

  test('a local file opens for its purpose and its vault only', () async {
    final dir = Directory.systemTemp.createTempSync('local_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final crypto = await VaultCrypto.init();
    Future<Vault> make(String name) async {
      final (vault, recovery) = await Vault.create(
        crypto: crypto,
        store: VaultStore(Directory('${dir.path}/$name')),
        password: 'x',
        deviceId: '2530b979-e992-4aaf-8aac-52a2ce7abaf4',
        now: () => DateTime.utc(2026),
        opsLimit: 1,
        memLimit: KdfParams.minMemLimit,
      );
      recovery.dispose();
      return vault;
    }

    final vault = await make('a');
    final other = await make('b');
    final sealed = vault.sealLocal('list', [1, 2, 3]);
    expect(vault.openLocal('list', sealed), [1, 2, 3]);
    for (final open in [
      () => vault.openLocal('other', sealed),
      () => other.openLocal('list', sealed),
      () => vault.openLocal('list', Uint8List(5)),
      () => vault.openLocal('list', Uint8List.fromList(sealed)..[30] ^= 1),
    ]) {
      expect(open, throwsA(isA<DecryptionFailed>()));
    }
  });
}
