import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vault_core/vault_core.dart';

const device = '2530b979-e992-4aaf-8aac-52a2ce7abaf4';

void main() {
  late VaultCrypto crypto;
  late Directory dir;
  late IdentityKeys ana;
  late IdentityKeys ben;
  late IdentityKeys eve;
  late TeamVaultHeader header;
  late SecureKey vk;
  late String eveId;
  final now = DateTime.utc(2026, 12, 12, 9);
  final file = Uint8List.fromList(List.generate(3000, (i) => i % 251));

  setUpAll(() async => crypto = await VaultCrypto.init());

  File journal() => File('${dir.path}.rotation');

  Future<void> put(VaultStore store, SyncedRecord record) => store.write(
    record.objectType,
    record.id,
    Envelope.seal(
      crypto,
      slot: ObjectSlot(
        vaultId: header.vaultId,
        objectId: record.id,
        type: record.objectType,
      ),
      key: vk,
      plaintext: Uint8List.fromList(encodeRecord(record)),
    ),
  );

  /// Ana's vault with Ben and Eve, an item with a file, an app, an
  /// organization and a tombstone.
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('team_rotation_');
    ana = IdentityKeys.generate(crypto);
    ben = IdentityKeys.generate(crypto);
    eve = IdentityKeys.generate(crypto);
    (header, vk) = TeamMembership.create(
      crypto,
      identity: ana,
      vaultName: 'Acme mobile',
      memberName: 'Ana',
      now: now,
    );
    for (final (who, name) in [(ben, 'Ben'), (eve, 'Eve')]) {
      header = TeamMembership.addMember(
        crypto,
        header,
        owner: ana,
        vaultKey: vk,
        request: JoinRequest.create(who, name),
        role: TeamRole.editor,
        now: now,
      );
    }
    eveId = header.current.memberWith(eve.publicKeys)!.id;

    final store = VaultStore(dir);
    await store.open();
    await store.writeTeamHeader(header);
    final blobId = VaultKeys.uuidV4(crypto);
    await store.write(
      ObjectType.blob,
      blobId,
      Envelope.seal(
        crypto,
        slot: ObjectSlot(
          vaultId: header.vaultId,
          objectId: blobId,
          type: ObjectType.blob,
        ),
        key: vk,
        plaintext: file,
      ),
    );
    final rev = Hlc.zero(device);
    await put(
      store,
      Item(
        id: VaultKeys.uuidV4(crypto),
        typeName: ItemType.genericFile.wireName,
        title: 'Keystore',
        fields: const {
          'password': ItemField(
            value: 's3cr3t',
            source: FieldSource.user,
            secret: true,
          ),
        },
        attachments: [
          Attachment(
            blobId: blobId,
            filename: 'upload.jks',
            mime: 'application/octet-stream',
            size: file.length,
            sha256: VaultCrypto.sha256(file)
                .map((b) => b.toRadixString(16).padLeft(2, '0'))
                .join(),
          ),
        ],
        createdAt: now,
        updatedAt: now,
        rev: rev,
        deviceId: device,
      ),
    );
    await put(
      store,
      AppRecord(
        id: VaultKeys.uuidV4(crypto),
        name: 'Kitchenly',
        createdAt: now,
        updatedAt: now,
        rev: rev,
        deviceId: device,
      ),
    );
    await put(
      store,
      OrganizationRecord(
        id: VaultKeys.uuidV4(crypto),
        name: 'Globex',
        createdAt: now,
        updatedAt: now,
        rev: rev,
        deviceId: device,
      ),
    );
    await put(
      store,
      Tombstone(
        id: VaultKeys.uuidV4(crypto),
        kind: TombstoneKind.item,
        deletedAt: now,
        rev: rev,
        deviceId: device,
      ),
    );
  });
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    if (journal().existsSync()) journal().deleteSync();
  });

  /// What [key] opens in the store: titles and file contents. Null for an
  /// object it doesn't open.
  Future<List<Object?>> contents(SecureKey key) async {
    final store = VaultStore(dir);
    final out = <Object?>[];
    for (final type in Vault.recordTypes) {
      for (final id in await store.list(type)) {
        final slot = ObjectSlot(
          vaultId: header.vaultId,
          objectId: id,
          type: type,
        );
        try {
          final record = decodeRecord(
            type,
            Envelope.open(
              crypto,
              slot: slot,
              key: key,
              envelope: (await store.read(type, id))!,
            ),
          );
          switch (record) {
            case final Item item:
              out.addAll([item.title, item.fields['password']!.value]);
              for (final a in item.attachments) {
                final blob = await store.read(ObjectType.blob, a.blobId);
                out.add(
                  Envelope.open(
                    crypto,
                    slot: ObjectSlot(
                      vaultId: header.vaultId,
                      objectId: a.blobId,
                      type: ObjectType.blob,
                    ),
                    key: key,
                    envelope: blob!,
                  ),
                );
              }
            case final AppRecord app:
              out.add(app.name);
            case final OrganizationRecord org:
              out.add(org.name);
            case final Tombstone tombstone:
              out.add(tombstone.kind);
          }
        } on DecryptionFailed {
          out.add(null);
        }
      }
    }
    return out;
  }

  final everything = [
    'Keystore',
    's3cr3t',
    file,
    'Kitchenly',
    'Globex',
    TombstoneKind.item,
  ];

  Future<TeamRotation> begin({
    VaultStore? store,
    IdentityKeys? owner,
    Set<String>? remove,
  }) => TeamRotation.begin(
    crypto,
    store: store ?? VaultStore(dir),
    header: header,
    vaultKey: vk,
    owner: owner ?? ana,
    now: now,
    remove: remove ?? {eveId},
  );

  Future<TeamRotation?> pending({VaultStore? store, SecureKey? key}) async =>
      TeamRotation.pending(
        crypto,
        store: store ?? VaultStore(dir),
        header: await VaultStore(dir).readTeamHeader(),
        vaultKey: key ?? vk,
      );

  test('removes a member: everything moves to a key they never get', () async {
    expect(await contents(vk), everything);
    final rotation = await begin();
    expect(rotation.next.current.version, header.current.version + 1);
    final newVk = await rotation.finish();

    final after = await VaultStore(dir).readTeamHeader()
      ..verify(crypto, vaultId: header.vaultId, pin: header.pin);
    expect(newVk, isNot(vk));
    expect(after.openVaultKey(crypto, ana), newVk);
    expect(after.openVaultKey(crypto, ben), newVk);
    expect(() => after.openVaultKey(crypto, eve), throwsA(isA<NotAMember>()));
    expect(after.wrappedVk.keys, isNot(contains(eveId)));
    expect(
      MemberNames.open(crypto, after.current, newVk)!.members.values,
      unorderedEquals(['Ana', 'Ben']),
    );

    expect(await contents(newVk), everything);
    expect(await contents(vk), [null, null, null, null]);
    expect(await VaultStore(dir).list(ObjectType.blob), hasLength(1));
    expect(journal().existsSync(), isFalse);
    expect(MemberNames.open(crypto, after.current, vk), isNull);
  });

  test('a removed member gets nothing from the old wraps either', () async {
    final rotation = await begin();
    await rotation.finish();
    // Eve keeps her old wrap and puts it back under her old id.
    final after = await VaultStore(dir).readTeamHeader();
    expect(
      () => MemberWrap.open(
        crypto,
        identity: eve,
        vaultId: after.vaultId,
        memberId: eveId,
        vkId: after.current.vkId,
        wrapped: header.wrappedVk[eveId]!,
      ),
      throwsA(isA<MemberKeyUnavailable>()),
    );
  });

  test('the key alone can be rotated, nobody removed', () async {
    final newVk = await (await begin(remove: {})).finish();
    final after = await VaultStore(dir).readTeamHeader();
    expect(after.current.members, hasLength(3));
    expect(after.openVaultKey(crypto, eve), newVk);
    expect(await contents(newVk), everything);
  });

  test('who may not, and who can not be removed', () async {
    final writes = <String>[];
    final store = VaultStore(dir, onWrite: writes.add);
    final anaId = header.current.memberWith(ana.publicKeys)!.id;
    await expectLater(
      begin(store: store, owner: ben),
      throwsA(isA<NotAnOwner>()),
    );
    await expectLater(
      begin(store: store, remove: {anaId}),
      throwsA(isA<CannotRemoveYourself>()),
    );
    await expectLater(
      begin(store: store, remove: {header.vaultId}),
      throwsA(isA<NotAMember>()),
    );
    expect(writes, isEmpty);
  });

  test('a change that only drops a member is refused without a new key', () {
    expect(
      () => TeamMembership.next(
        crypto,
        header,
        owner: ana,
        vaultKey: vk,
        members: [
          for (final m in header.current.members)
            if (m.id != eveId) m,
        ],
        now: now,
      ),
      throwsArgumentError,
    );
  });

  group('before the bucket has it', () {
    test('nothing but the journal is written', () async {
      final writes = <String>[];
      await begin(store: VaultStore(dir, onWrite: writes.add));
      expect(writes, ['../rotation journal']);
      expect(await contents(vk), everything);
      expect(
        (await VaultStore(dir).readTeamHeader()).toJsonString(),
        header.toJsonString(),
      );
    });

    test('giving up leaves the vault as it was', () async {
      await (await begin()).abandon();
      expect(journal().existsSync(), isFalse);
      expect(await contents(vk), everything);
      expect(await pending(), isNull);
    });

    test('a second rotation can not start over it', () async {
      await begin();
      final before = journal().readAsBytesSync();
      await expectLater(begin(), throwsA(isA<RotationPending>()));
      expect(journal().readAsBytesSync(), before);
    });

    test(
      'overtaken by another change, it no longer stands in the way',
      () async {
        await begin();
        // Another owner renamed the vault first; the key is the same.
        header = TeamMembership.rename(
          crypto,
          header,
          owner: ana,
          vaultKey: vk,
          vaultName: 'Acme',
          now: now,
        );
        await VaultStore(dir).writeTeamHeader(header);
        final newVk = await (await begin()).finish();
        expect(await contents(newVk), everything);
        final after = await VaultStore(dir).readTeamHeader();
        expect(MemberNames.open(crypto, after.current, newVk)!.vault, 'Acme');
      },
    );

    test('the keys can be dropped and found again', () async {
      final rotation = await begin()
        ..dispose()
        ..dispose();
      await expectLater(rotation.finish(), throwsStateError);
      await expectLater(rotation.abandon(), throwsStateError);
      final found = (await pending())!;
      expect(await contents(await found.finish()), everything);
      await expectLater(found.finish(), throwsStateError);
    });

    test('the journal gives back the same vault.json', () async {
      final rotation = await begin();
      final found = (await pending())!;
      expect(found.isCommitted, isFalse);
      expect(found.vaultJson, rotation.vaultJson);
      expect(await contents(await found.finish()), everything);
    });
  });

  test('a crash at any write is finished from the journal', () async {
    // Count the writes of a whole run, on a copy.
    var total = 0;
    final rehearsal = Directory.systemTemp.createTempSync('team_rehearsal_');
    addTearDown(() => rehearsal.deleteSync(recursive: true));
    void copy(Directory from, Directory to) {
      for (final f in from.listSync(recursive: true).whereType<File>()) {
        File('${to.path}${f.path.substring(from.path.length)}')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(f.readAsBytesSync());
      }
    }

    copy(dir, rehearsal);
    final rotation = await begin(
      store: VaultStore(rehearsal, onWrite: (_) => total++),
    );
    await rotation.finish();
    expect(total, greaterThan(8));

    final original = Directory.systemTemp.createTempSync('team_original_');
    addTearDown(() => original.deleteSync(recursive: true));
    copy(dir, original);

    for (var crashAt = 1; crashAt <= total; crashAt++) {
      dir.deleteSync(recursive: true);
      if (journal().existsSync()) journal().deleteSync();
      copy(original, dir);

      var writes = 0;
      final crashing = VaultStore(
        dir,
        onWrite: (_) {
          if (++writes == crashAt) throw const _Crash();
        },
      );
      await expectLater(
        () async => (await begin(store: crashing)).finish(),
        throwsA(isA<_Crash>()),
        reason: 'write $crashAt of $total',
      );

      // Restart: the local vault.json says which key is current.
      final store = VaultStore(dir);
      final local = await store.readTeamHeader();
      final key = local.openVaultKey(crypto, ana);
      final found = await TeamRotation.pending(
        crypto,
        store: store,
        header: local,
        vaultKey: key,
      );
      final SecureKey current;
      if (found == null) {
        expect(local.current.version, header.current.version + 1);
        current = key;
      } else {
        if (found.isCommitted) {
          await expectLater(found.abandon(), throwsStateError);
        }
        current = await found.finish();
      }
      expect(await contents(current), everything, reason: 'write $crashAt');
      expect(journal().existsSync(), isFalse);
    }
  });

  group('the journal', () {
    test('says nothing without the old key', () async {
      await begin();
      final bytes = journal().readAsBytesSync();
      expect(String.fromCharCodes(bytes), isNot(contains('devvault')));
      // With another key it is taken for a finished rotation's leftover.
      expect(await pending(key: crypto.randomKey()), isNull);
      expect(journal().existsSync(), isFalse);
    });

    test('changed or cut short, it is dropped', () async {
      await begin();
      final bytes = journal().readAsBytesSync();
      for (final bad in [
        Uint8List.fromList(bytes)..[100] ^= 1,
        bytes.sublist(0, 10),
        Uint8List(0),
      ]) {
        journal().writeAsBytesSync(bad);
        expect(await pending(), isNull);
        expect(await contents(vk), everything);
      }
    });

    test('with a vault.json nobody trusted signed, it is refused', () async {
      for (final committed in [false, true]) {
        // Sealed properly with the old key, which Eve has too.
        final (theirs, theirKey) = TeamMembership.create(
          crypto,
          identity: eve,
          vaultName: 'Acme mobile',
          memberName: 'Ana',
          now: now,
          vaultId: header.vaultId,
        );
        final next = TeamMembership.sealAgain(
          crypto,
          theirs,
          owner: eve,
          vaultKey: theirKey,
          now: now,
        );
        final nonce = crypto.randomBytes(24);
        final sealed = crypto.aeadEncrypt(
          message: Uint8List.fromList([
            committed ? 1 : 0,
            ...theirKey.extractBytes(),
            ...next.toJsonString().codeUnits,
          ]),
          additionalData: VaultCrypto.utf8Bytes(
            '${TeamRotation.journalLabel}|${header.vaultId}'
            '|${header.current.vkId}',
          ),
          nonce: nonce,
          key: vk,
        );
        journal().writeAsBytesSync([...nonce, ...sealed]);
        if (committed) {
          await expectLater(pending(), throwsA(isA<MemberListRejected>()));
        } else {
          expect(await pending(), isNull);
        }
        expect(journal().existsSync(), committed);
      }
    });
  });

  test('a personal vault refuses to open the folder', () async {
    await expectLater(
      VaultStore(dir).readHeader(),
      throwsA(isA<UnsupportedFormatVersion>()),
    );
    await expectLater(
      Vault.unlock(
        crypto: crypto,
        store: VaultStore(dir),
        password: 'x',
        deviceId: device,
        now: () => now,
      ),
      throwsA(isA<UnsupportedFormatVersion>()),
    );
  });
}

class _Crash implements Exception {
  const _Crash();
}
