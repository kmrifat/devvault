import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vault_core/vault_core.dart';

const vaultId = '7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e';
const otherVault = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
final at = DateTime.utc(2026, 12, 12, 9);

void main() {
  late VaultCrypto crypto;
  late SecureKey vk;
  late Map<String, IdentityKeys> people;
  late Map<String, String> ids;

  setUpAll(() async => crypto = await VaultCrypto.init());
  setUp(() {
    vk = crypto.randomKey();
    people = {
      for (final name in ['ana', 'ben', 'cem', 'eve'])
        name: IdentityKeys.generate(crypto),
    };
    ids = {for (final name in people.keys) name: VaultKeys.uuidV4(crypto)};
  });

  TeamMember member(String name, String role) => TeamMember(
    id: ids[name]!,
    keys: people[name]!.publicKeys,
    roleName: role,
    addedAt: at,
  );

  /// What a list follows when a test doesn't say: version 1.
  SignedMemberList? root;

  /// Version [version], signed by [by], with [roles] by name.
  SignedMemberList list(
    int version,
    Map<String, String> roles, {
    required String by,
    String? claims,
    String vault = vaultId,
    Map<String, Object?> unknownFields = const {},
    SignedMemberList? after,
  }) => SignedMemberList.sign(
    people[by]!,
    MemberList(
      vaultId: vault,
      version: version,
      vkId: VaultKeys.vkId(crypto, vk),
      signedBy: ids[claims ?? by]!,
      signedAt: at,
      previous: version == 1 ? null : (after ?? root)?.hash ?? '0' * 64,
      members: [for (final e in roles.entries) member(e.key, e.value)],
      names: MemberNames(
        vault: 'Acme mobile',
        members: {for (final name in roles.keys) ids[name]!: name},
      ).seal(crypto, vault, vk),
      unknownFields: unknownFields,
    ),
  );

  SignedMemberList verify(List<SignedMemberList> lists, MemberListPin pin) =>
      verifyMemberLists(crypto, vaultId: vaultId, lists: lists, pin: pin);

  Matcher rejected(MemberListProblem problem) => throwsA(
    isA<MemberListRejected>().having((e) => e.problem, 'problem', problem),
  );
  final malformed = throwsA(isA<VaultFormatException>());

  /// Carried through JSON, as from a `vault.json`.
  SignedMemberList carried(SignedMemberList l) =>
      SignedMemberList.fromJson(jsonDecode(jsonEncode(l.toJson())));

  group('a signed list', () {
    test('survives being carried, unknown fields and roles included', () {
      final made = list(
        1,
        {'ana': 'owner', 'ben': 'auditor'},
        by: 'ana',
        unknownFields: {'color': 'teal'},
      );
      final read = carried(made);
      expect(read.bytes, made.bytes);
      expect(read.hash, made.hash);
      expect(read.list.toJson(), made.list.toJson());
      expect(read.list.unknownFields, {'color': 'teal'});
      final ben = read.list.memberWith(people['ben']!.publicKeys)!;
      expect(ben.roleName, 'auditor');
      expect(ben.role, TeamRole.viewer, reason: 'unknown: the least');
      expect(ben.isOwner, isFalse);
    });

    test('the signature covers the bytes as carried', () {
      final made = list(1, {'ana': 'owner'}, by: 'ana');
      final key = people['ana']!.publicKeys.signPublic;
      expect(made.isSignedBy(crypto, key), isTrue);
      // The same JSON, spaced differently, isn't what was signed.
      final spaced = utf8.encode(
        const JsonEncoder.withIndent(' ').convert(made.list.toJson()),
      );
      final other = SignedMemberList.fromJson({
        'list': base64.encode(spaced),
        'signature': base64.encode(made.signature),
      });
      expect(other.list.toJson(), made.list.toJson());
      expect(other.isSignedBy(crypto, key), isFalse);
    });

    test('malformed lists are refused', () {
      final good = list(1, {
        'ana': 'owner',
        'ben': 'editor',
      }, by: 'ana').list.toJson();
      final ana = (good['members']! as List)[0] as Map<String, Object?>;
      final ben = (good['members']! as List)[1] as Map<String, Object?>;
      Map<String, Object?> members(List<Object?> m) => {...good, 'members': m};
      final cases = <String, Object?>{
        'not an object': [good],
        'unknown schema': {...good, 'schema': 2},
        'no schema': {...good}..remove('schema'),
        'version 0': {...good, 'version': 0},
        'version as text': {...good, 'version': '1'},
        'version 1.5': {...good, 'version': 1.5},
        'version 2^53': {...good, 'version': 9007199254740992},
        'vault id': {...good, 'vault_id': 'ABC'},
        'vk_id': {...good, 'vk_id': 'ff'},
        'vk_id upper case': {...good, 'vk_id': 'F' * 64},
        'signed_by': {...good, 'signed_by': 'ana'},
        'signed_at': {...good, 'signed_at': '2026-12-12'},
        'names': {...good, 'names': '***'},
        'previous in version 1': {...good, 'previous': '0' * 64},
        'no previous in version 2': {...good, 'version': 2},
        'previous': {...good, 'version': 2, 'previous': 'ab'},
        'no members': members([]),
        'members not a list': {...good, 'members': null},
        'no owner': members([ben]),
        'same member twice': members([ana, ana]),
        'same id': members([
          ana,
          {...ben, 'id': ana['id']},
        ]),
        'same signing key': members([
          ana,
          {...ben, 'sign_public': ana['sign_public']},
        ]),
        'same box key': members([
          ana,
          {...ben, 'box_public': ana['box_public']},
        ]),
        'short key': members([
          {...ana, 'box_public': base64.encode(Uint8List(31))},
        ]),
        'member id': members([
          {...ana, 'id': 'x'},
        ]),
        'role': members([
          {...ana, 'role': null},
        ]),
        '257 members': members([
          ana,
          for (var i = 0; i < 256; i++)
            {
              ...ben,
              'id': VaultKeys.uuidV4(crypto),
              'sign_public': base64.encode(crypto.randomBytes(32)),
              'box_public': base64.encode(crypto.randomBytes(32)),
            },
        ]),
      };
      expect(MemberList.parse(utf8.encode(jsonEncode(good))).version, 1);
      for (final MapEntry(:key, :value) in cases.entries) {
        expect(
          () => MemberList.parse(utf8.encode(jsonEncode(value))),
          malformed,
          reason: key,
        );
      }
      expect(() => MemberList.parse([0xFF, 0xFE]), malformed);
      expect(() => MemberList.parse(utf8.encode('{')), malformed);
    });

    test('malformed entries are refused', () {
      final good = list(1, {'ana': 'owner'}, by: 'ana').toJson();
      for (final bad in <Object?>[
        null,
        'x',
        {...good, 'signature': null},
        {...good, 'signature': base64.encode(Uint8List(63))},
        {...good, 'list': 'x'},
      ]) {
        expect(() => SignedMemberList.fromJson(bad), malformed);
      }
    });
  });

  group('verifying', () {
    late SignedMemberList one;
    late MemberListPin pin;
    setUp(() {
      one = list(1, {'ana': 'owner', 'ben': 'editor'}, by: 'ana');
      pin = MemberListPin.of(one);
      root = one;
    });

    test('the same list, and the next one by an owner', () {
      expect(verify([carried(one)], pin).version, 1);
      final two = list(2, {
        'ana': 'owner',
        'ben': 'editor',
        'cem': 'viewer',
      }, by: 'ana');
      expect(verify([one, two], pin).list.members, hasLength(3));
    });

    test('a list by somebody who is not an owner', () {
      for (final by in ['ben', 'eve']) {
        final forged = list(2, {'ana': 'owner', by: 'owner'}, by: by);
        expect(
          () => verify([one, forged], pin),
          rejected(MemberListProblem.untrusted),
          reason: by,
        );
        // Claiming to be Ana doesn't help.
        final claimed = list(
          2,
          {'ana': 'owner', by: 'owner'},
          by: by,
          claims: 'ana',
        );
        expect(
          () => verify([one, claimed], pin),
          rejected(MemberListProblem.untrusted),
          reason: '$by as Ana',
        );
      }
    });

    test('an owner can not sign in another owner\'s name', () {
      final both = list(1, {'ana': 'owner', 'ben': 'owner'}, by: 'ana');
      final blamed = list(
        2,
        {'ana': 'owner', 'ben': 'owner'},
        by: 'ben',
        claims: 'ana',
        after: both,
      );
      expect(
        () => verify([both, blamed], MemberListPin.of(both)),
        rejected(MemberListProblem.untrusted),
      );
    });

    test('a changed list or signature', () {
      final two = list(2, {'ana': 'owner', 'eve': 'editor'}, by: 'ana');
      final promoted = utf8.encode(
        utf8.decode(two.bytes).replaceFirst('"editor"', '"owner"'),
      );
      for (final (bytes, signature) in [
        (promoted, two.signature),
        (two.bytes, one.signature),
        (two.bytes, Uint8List(64)),
      ]) {
        final changed = SignedMemberList.fromJson({
          'list': base64.encode(bytes),
          'signature': base64.encode(signature),
        });
        expect(
          () => verify([one, changed], pin),
          rejected(MemberListProblem.untrusted),
        );
      }
    });

    test('rolled back', () {
      final two = list(2, {'ana': 'owner'}, by: 'ana');
      expect(
        () => verify([one], MemberListPin.of(two)),
        rejected(MemberListProblem.rolledBack),
      );
    });

    test('forked, and healed by a later version', () {
      final other = list(1, {'ana': 'owner', 'cem': 'editor'}, by: 'ana');
      expect(() => verify([other], pin), rejected(MemberListProblem.forked));
      // This device pinned a version 2 that lost a race. It is gone from
      // the file once version 3 is there.
      final lost = list(2, {'ana': 'owner', 'cem': 'editor'}, by: 'ana');
      final three = list(3, {'ana': 'owner', 'ben': 'viewer'}, by: 'ana');
      expect(verify([one, three], MemberListPin.of(lost)).version, 3);
      // But not if the one that won changed the owners, and so stays.
      final won = list(2, {'ana': 'owner', 'ben': 'owner'}, by: 'ana');
      final next = list(3, {'ana': 'owner'}, by: 'ana', after: won);
      expect(
        () => verify([one, won, next], MemberListPin.of(lost)),
        rejected(MemberListProblem.forked),
      );
    });

    test('another vault, no lists, versions out of order', () {
      final elsewhere = list(1, {'ana': 'owner'}, by: 'ana', vault: otherVault);
      final two = list(2, {'ana': 'owner'}, by: 'ana');
      for (final lists in [
        [elsewhere],
        <SignedMemberList>[],
        [two, one],
        [one, one],
        [two],
      ]) {
        expect(() => verify(lists, pin), malformed);
      }
    });

    group('when owners change', () {
      late List<SignedMemberList> lists;
      setUp(() {
        lists = [one];
        void add(Map<String, String> roles, String by) =>
            lists = appendMemberList(
              lists,
              list(
                lists.last.version + 1,
                roles,
                by: by,
                after: retainedMemberLists(lists).last,
              ),
            );
        add({'ana': 'owner', 'ben': 'editor', 'cem': 'editor'}, 'ana'); // 2
        add({'ana': 'owner', 'ben': 'owner', 'cem': 'editor'}, 'ana'); // 3
        add({'ana': 'owner', 'ben': 'owner'}, 'ben'); // 4
        add({'ben': 'owner'}, 'ben'); // 5: Ben removes Ana
        add({'ben': 'owner', 'cem': 'viewer'}, 'ben'); // 6
        add({'ben': 'owner', 'cem': 'editor'}, 'ben'); // 7
      });

      test('only the lists a reader needs are kept', () {
        expect([for (final l in lists) l.version], [1, 3, 5, 7]);
      });

      test('a device that only knows Ana follows them', () {
        final current = verify(lists, pin);
        expect(current.version, 7);
        expect(current.list.memberWith(people['ana']!.publicKeys), isNull);
      });

      test('a pin on a dropped version follows them too', () {
        final two = list(2, {
          'ana': 'owner',
          'ben': 'editor',
          'cem': 'editor',
        }, by: 'ana');
        expect(verify(lists, MemberListPin.of(two)).version, 7);
      });

      test('a missing link is refused', () {
        expect(
          () => verify([lists.first, lists.last], pin),
          rejected(MemberListProblem.untrusted),
        );
      });

      test('a removed owner is refused once the removal was seen', () {
        final seen = MemberListPin.of(lists.last);
        final back = list(
          8,
          {'ana': 'owner', 'ben': 'editor'},
          by: 'ana',
          after: lists.last,
        );
        expect(
          () => verify([...lists, back], seen),
          rejected(MemberListProblem.untrusted),
        );
        // Nor by pretending the removal never happened.
        final branch = [
          lists[0],
          lists[1],
          list(
            8,
            {'ana': 'owner', 'eve': 'editor'},
            by: 'ana',
            after: lists[1],
          ),
        ];
        expect(
          () => verify(branch, seen),
          rejected(MemberListProblem.untrusted),
        );
        // SPEC §11.1 says what is left: a device that never saw it.
        expect(verify(branch, pin).version, 8);
      });
    });

    group('history this device no longer needs', () {
      late SignedMemberList two;
      late SignedMemberList three;
      setUp(() {
        two = list(2, {'ana': 'owner', 'ben': 'owner'}, by: 'ana');
        three = list(3, {'ben': 'owner'}, by: 'ben', after: two);
      });

      SignedMemberList changed(
        SignedMemberList l, {
        List<int>? bytes,
        List<int>? signature,
      }) => SignedMemberList.fromJson({
        'list': base64.encode(bytes ?? l.bytes),
        'signature': base64.encode(signature ?? l.signature),
      });

      test('still has to be whole', () {
        final seen = MemberListPin.of(three);
        expect(verify([one, two, three], seen).version, 3);
        final promoted = utf8.encode(
          utf8.decode(one.bytes).replaceFirst('"editor"', '"owner"'),
        );
        for (final lists in [
          [changed(one, bytes: promoted), two, three],
          [changed(one, signature: Uint8List(64)), two, three],
          [one, changed(two, signature: one.signature), three],
          [one, three],
          [one, two, changed(three, signature: Uint8List(64))],
        ]) {
          expect(
            () => verify(lists, seen),
            rejected(MemberListProblem.untrusted),
          );
        }
      });
    });

    test('the next version must follow the current one', () {
      expect(
        () => appendMemberList([one], list(3, {'ana': 'owner'}, by: 'ana')),
        throwsArgumentError,
      );
      final other = list(1, {'ana': 'owner'}, by: 'ana');
      expect(
        () => appendMemberList([
          one,
        ], list(2, {'ana': 'owner'}, by: 'ana', after: other)),
        throwsArgumentError,
      );
    });
  });

  group('names', () {
    test('a form can check one before using it', () {
      expect(MemberNames.isValid('Ana Díaz'), isTrue);
      expect(MemberNames.isValid(' Ana'), isFalse);
      expect(MemberNames.isValid(''), isFalse);
    });

    test('open with the vault key only, for this vault only', () {
      final l = list(1, {'ana': 'owner', 'ben': 'editor'}, by: 'ana').list;
      final names = MemberNames.open(crypto, l, vk)!;
      expect(names.vault, 'Acme mobile');
      expect(names.members, {ids['ana']: 'ana', ids['ben']: 'ben'});
      expect(MemberNames.open(crypto, l, crypto.randomKey()), isNull);

      final elsewhere = MemberList(
        vaultId: otherVault,
        version: 1,
        vkId: l.vkId,
        signedBy: l.signedBy,
        signedAt: at,
        members: l.members,
        names: l.names,
      );
      expect(MemberNames.open(crypto, elsewhere, vk), isNull);
    });

    test('no name is readable in the list', () {
      final l = list(1, {'ana': 'owner'}, by: 'ana');
      final text = utf8.decode(l.bytes);
      expect(text, isNot(contains('Acme')));
      expect(text, isNot(contains('"ana"')));
    });

    test('one unusable name is left out', () {
      final l = list(1, {'ana': 'owner'}, by: 'ana').list;
      final sealed = Envelope.seal(
        crypto,
        slot: ObjectSlot(
          vaultId: vaultId,
          objectId: vaultId,
          type: ObjectType.memberNames,
        ),
        key: vk,
        plaintext: Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'schema': 1,
              'vault': 'Acme',
              'members': {'a': 'A\nB', 'b': 'Ben', 'c': 3},
            }),
          ),
        ),
      );
      final names = MemberNames.open(
        crypto,
        MemberList(
          vaultId: vaultId,
          version: 1,
          vkId: l.vkId,
          signedBy: l.signedBy,
          signedAt: at,
          members: l.members,
          names: sealed,
        ),
        vk,
      );
      expect(names!.members, {'b': 'Ben'});
    });
  });

  group('invitation', () {
    late MemberListPin pin;
    late Invitation invitation;
    setUp(() {
      pin = MemberListPin.of(
        list(4, {'ana': 'owner', 'ben': 'owner', 'cem': 'editor'}, by: 'ana'),
      );
      invitation = Invitation.create(vaultId, pin);
    });

    test('reads back as the same pin', () {
      final read = Invitation.parse(' ${invitation.text}\n');
      expect(read.vaultId, vaultId);
      expect(read.pin.toJson(), pin.toJson());
      expect(read.pin.owners, hasLength(2));
      expect(read.fingerprint, invitation.fingerprint);
      expect(read.text, invitation.text);
    });

    test('another vault, version, list or owner: another fingerprint', () {
      final eve = people['eve']!.publicKeys.signPublic;
      final others = [
        Invitation.create(otherVault, pin),
        for (final p in [
          MemberListPin(version: 5, listHash: pin.listHash, owners: pin.owners),
          MemberListPin(version: 4, listHash: '0' * 64, owners: pin.owners),
          MemberListPin(version: 4, listHash: pin.listHash, owners: [eve]),
        ])
          Invitation.create(vaultId, p),
      ];
      expect({
        invitation.fingerprint,
        for (final o in others) o.fingerprint,
      }, hasLength(5));
    });

    test('malformed text is refused', () {
      String close(Object? json) =>
          '${Invitation.prefix}'
          '${base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '')}';
      final good = {'vault_id': vaultId, ...pin.toJson()};
      final owner = pin.toJson()['owners']! as List;
      expect(Invitation.parse(close(good)).vaultId, vaultId);
      for (final bad in [
        '',
        Invitation.prefix,
        invitation.text.replaceFirst('team', 'join'),
        invitation.text.replaceFirst(':1:', ':2:'),
        '${invitation.text}=',
        close([good]),
        close({...good, 'vault_id': 'x'}),
        close({...good}..remove('vault_id')),
        close({...good, 'version': 0}),
        close({...good, 'version': '4'}),
        close({...good, 'list_hash': 'F' * 64}),
        close({...good, 'list_hash': 'ab'}),
        close({...good, 'owners': <Object>[]}),
        close({...good}..remove('owners')),
        close({
          ...good,
          'owners': [owner[0], owner[0]],
        }),
        close({
          ...good,
          'owners': ['AAAA'],
        }),
        '${Invitation.prefix}${'A' * Invitation.maxLength}',
      ]) {
        expect(
          () => Invitation.parse(bad),
          throwsA(isA<InvalidInvitation>()),
          reason: bad.length > 200 ? '${bad.length} characters' : bad,
        );
      }
    });
  });
}
