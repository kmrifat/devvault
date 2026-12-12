// The team vault vectors (SPEC §11), written by gen_vectors.dart into
// docs/format/vectors/team.json. They have their own random stream, so the
// personal vectors never move because of them.
//
// Sections are generated in a fixed order and each takes its randomness from
// the same stream: add new ones at the end.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vault_core/vault_core.dart';

Future<void> generateTeam(Directory out) async {
  // ignore: invalid_use_of_visible_for_testing_member
  final crypto = await VaultCrypto.withFixedRandom(
    utf8.encode('devvault team vectors v1'),
  );
  final ana = IdentityKeys.generate(crypto);
  final ben = IdentityKeys.generate(crypto);

  final vectors = <String, Object?>{
    'about': 'DevVault team vault test vectors. See docs/format/SPEC.md §11.',
    'identities': [
      for (final (name, identity) in [('Ana', ana), ('Ben Çelik', ben)])
        {
          'name': name,
          // A test seed. A real one is only ever stored encrypted.
          'seed': identity.toStored()['seed'],
          'printed': identity.toPrinted(),
          ...identity.publicKeys.toJson(),
          'fingerprint': identity.publicKeys.fingerprint,
          'join_request': JoinRequest.create(identity, name).text,
        },
    ],
    'member_wraps': _memberWraps(crypto, [ana, ben]),
    ..._memberLists(crypto, [ana, ben]),
    'vault_json': _vaultJson(crypto, ana, ben),
  };
  File('${out.path}/team.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(vectors)}\n',
  );
  await _miniTeamVault(crypto, out, ana, ben);
}

/// SPEC §11.7: wraps that open, and wraps a reader must refuse.
List<Map<String, Object?>> _memberWraps(
  VaultCrypto crypto,
  List<IdentityKeys> identities,
) {
  const vaultId = '7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e';
  const memberId = '0d1c5e7a-2b3c-4d5e-8f60-718293a4b5c6';
  const otherId = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
  final vk = crypto.randomKey();
  final otherVk = crypto.randomKey();

  Uint8List seal({
    int to = 0,
    String vault = vaultId,
    String member = memberId,
    SecureKey? key,
  }) => MemberWrap.seal(
    crypto,
    vaultId: vault,
    memberId: member,
    boxPublic: identities[to].publicKeys.boxPublic,
    vaultKey: key ?? vk,
  );
  final good = seal();
  // Each is opened by identity 0, in vaultId, as memberId.
  return [
    for (final (about, wrapped, opens) in [
      ('Opens.', good, true),
      ('Sealed to another identity.', seal(to: 1), false),
      ('For another vault.', seal(vault: otherId), false),
      ('For another member.', seal(member: otherId), false),
      ('Another key than vk_id names.', seal(key: otherVk), false),
      ('One bit changed.', Uint8List.fromList(good)..[60] ^= 1, false),
      ('Truncated.', good.sublist(0, good.length - 1), false),
    ])
      {
        'about': about,
        'identity': 0,
        'vault_id': vaultId,
        'member_id': memberId,
        'vk_id': VaultKeys.vkId(crypto, vk),
        'wrapped': base64.encode(wrapped),
        'vk': opens ? base64.encode(vk.extractBytes()) : null,
      },
  ];
}

/// SPEC §11.5, §11.6, §11.8: one signed list with its names and its
/// invitation, and files of lists checked against a pin.
Map<String, Object?> _memberLists(
  VaultCrypto crypto,
  List<IdentityKeys> identities,
) {
  const vaultId = '7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e';
  final vk = crypto.randomKey();
  final eve = IdentityKeys.generate(crypto);
  final people = [...identities, eve];
  const names = ['Ana', 'Ben Çelik', 'Eve'];
  final ids = [for (final _ in people) VaultKeys.uuidV4(crypto)];

  SignedMemberList list(
    int version,
    Map<int, String> roles, {
    int by = 0,
    SignedMemberList? after,
  }) {
    final at = DateTime.utc(2026, 12, 12, 9, version);
    return SignedMemberList.sign(
      people[by],
      MemberList(
        vaultId: vaultId,
        version: version,
        vkId: VaultKeys.vkId(crypto, vk),
        signedBy: ids[by],
        signedAt: at,
        previous: after?.hash,
        members: [
          for (final MapEntry(key: i, value: role) in roles.entries)
            TeamMember(
              id: ids[i],
              keys: people[i].publicKeys,
              roleName: role,
              addedAt: DateTime.utc(2026, 12, 12, 9),
            ),
        ],
        names: MemberNames(
          vault: 'Acme mobile',
          members: {for (final i in roles.keys) ids[i]: names[i]},
        ).seal(crypto, vaultId, vk),
      ),
    );
  }

  final one = list(1, {0: 'owner', 1: 'editor'});
  final otherOne = list(1, {0: 'owner', 1: 'viewer'});
  final two = list(2, {0: 'owner', 1: 'owner'}, after: one);
  final three = list(3, {1: 'owner'}, by: 1, after: two); // Ben removes Ana
  final byEve = list(2, {0: 'owner', 2: 'owner'}, by: 2, after: one);
  final byEditor = list(2, {0: 'owner', 1: 'owner'}, by: 1, after: one);
  final byRemoved = list(4, {0: 'owner', 1: 'owner'}, after: three);
  final pinOne = MemberListPin.of(one);
  final pinThree = MemberListPin.of(three);

  /// [entry] with other bytes or another signature.
  Map<String, Object?> altered(
    SignedMemberList entry, {
    List<int>? bytes,
    List<int>? signature,
  }) => {
    'list': base64.encode(bytes ?? entry.bytes),
    'signature': base64.encode(signature ?? entry.signature),
  };
  List<int> replaced(String from, String to) =>
      utf8.encode(utf8.decode(one.bytes).replaceFirst(from, to));

  final cases = <(String, MemberListPin, List<SignedMemberList>)>[
    ('The pinned list itself.', pinOne, [one]),
    ('Owners changed twice since the pin.', pinOne, [one, two, three]),
    ('Lists older than the pin are skipped.', pinThree, [one, two, three]),
    ('Signed by somebody unknown.', pinOne, [one, byEve]),
    ('Signed by an editor.', pinOne, [one, byEditor]),
    ('A link is missing.', pinOne, [one, three]),
    (
      'Signed by an owner after their removal.',
      pinThree,
      [one, two, three, byRemoved],
    ),
    ('Older than the pin.', pinThree, [one, two]),
    ('Another list under the pinned version.', pinOne, [otherOne]),
  ];
  // Files no client writes: each is one change away from a good one.
  final files = <(String, MemberListPin, List<Map<String, Object?>>)>[
    for (final (about, pin, lists) in cases)
      (about, pin, [for (final l in lists) l.toJson()]),
    (
      'A list older than the pin was changed.',
      pinThree,
      [
        altered(one, bytes: replaced('"editor"', '"owner"')),
        two.toJson(),
        three.toJson(),
      ],
    ),
    (
      'The signature of a list older than the pin was damaged.',
      pinThree,
      [one.toJson(), altered(two, signature: one.signature), three.toJson()],
    ),
    ('Version 1 is missing.', pinThree, [two.toJson(), three.toJson()]),
    ('Versions out of order.', pinOne, [two.toJson(), one.toJson()]),
    ('No lists.', pinOne, []),
    for (final (about, bytes) in [
      ('A byte order mark.', [0xEF, 0xBB, 0xBF, ...one.bytes]),
      ('A version with a fraction.', replaced('"version":1', '"version":1.0')),
      ('A member id that is not a UUID.', replaced(ids[1], 'ben')),
      ('A vk_id in capitals.', replaced(one.list.vkId, 'F' * 64)),
      ('No date.', replaced('"signed_at"', '"signed_on"')),
      ('No owner.', replaced('"owner"', '"editor"')),
    ])
      (about, pinOne, [altered(one, bytes: bytes)]),
  ];
  final invitation = Invitation.create(vaultId, MemberListPin.of(two));
  return {
    'member_list': {
      'vault_id': vaultId,
      'vk': base64.encode(vk.extractBytes()),
      ...two.toJson(),
      'list_hash': two.hash,
      'signed_by_identity': 0,
      'vault_name': 'Acme mobile',
      'names': {ids[0]: names[0], ids[1]: names[1]},
      'invitation': invitation.text,
      'invitation_fingerprint': invitation.fingerprint,
    },
    'member_list_chains': [
      for (final (about, pin, lists) in files)
        {
          'about': about,
          'vault_id': vaultId,
          'pin': pin.toJson(),
          'member_lists': lists,
          'result': () {
            try {
              final current = verifyMemberLists(
                crypto,
                vaultId: vaultId,
                lists: [for (final l in lists) SignedMemberList.fromJson(l)],
                pin: pin,
              );
              return '${current.version}';
            } on MemberListRejected catch (e) {
              return e.problem.name;
            } on VaultFormatException {
              return 'malformed';
            }
          }(),
        },
    ],
  };
}

/// SPEC §11.6, §11.9: a vault Ana creates, and the same vault with Ben in
/// it, each as the exact text of its `vault.json`.
Map<String, Object?> _vaultJson(
  VaultCrypto crypto,
  IdentityKeys ana,
  IdentityKeys ben,
) {
  final (created, vk) = TeamMembership.create(
    crypto,
    identity: ana,
    vaultName: 'Acme mobile',
    memberName: 'Ana',
    now: DateTime.utc(2026, 12, 12, 9),
  );
  final added = TeamMembership.addMember(
    crypto,
    created,
    owner: ana,
    vaultKey: vk,
    request: JoinRequest.create(ben, 'Ben Çelik'),
    role: TeamRole.editor,
    now: DateTime.utc(2026, 12, 12, 10),
  );
  return {
    'vk': base64.encode(vk.extractBytes()),
    'created': created.toJsonString(),
    'with_ben': added.toJsonString(),
    'invitation': Invitation.create(added.vaultId, added.pin).text,
  };
}

/// A complete team vault (SPEC §11.11) as it is after a rotation: Ana made
/// it with Ben and Cem in it, then removed Cem. `mini-team-vault.json` says
/// what is in it, and holds the rotation's journal (SPEC §11.10).
Future<void> _miniTeamVault(
  VaultCrypto crypto,
  Directory out,
  IdentityKeys ana,
  IdentityKeys ben,
) async {
  const deviceId = '2530b979-e992-4aaf-8aac-52a2ce7abaf4';
  final now = DateTime.utc(2026, 12, 12, 9);
  final cem = IdentityKeys.generate(crypto);
  var (header, oldVk) = TeamMembership.create(
    crypto,
    identity: ana,
    vaultName: 'Acme mobile',
    memberName: 'Ana',
    now: now,
  );
  for (final (who, name) in [(ben, 'Ben Çelik'), (cem, 'Cem')]) {
    header = TeamMembership.addMember(
      crypto,
      header,
      owner: ana,
      vaultKey: oldVk,
      request: JoinRequest.create(who, name),
      role: TeamRole.editor,
      now: now.add(const Duration(hours: 1)),
    );
  }
  final invitation = Invitation.create(header.vaultId, header.pin);

  final root = Directory('${out.path}/mini-team-vault/${header.vaultId}')
    ..createSync(recursive: true);
  final store = VaultStore(root);
  await store.open();
  await store.writeTeamHeader(header);

  Future<void> put(ObjectType type, String id, List<int> plaintext) =>
      store.write(
        type,
        id,
        Envelope.seal(
          crypto,
          slot: ObjectSlot(vaultId: header.vaultId, objectId: id, type: type),
          key: oldVk,
          plaintext: Uint8List.fromList(plaintext),
        ),
      );
  final rev = Hlc(now.millisecondsSinceEpoch, 0, deviceId);
  final file = utf8.encode('a keystore, as far as this vector goes\n');
  final blobId = VaultKeys.uuidV4(crypto);
  final sha256 = [
    for (final b in VaultCrypto.sha256(file))
      b.toRadixString(16).padLeft(2, '0'),
  ].join();
  final app = AppRecord(
    id: VaultKeys.uuidV4(crypto),
    name: 'Kitchenly',
    createdAt: now,
    updatedAt: now,
    rev: rev,
    deviceId: deviceId,
  );
  final item = Item(
    id: VaultKeys.uuidV4(crypto),
    typeName: ItemType.androidKeystore.wireName,
    title: 'Upload keystore',
    appId: app.id,
    fields: const {
      'store_password': ItemField(
        value: 'correct horse',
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
        sha256: sha256,
      ),
    ],
    createdAt: now,
    updatedAt: now,
    rev: rev,
    deviceId: deviceId,
  );
  await put(ObjectType.blob, blobId, file);
  for (final record in <SyncedRecord>[app, item]) {
    await put(record.objectType, record.id, encodeRecord(record));
  }

  final cemId = header.current.memberWith(cem.publicKeys)!.id;
  final rotation = await TeamRotation.begin(
    crypto,
    store: store,
    header: header,
    vaultKey: oldVk,
    owner: ana,
    now: now.add(const Duration(hours: 2)),
    remove: {cemId},
  );
  final journal = (await store.readJournal())!;
  final vk = await rotation.finish();

  final moved = Item.fromJson(
    jsonDecode(
      utf8.decode(
        Envelope.open(
          crypto,
          slot: ObjectSlot(
            vaultId: header.vaultId,
            objectId: item.id,
            type: ObjectType.item,
          ),
          key: vk,
          envelope: (await store.read(ObjectType.item, item.id))!,
        ),
      ),
    ),
  );
  final expected = {
    'vault_id': header.vaultId,
    'vault_name': 'Acme mobile',
    // Test seeds. Cem was removed: his opens nothing here.
    'identities': {
      'ana': ana.toStored()['seed'],
      'ben': ben.toStored()['seed'],
      'cem': cem.toStored()['seed'],
    },
    // From before the rotation, as Ben got it.
    'invitation': invitation.text,
    'version': rotation.next.current.version,
    'vk_id': rotation.next.current.vkId,
    'names': MemberNames.open(crypto, rotation.next.current, vk)!.members,
    'items': {
      item.id: {
        'title': item.title,
        'store_password': 'correct horse',
        'blob_id': moved.attachments.single.blobId,
        'sha256': sha256,
      },
    },
    'apps': {app.id: app.name},
    'rotation': {
      'old_vk': base64.encode(oldVk.extractBytes()),
      'old_blob_id': blobId,
      'journal': base64.encode(journal),
    },
  };
  File('${out.path}/mini-team-vault.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(expected)}\n',
  );
}
