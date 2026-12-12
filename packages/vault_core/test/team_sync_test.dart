import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vault_core/vault_core.dart';

/// One person's device.
class _Device {
  _Device(this.identity, this.vault, this.engine);

  final IdentityKeys identity;
  TeamVault vault;
  TeamSyncEngine engine;
}

void main() {
  late VaultCrypto crypto;
  late Directory dir;
  late MemoryBackend bucket;
  late _Device ana;
  var clock = DateTime.utc(2026, 12, 12, 9);
  DateTime now() => clock = clock.add(const Duration(seconds: 1));
  var devices = 0;

  setUpAll(() async => crypto = await VaultCrypto.init());

  VaultStore newStore() =>
      VaultStore(Directory('${dir.path}/device${++devices}/vault'));

  TeamSyncEngine engineFor(
    TeamVault vault, {
    StorageCapabilities capabilities = StorageCapabilities.full,
  }) => TeamSyncEngine(
    vault: vault,
    backend: bucket,
    capabilities: capabilities,
    now: now,
  );

  String deviceId() => VaultKeys.uuidV4(crypto);

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('team_sync_');
    bucket = MemoryBackend();
    final identity = IdentityKeys.generate(crypto);
    final vault = await TeamVault.create(
      crypto: crypto,
      store: newStore(),
      identity: identity,
      vaultName: 'Acme mobile',
      memberName: 'Ana',
      deviceId: deviceId(),
      now: now,
    );
    ana = _Device(identity, vault, engineFor(vault));
    await ana.engine.sync();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<_Device> invite(
    String name, {
    TeamRole role = TeamRole.editor,
    _Device? by,
    IdentityKeys? identity,
  }) async {
    final owner = by ?? ana;
    final who = identity ?? IdentityKeys.generate(crypto);
    final request = JoinRequest.parse(
      crypto,
      JoinRequest.create(who, name).text,
    );
    await owner.engine.addMember(
      request,
      confirmedFingerprint: who.publicKeys.fingerprint,
      role: role,
    );
    final invitation = Invitation.create(owner.vault.vaultId, owner.vault.pin);
    final vault = await TeamSyncEngine.join(
      crypto: crypto,
      store: newStore(),
      identity: who,
      backend: bucket,
      invitation: Invitation.parse(invitation.text),
      confirmedFingerprint: invitation.fingerprint,
      deviceId: deviceId(),
      now: now,
    );
    final device = _Device(who, vault, engineFor(vault));
    await device.engine.sync();
    return device;
  }

  Future<void> restart(_Device d) async {
    final store = VaultStore(d.vault.store.root);
    d.vault.lock();
    d.vault = await TeamVault.open(
      crypto: crypto,
      store: store,
      identity: d.identity,
      deviceId: d.vault.deviceId,
      now: now,
    );
    d.engine = engineFor(d.vault);
  }

  String idOf(_Device d) => d.vault.me.id;

  Future<Item> add(
    _Device d,
    String title, {
    String secret = 's',
    List<int>? file,
  }) async => d.vault.putItem(
    d.vault
        .newItem(
          type: ItemType.genericSecret,
          title: title,
          fields: {
            'value': ItemField(
              value: secret,
              source: FieldSource.user,
              secret: true,
            ),
          },
        )
        .copyWith(
          attachments: [
            if (file != null)
              await d.vault.addAttachment(
                Uint8List.fromList(file),
                filename: '$title.bin',
              ),
          ],
        ),
  );

  Future<void> edit(_Device d, String id, String secret) async {
    final item = (await d.vault.readItem(id))!;
    await d.vault.putItem(
      item.copyWith(
        fields: {
          ...item.fields,
          'value': ItemField(
            value: secret,
            source: FieldSource.user,
            secret: true,
          ),
        },
      ),
    );
  }

  /// Title to secret value and file contents, everything readable.
  Future<Map<String, Object>> contents(_Device d) async {
    final all = await d.vault.loadAll();
    expect(all.quarantined, isEmpty);
    return {
      for (final i in all.items.values)
        i.title: [
          i.fields['value']!.value,
          Conflict.of(i).versions.length,
          for (final a in i.attachments)
            utf8.decode(await d.vault.readAttachment(a)),
        ],
    };
  }

  /// Every record in the bucket opens with [d]'s key.
  Future<void> expectBucketReadable(_Device d) async {
    final prefix = '${d.vault.vaultId}/';
    for (final o in await bucket.list(prefix)) {
      final parts = o.key.substring(prefix.length).split('/');
      if (parts.length != 2 || parts[0] == 'blobs') continue;
      final type = OpenVault.recordTypes.firstWhere(
        (t) => t.folder == parts[0],
      );
      expect(
        d.vault.openRecord(
          type,
          parts[1].replaceAll('.enc', ''),
          (await bucket.get(o.key))!.bytes,
        ),
        isNotNull,
        reason: o.key,
      );
    }
  }

  group('members', () {
    test('two people share items both ways', () async {
      await add(ana, 'Stripe', secret: 'sk', file: utf8.encode('file'));
      await ana.engine.sync();
      final ben = await invite('Ben');
      expect(await contents(ben), {
        'Stripe': ['sk', 0, 'file'],
      });
      await add(ben, 'Sentry');
      await ben.engine.sync();
      await ana.engine.sync();
      expect((await contents(ana)).keys.toSet(), {'Stripe', 'Sentry'});
      await ana.engine.sync();
      expect(ana.vault.names!.members[idOf(ben)], 'Ben');
      expect(ben.vault.names!.vault, 'Acme mobile');
    });

    test('a fingerprint that was not compared stops both steps', () async {
      final ben = IdentityKeys.generate(crypto);
      expect(
        () => ana.engine.addMember(
          JoinRequest.create(ben, 'Ben'),
          confirmedFingerprint: ana.identity.publicKeys.fingerprint,
          role: TeamRole.editor,
        ),
        throwsA(isA<FingerprintNotConfirmed>()),
      );
      expect(
        () => TeamSyncEngine.join(
          crypto: crypto,
          store: newStore(),
          identity: ben,
          backend: bucket,
          invitation: Invitation.create(ana.vault.vaultId, ana.vault.pin),
          confirmedFingerprint: '',
          deviceId: deviceId(),
          now: now,
        ),
        throwsA(isA<FingerprintNotConfirmed>()),
      );
      await ana.engine.sync();
      expect(ana.vault.members.members, hasLength(1));
    });

    test('two owners at once: both changes are made', () async {
      final ben = await invite('Ben', role: TeamRole.owner);
      await ana.engine.sync();
      // Ben adds Cem while Ana, who hasn't seen it, adds Dan.
      final cem = IdentityKeys.generate(crypto);
      final dan = IdentityKeys.generate(crypto);
      await ben.engine.addMember(
        JoinRequest.create(cem, 'Cem'),
        confirmedFingerprint: cem.publicKeys.fingerprint,
        role: TeamRole.editor,
      );
      bucket.failNext(
        StorageOp.put,
        const PreconditionFailed('raced'),
        key: '${ana.vault.vaultId}/vault.json',
      );
      await ana.engine.addMember(
        JoinRequest.create(dan, 'Dan'),
        confirmedFingerprint: dan.publicKeys.fingerprint,
        role: TeamRole.viewer,
      );
      await ben.engine.sync();
      for (final d in [ana, ben]) {
        expect(d.vault.names!.members.values.toSet(), {
          'Ana',
          'Ben',
          'Cem',
          'Dan',
        });
      }
    });

    test('an editor can not change members; a viewer pushes nothing', () async {
      final ben = await invite('Ben');
      expect(() => ben.engine.rename('Mine'), throwsA(isA<NotAnOwner>()));
      final eve = await invite('Eve', role: TeamRole.viewer);
      expect(eve.vault.canEdit, isFalse);
      await add(eve, 'Sneaky');
      bucket.log.clear();
      await eve.engine.sync();
      expect(bucket.log.where((l) => l.startsWith('put')), isEmpty);
      // Promoted, what waited goes out.
      await ana.engine.changeRole(idOf(eve), TeamRole.editor);
      await eve.engine.sync();
      await ana.engine.sync();
      expect((await contents(ana)).keys, contains('Sneaky'));
    });

    test('storage without conditional writes is refused', () async {
      const weak = StorageCapabilities(
        conditionalCreate: true,
        conditionalUpdate: false,
        conditionalDelete: false,
      );
      expect(TeamSyncEngine.canHost(weak), isFalse);
      final engine = engineFor(ana.vault, capabilities: weak);
      await expectLater(engine.rename('X'), throwsA(isA<StorageNotSuitable>()));
      final fresh = await TeamVault.create(
        crypto: crypto,
        store: newStore(),
        identity: ana.identity,
        vaultName: 'Other',
        memberName: 'Ana',
        deviceId: deviceId(),
        now: now,
      );
      await expectLater(
        engineFor(fresh, capabilities: weak).sync(),
        throwsA(isA<StorageNotSuitable>()),
      );
      expect(bucket.keys.where((k) => k.startsWith(fresh.vaultId)), isEmpty);
    });

    test('another device of the same person, from the stored pin', () async {
      await add(ana, 'Stripe');
      await ana.engine.sync();
      final vault = await TeamSyncEngine.fetch(
        crypto: crypto,
        store: newStore(),
        identity: ana.identity,
        backend: bucket,
        vaultId: ana.vault.vaultId,
        pin: MemberListPin.fromJson(ana.vault.pin.toJson()),
        deviceId: deviceId(),
        now: now,
      );
      final second = _Device(ana.identity, vault, engineFor(vault));
      await second.engine.sync();
      expect((await contents(second)).keys, ['Stripe']);
    });
  });

  group('the bucket lies', () {
    late String key;
    setUp(() => key = '${ana.vault.vaultId}/vault.json');

    test('an older vault.json stops sync before anything is read', () async {
      final old = (await bucket.get(key))!.bytes;
      final ben = await invite('Ben');
      await ana.engine.removeMembers({idOf(ben)});
      await bucket.put(key, old);
      bucket.log.clear();
      await add(ana, 'Secret');
      await expectLater(
        ana.engine.sync(),
        throwsA(
          isA<MemberListRejected>().having(
            (e) => e.problem,
            'problem',
            MemberListProblem.rolledBack,
          ),
        ),
      );
      expect(bucket.log.where((l) => l.startsWith('put')), isEmpty);
      expect((await contents(ana)).keys, ['Secret']);
    });

    test('a vault.json by somebody else is refused', () async {
      final (fake, _) = TeamMembership.create(
        crypto,
        identity: IdentityKeys.generate(crypto),
        vaultName: 'Acme mobile',
        memberName: 'Ana',
        now: now(),
        vaultId: ana.vault.vaultId,
      );
      await bucket.put(
        key,
        Uint8List.fromList(utf8.encode(fake.toJsonString())),
      );
      await expectLater(ana.engine.sync(), throwsA(isA<MemberListRejected>()));
    });

    test('damaged wraps after a rotation keep the old copy working', () async {
      final ben = await invite('Ben');
      await add(ben, 'Waiting');
      await ana.engine.rotateKey();
      final good = (await bucket.get(key))!.bytes;
      final json = jsonDecode(utf8.decode(good)) as Map<String, Object?>;
      await bucket.put(
        key,
        Uint8List.fromList(
          utf8.encode(jsonEncode({...json, 'wrapped_vk': <String, Object?>{}})),
        ),
      );
      await expectLater(
        ben.engine.sync(),
        throwsA(isA<MemberKeyUnavailable>()),
      );
      await restart(ben);
      expect((await contents(ben)).keys, ['Waiting']);
      // Repaired by an owner, it goes on, edits included.
      await ana.engine.sealAgain();
      await ben.engine.sync();
      await ana.engine.sync();
      expect((await contents(ana)).keys, ['Waiting']);
    });

    test('vault.json deleted: nothing is written in its place', () async {
      await bucket.delete(key);
      await expectLater(ana.engine.sync(), throwsA(isA<StorageNotFound>()));
      expect(bucket.keys, isNot(contains(key)));
    });
  });

  group('removing a member', () {
    late _Device ben;
    late _Device eve;
    setUp(() async {
      await add(ana, 'Stripe', secret: 'sk', file: utf8.encode('file'));
      await ana.engine.sync();
      ben = await invite('Ben');
      eve = await invite('Eve');
      await ana.engine.sync();
      await ben.engine.sync();
    });

    test('everyone else goes on, under a key they do not get', () async {
      final before = ana.vault.header.current.vkId;
      await ana.engine.removeMembers({idOf(eve)});
      expect(ana.vault.header.current.vkId, isNot(before));
      await expectBucketReadable(ana);

      await expectLater(
        eve.engine.sync(),
        throwsA(isA<RemovedFromVault>().having((e) => e.by, 'by', 'Ana')),
      );
      // Their old copy still opens; nothing new reaches it.
      expect(await contents(eve), {
        'Stripe': ['sk', 0, 'file'],
      });

      final report = await ben.engine.sync();
      expect(report.notices.single, contains('replaced the key'));
      await add(ben, 'New');
      await ben.engine.sync();
      await ana.engine.sync();
      final want = {
        'Stripe': ['sk', 0, 'file'],
        'New': ['s', 0],
      };
      expect(await contents(ana), want);
      expect(await contents(ben), want);
      await restart(eve);
      await expectLater(eve.engine.sync(), throwsA(isA<RemovedFromVault>()));
      expect((await contents(eve)).keys, isNot(contains('New')));
    });

    test(
      'nothing to merge and no conflict on a device that only read',
      () async {
        await ana.engine.rotateKey();
        final report = await ben.engine.sync();
        expect(report.conflicts, 0);
        expect(report.unreadable, 0);
        expect(report.merged, 0);
      },
    );

    test('edits waiting on another device survive it', () async {
      final id = (await ben.vault.loadAll()).items.keys.single;
      await edit(ben, id, 'sk-2');
      await add(ben, 'Offline', file: utf8.encode('mine'));
      await ana.engine.removeMembers({idOf(eve)});
      final report = await ben.engine.sync();
      expect(report.conflicts, 0);
      await ana.engine.sync();
      expect(await contents(ana), {
        'Stripe': ['sk-2', 0, 'file'],
        'Offline': ['s', 0, 'mine'],
      });
    });

    test('an edit written just after the key changed is not lost', () async {
      final id = (await ben.vault.loadAll()).items.keys.single;
      await edit(ben, id, 'sk-late');
      // Ben has pulled; his push lands right after Ana's vault.json.
      final racing = _AfterPut(bucket, '${ana.vault.vaultId}/vault.json', () {
        return ben.engine.sync();
      });
      final engine = TeamSyncEngine(
        vault: ana.vault,
        backend: racing,
        capabilities: StorageCapabilities.full,
        now: now,
      );
      await engine.removeMembers({idOf(eve)});
      await ben.engine.sync();
      await ana.engine.sync();
      for (final d in [ana, ben]) {
        expect((await contents(d))['Stripe'], ['sk-late', 0, 'file']);
      }
      await expectBucketReadable(ana);
    });

    test(
      'a device that missed two rotations keeps one copy of each file',
      () async {
        final id = (await ben.vault.loadAll()).items.keys.single;
        await edit(ben, id, 'sk-2');
        await ana.engine.rotateKey();
        await ana.engine.rotateKey();
        await ben.engine.sync();
        await ana.engine.sync();
        expect((await contents(ana))['Stripe'], ['sk-2', 0, 'file']);
        expect((await contents(ben))['Stripe'], ['sk-2', 0, 'file']);
      },
    );

    test('the files of a conflict survive a rotation', () async {
      final item = (await ben.vault.loadAll()).items.values.single;
      final file = await ben.vault.addAttachment(
        Uint8List.fromList([4, 2]),
        filename: 'old.jks',
      );
      final version = Item.fromJson({
        ...item.copyWith(attachments: [file]).toJson(),
        'rev': item.rev.tick(now()).toString(),
      });
      await ben.vault.putItem(
        withConflict(item, Conflict()..addVersion(version)),
      );
      await ben.engine.sync();
      await ana.engine.sync();
      // Ben edits the item while the key changes twice without him.
      await edit(ben, item.id, 'sk-2');
      await ana.engine.rotateKey();
      await ana.engine.rotateKey();
      await ben.engine.sync();
      await ana.engine.sync();
      for (final d in [ana, ben]) {
        final stored = (await d.vault.loadAll()).items[item.id]!;
        final kept = Conflict.of(stored).versions.single.attachments.single;
        expect(
          await d.vault.store.list(ObjectType.blob),
          contains(kept.blobId),
        );
        expect(await d.vault.readAttachment(kept), [4, 2]);
      }
    });

    test('offline: nobody was removed, and nothing changed', () async {
      bucket.failNext(StorageOp.list, const StorageUnavailable('offline'));
      await expectLater(
        ana.engine.removeMembers({idOf(eve)}),
        throwsA(isA<StorageUnavailable>()),
      );
      await eve.engine.sync();
      expect(ana.vault.members.members, hasLength(3));
    });

    test('no answer, it had not arrived: the next sync sends it', () async {
      bucket.failNext(
        StorageOp.put,
        const StorageUnavailable('timeout'),
        key: '${ana.vault.vaultId}/vault.json',
      );
      await expectLater(
        ana.engine.removeMembers({idOf(eve)}),
        throwsA(isA<RemovalUnconfirmed>()),
      );
      await eve.engine.sync(); // still a member
      await restart(ana);
      expect(ana.vault.pendingRotation, isNotNull);
      await ana.engine.sync();
      expect(ana.vault.pendingRotation, isNull);
      await expectLater(eve.engine.sync(), throwsA(isA<RemovedFromVault>()));
      await expectBucketReadable(ana);
    });

    test('no answer, it had arrived: the next sync finishes it', () async {
      final engine = TeamSyncEngine(
        vault: ana.vault,
        backend: _LostAnswer(bucket, '${ana.vault.vaultId}/vault.json'),
        capabilities: StorageCapabilities.full,
        now: now,
      );
      await expectLater(
        engine.removeMembers({idOf(eve)}),
        throwsA(isA<RemovalUnconfirmed>()),
      );
      await ana.engine.sync();
      expect(ana.vault.members.members, hasLength(2));
      await expectBucketReadable(ana);
    });

    test('no answer, and another owner was first: it is dropped', () async {
      await ana.engine.changeRole(idOf(ben), TeamRole.owner);
      await ben.engine.sync();
      bucket.failNext(
        StorageOp.put,
        const StorageUnavailable('timeout'),
        key: '${ana.vault.vaultId}/vault.json',
      );
      await expectLater(
        ana.engine.removeMembers({idOf(eve)}),
        throwsA(isA<RemovalUnconfirmed>()),
      );
      await ben.engine.rename('Acme');
      final report = await ana.engine.sync();
      expect(report.notices.single, contains('Another owner'));
      expect(ana.vault.members.members, hasLength(3));
      await ana.engine.removeMembers({idOf(eve)});
      expect(ana.vault.members.members, hasLength(2));
    });

    test(
      'the device that rotated never comes back: an editor finishes',
      () async {
        for (var i = 0; i < 5; i++) {
          await add(ana, 'Item $i', secret: '$i', file: utf8.encode('f$i'));
        }
        await ana.engine.sync();
        await ben.engine.sync();
        final dying = TeamSyncEngine(
          vault: ana.vault,
          backend: _DiesAfter(bucket, '${ana.vault.vaultId}/vault.json', 2),
          capabilities: StorageCapabilities.full,
          now: now,
        );
        await expectLater(
          dying.removeMembers({idOf(eve)}),
          throwsA(isA<StorageUnavailable>()),
        );
        final want = await contents(ben);
        await ben.engine.sync();
        await expectBucketReadable(ben);
        expect(await contents(ben), want);
        // Ana does come back, later, and has nothing to add.
        await restart(ana);
        await ana.engine.sync();
        expect(await contents(ana), want);
      },
    );

    test('an object planted under the old key is never opened', () async {
      // Eve keeps her copy of the vault, key included, and her bucket key.
      final planted = await add(eve, 'Planted', secret: 'evil');
      final bytes = (await eve.vault.store.read(ObjectType.item, planted.id))!;
      final id = (await eve.vault.loadAll()).items.values
          .firstWhere((i) => i.title == 'Stripe')
          .id;
      await edit(eve, id, 'evil');
      final changed = (await eve.vault.store.read(ObjectType.item, id))!;
      await ana.engine.removeMembers({idOf(eve)});
      await ben.engine.sync();

      await bucket.put('${ana.vault.vaultId}/items/${planted.id}.enc', bytes);
      await bucket.put('${ana.vault.vaultId}/items/$id.enc', changed);
      for (final d in [ana, ben]) {
        final report = await d.engine.sync();
        expect(report.unreadable, 2);
        expect(await contents(d), {
          'Stripe': ['sk', 0, 'file'],
        });
      }
      // And it doesn't stop anybody's other work.
      await edit(ben, id, 'sk-3');
      await add(ben, 'Fine');
      await ben.engine.sync();
      await ana.engine.sync();
      expect((await contents(ana)).keys, contains('Fine'));
      expect((await contents(ben))['Stripe'], ['sk-3', 0, 'file']);
    });

    test('a crash at any point of taking a new key is finished', () async {
      final id = (await ben.vault.loadAll()).items.keys.single;
      await edit(ben, id, 'sk-2');
      await ana.engine.rotateKey();
      final root = ben.vault.store.root;
      final saved = Directory('${dir.path}/saved')..createSync();
      _copy(root.parent, saved);
      for (var crashAt = 1; ; crashAt++) {
        ben.vault.lock();
        root.parent.deleteSync(recursive: true);
        _copy(saved, root.parent);
        var writes = 0;
        ben.vault = await TeamVault.open(
          crypto: crypto,
          store: VaultStore(
            root,
            onWrite: (_) {
              if (++writes == crashAt) throw const _Crash();
            },
          ),
          identity: ben.identity,
          deviceId: ben.vault.deviceId,
          now: now,
        );
        ben.engine = engineFor(ben.vault);
        var crashed = false;
        try {
          await ben.engine.sync();
        } on _Crash {
          crashed = true;
        }
        await restart(ben);
        await ben.engine.sync();
        final got = await contents(ben);
        expect(got.keys, ['Stripe'], reason: 'write $crashAt');
        expect((got['Stripe']! as List).first, 'sk-2', reason: '$crashAt');
        expect((got['Stripe']! as List).last, 'file', reason: '$crashAt');
        if (!crashed) {
          expect(crashAt, greaterThan(8));
          break;
        }
      }
    });
  });

  test('three devices, random edits and rotations: nothing is lost', () async {
    for (var seed = 1; seed <= 20; seed++) {
      final random = Random(seed);
      dir.deleteSync(recursive: true);
      dir.createSync();
      bucket = MemoryBackend();
      final identity = IdentityKeys.generate(crypto);
      final vault = await TeamVault.create(
        crypto: crypto,
        store: newStore(),
        identity: identity,
        vaultName: 'Acme',
        memberName: 'Ana',
        deviceId: deviceId(),
        now: now,
      );
      ana = _Device(identity, vault, engineFor(vault));
      await ana.engine.sync();
      final ben = await invite('Ben', role: TeamRole.owner);
      final cem = await invite('Cem');
      final all = [ana, ben, cem];
      final written = <String>{};
      final replaced = <String>{};
      for (var step = 0; step < 40; step++) {
        final d = all[random.nextInt(3)];
        switch (random.nextInt(10)) {
          case < 3:
            final secret = 'secret-$seed-$step';
            written.add(secret);
            await add(
              d,
              'Item $step',
              secret: secret,
              file: random.nextBool() ? utf8.encode('file $step') : null,
            );
          case < 6:
            final known = (await d.vault.loadAll()).items;
            final items = known.keys.toList();
            if (items.isEmpty) continue;
            final id = items[random.nextInt(items.length)];
            replaced.add(known[id]!.fields['value']!.value);
            final secret = 'secret-$seed-$step';
            written.add(secret);
            await edit(d, id, secret);
          case < 9:
            await d.engine.sync();
          case _:
            if (d != cem) await d.engine.rotateKey();
        }
      }
      for (var i = 0; i < 4; i++) {
        for (final d in all) {
          await d.engine.sync();
        }
      }
      final end = await contents(ana);
      expect(await contents(ben), end, reason: 'seed $seed');
      expect(await contents(cem), end, reason: 'seed $seed');
      await expectBucketReadable(cem);
      // Every secret is still somewhere, as the value or in a conflict,
      // unless somebody who could see it typed over it.
      for (final d in all) {
        final kept = <String>{};
        for (final i in (await d.vault.loadAll()).items.values) {
          kept.add(i.fields['value']!.value);
          for (final v in Conflict.of(i).versions) {
            kept.add(v.fields['value']!.value);
          }
        }
        expect(kept.difference(written), isEmpty);
        expect(
          written.difference(replaced).difference(kept),
          isEmpty,
          reason: 'seed $seed',
        );
      }
    }
    // Thousands of small files: slow on Windows.
  }, timeout: const Timeout(Duration(minutes: 5)));
}

void _copy(Directory from, Directory to) {
  for (final f in from.listSync(recursive: true).whereType<File>()) {
    File('${to.path}${f.path.substring(from.path.length)}')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(f.readAsBytesSync());
  }
}

class _Crash implements Exception {
  const _Crash();
}

/// Passes everything on to [inner].
abstract class _Wrapped implements StorageBackend {
  _Wrapped(this.inner);

  final StorageBackend inner;

  @override
  Future<List<RemoteObject>> list(String prefix) => inner.list(prefix);

  @override
  Future<RemoteBody?> get(String key) => inner.get(key);

  @override
  Future<void> delete(String key, {String? ifMatch}) =>
      inner.delete(key, ifMatch: ifMatch);
}

/// Runs [then] once, right after [key] was written.
class _AfterPut extends _Wrapped {
  _AfterPut(super.inner, this.key, this.then);

  final String key;
  final Future<void> Function() then;
  bool _done = false;

  @override
  Future<String> put(
    String key,
    Uint8List bytes, {
    WriteCondition condition = const WriteCondition.always(),
  }) async {
    final etag = await inner.put(key, bytes, condition: condition);
    if (key == this.key && !_done) {
      _done = true;
      await then();
    }
    return etag;
  }
}

/// Writes [key], then says the connection was lost.
class _LostAnswer extends _Wrapped {
  _LostAnswer(super.inner, this.key);

  final String key;

  @override
  Future<String> put(
    String key,
    Uint8List bytes, {
    WriteCondition condition = const WriteCondition.always(),
  }) async {
    final etag = await inner.put(key, bytes, condition: condition);
    if (key == this.key) throw const StorageUnavailable('timeout');
    return etag;
  }
}

/// Stops taking writes [left] writes after [key].
class _DiesAfter extends _Wrapped {
  _DiesAfter(super.inner, this.key, this.left);

  final String key;
  int left;
  bool _armed = false;

  @override
  Future<String> put(
    String key,
    Uint8List bytes, {
    WriteCondition condition = const WriteCondition.always(),
  }) {
    if (_armed && left-- <= 0) throw const StorageUnavailable('gone');
    if (key == this.key) _armed = true;
    return inner.put(key, bytes, condition: condition);
  }
}
