import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vault_core/vault_core.dart';

void main() {
  late VaultCrypto crypto;
  late IdentityKeys ana;
  late IdentityKeys ben;
  late TeamVaultHeader header;
  late SecureKey vk;
  final now = DateTime.utc(2026, 12, 12, 9);

  setUpAll(() async => crypto = await VaultCrypto.init());
  setUp(() {
    ana = IdentityKeys.generate(crypto);
    ben = IdentityKeys.generate(crypto);
    (header, vk) = TeamMembership.create(
      crypto,
      identity: ana,
      vaultName: 'Acme mobile',
      memberName: 'Ana',
      now: now,
    );
  });

  TeamVaultHeader add(
    TeamVaultHeader to,
    IdentityKeys who,
    String name, {
    TeamRole role = TeamRole.editor,
    IdentityKeys? by,
  }) => TeamMembership.addMember(
    crypto,
    to,
    owner: by ?? ana,
    vaultKey: vk,
    request: JoinRequest.parse(crypto, JoinRequest.create(who, name).text),
    role: role,
    now: now,
  );

  TeamVaultHeader reread(TeamVaultHeader h) =>
      TeamVaultHeader.parse(h.toJsonString());
  String idOf(TeamVaultHeader h, IdentityKeys who) =>
      h.current.memberWith(who.publicKeys)!.id;
  final malformed = throwsA(isA<VaultFormatException>());

  group('a new team vault', () {
    test('its creator is the only member and owner, and can open it', () {
      final read = reread(header);
      read.verify(crypto, vaultId: header.vaultId, pin: header.pin);
      expect(read.current.version, 1);
      expect(read.current.members.single.role, TeamRole.owner);
      expect(read.openVaultKey(crypto, ana), vk);
      final names = MemberNames.open(crypto, read.current, vk)!;
      expect(names.vault, 'Acme mobile');
      expect(names.members, {idOf(read, ana): 'Ana'});
      expect(read.toJsonString(), header.toJsonString());
    });

    test('has no password, and nothing readable in it', () {
      final text = header.toJsonString();
      final json = jsonDecode(text) as Map<String, Object?>;
      expect(json.keys.toSet(), {
        'format',
        'format_version',
        'vault_type',
        'vault_id',
        'member_lists',
        'wrapped_vk',
      });
      expect(json['format_version'], 2);
      final list = utf8.decode(header.lists.single.bytes);
      for (final secret in [
        base64.encode(vk.extractBytes()),
        ana.toStored()['seed']! as String,
        'Acme',
        'Ana',
      ]) {
        expect(text, isNot(contains(secret)));
        expect(list, isNot(contains(secret)));
        expect('$header', isNot(contains(secret)));
      }
    });
  });

  group('members', () {
    test('a new member opens the vault after checking the invitation', () {
      final two = add(header, ben, 'Ben');
      final invitation = Invitation.parse(
        Invitation.create(two.vaultId, two.pin).text,
      );
      final read = reread(two)
        ..verify(crypto, vaultId: invitation.vaultId, pin: invitation.pin);
      expect(read.openVaultKey(crypto, ben), vk);
      expect(read.openVaultKey(crypto, ana), vk);
      expect(MemberNames.open(crypto, read.current, vk)!.members, {
        idOf(two, ana): 'Ana',
        idOf(two, ben): 'Ben',
      });
      // Ana's other device accepts it from its older pin.
      read.verify(crypto, vaultId: header.vaultId, pin: header.pin);
    });

    test('a vault somebody else made for them does not pass', () {
      // Eve controls the bucket, knows the vault id and Ben's public keys.
      final two = add(header, ben, 'Ben');
      final invitation = Invitation.create(two.vaultId, two.pin);
      final eve = IdentityKeys.generate(crypto);
      final (fake, fakeVk) = TeamMembership.create(
        crypto,
        identity: eve,
        vaultName: 'Acme mobile',
        memberName: 'Ana',
        now: now,
        vaultId: two.vaultId,
      );
      final trap = TeamMembership.addMember(
        crypto,
        fake,
        owner: eve,
        vaultKey: fakeVk,
        request: JoinRequest.create(ben, 'Ben'),
        role: TeamRole.editor,
        now: now,
      );
      expect(
        () => reread(trap)
            .verify(crypto, vaultId: invitation.vaultId, pin: invitation.pin),
        throwsA(isA<MemberListRejected>()),
      );
    });

    test('somebody who is not a member opens nothing', () {
      expect(
        () => header.openVaultKey(crypto, ben),
        throwsA(isA<NotAMember>()),
      );
    });

    test('only an owner can change them', () {
      final two = add(header, ben, 'Ben');
      final cem = IdentityKeys.generate(crypto);
      expect(() => add(two, cem, 'Cem', by: ben), throwsA(isA<NotAnOwner>()));
      expect(() => add(two, cem, 'Cem', by: cem), throwsA(isA<NotAnOwner>()));
    });

    test('an added owner can act, and be checked from the first pin', () {
      final two = add(header, ben, 'Ben', role: TeamRole.owner);
      final three = add(two, IdentityKeys.generate(crypto), 'Cem', by: ben);
      final four = TeamMembership.changeRole(
        crypto,
        three,
        owner: ben,
        vaultKey: vk,
        memberId: idOf(three, ana),
        role: TeamRole.viewer,
        now: now,
      );
      reread(four).verify(crypto, vaultId: header.vaultId, pin: header.pin);
      expect(four.current.owners.single.keys, ben.publicKeys);
      expect(four.openVaultKey(crypto, ana), vk);
    });

    test('nobody is added twice', () {
      expect(() => add(header, ana, 'Ana'), throwsA(isA<AlreadyAMember>()));
    });

    test('the last owner stays an owner', () {
      final two = add(header, ben, 'Ben');
      expect(
        () => TeamMembership.changeRole(
          crypto,
          two,
          owner: ana,
          vaultKey: vk,
          memberId: idOf(two, ana),
          role: TeamRole.editor,
          now: now,
        ),
        throwsA(isA<LastOwner>()),
      );
      expect(
        () => TeamMembership.changeRole(
          crypto,
          two,
          owner: ana,
          vaultKey: vk,
          memberId: two.vaultId,
          role: TeamRole.editor,
          now: now,
        ),
        throwsA(isA<NotAMember>()),
      );
    });

    test('the wrong vault key is refused', () {
      expect(
        () => TeamMembership.sealAgain(
          crypto,
          header,
          owner: ana,
          vaultKey: crypto.randomKey(),
          now: now,
        ),
        throwsA(isA<VaultKeyMismatch>()),
      );
    });

    test('renaming keeps the members and their names', () {
      final two = add(header, ben, 'Ben');
      final renamed = TeamMembership.rename(
        crypto,
        two,
        owner: ana,
        vaultKey: vk,
        vaultName: 'Acme',
        now: now,
      );
      final names = MemberNames.open(crypto, renamed.current, vk)!;
      expect(names.vault, 'Acme');
      expect(names.members.values, unorderedEquals(['Ana', 'Ben']));
    });
  });

  group('tampering with vault.json', () {
    Map<String, Object?> json(TeamVaultHeader h) =>
        jsonDecode(h.toJsonString()) as Map<String, Object?>;

    test('a damaged wrap denies access, and sealing again repairs it', () {
      final two = add(header, ben, 'Ben');
      final id = idOf(two, ben);
      for (final wraps in [
        {...two.wrappedVk}..remove(id),
        {...two.wrappedVk, id: two.wrappedVk[idOf(two, ana)]!},
        {...two.wrappedVk, id: Uint8List(179)},
      ]) {
        final damaged = TeamVaultHeader(
          vaultId: two.vaultId,
          lists: two.lists,
          wrappedVk: wraps,
        )..verify(crypto, vaultId: two.vaultId, pin: two.pin);
        expect(
          () => damaged.openVaultKey(crypto, ben),
          throwsA(isA<MemberKeyUnavailable>()),
        );
        final repaired = TeamMembership.sealAgain(
          crypto,
          damaged,
          owner: ana,
          vaultKey: vk,
          now: now,
        );
        expect(repaired.openVaultKey(crypto, ben), vk);
      }
    });

    test('a file for another vault is refused', () {
      expect(
        () => header.verify(crypto, vaultId: ben.toString(), pin: header.pin),
        malformed,
      );
      expect(
        () => TeamVaultHeader.parse(
          jsonEncode({
            ...json(header),
            'vault_id': 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
          }),
        ),
        malformed,
      );
    });

    test('malformed files are refused', () {
      final good = json(header);
      for (final MapEntry(:key, :value) in <String, Object?>{
        'not an object': [good],
        'format': {...good, 'format': 'other'},
        'type': {...good, 'vault_type': 'personal'},
        'no type': {...good}..remove('vault_type'),
        'vault id': {...good, 'vault_id': 'x'},
        'no lists': {...good, 'member_lists': <Object>[]},
        'lists missing': {...good}..remove('member_lists'),
        'list entry': {
          ...good,
          'member_lists': ['x'],
        },
        'wraps': {...good, 'wrapped_vk': <Object>[]},
        'wrap': {
          ...good,
          'wrapped_vk': {'a': 3},
        },
      }.entries) {
        expect(
          () => TeamVaultHeader.parse(jsonEncode(value)),
          malformed,
          reason: key,
        );
      }
      expect(() => TeamVaultHeader.parse('{'), malformed);
      expect(
        () => TeamVaultHeader.parse(' ' * (TeamVaultHeader.maxLength + 1)),
        malformed,
      );
      for (final version in [1, 3, '2', null]) {
        expect(
          () => TeamVaultHeader.parse(
            jsonEncode({...good, 'format_version': version}),
          ),
          throwsA(isA<UnsupportedFormatVersion>()),
        );
      }
    });

    test('unsigned fields are dropped, signed ones survive a change', () {
      final list = header.current;
      final signed = SignedMemberList.sign(
        ana,
        MemberList(
          vaultId: list.vaultId,
          version: 1,
          vkId: list.vkId,
          signedBy: list.signedBy,
          signedAt: now,
          members: list.members,
          names: list.names,
          unknownFields: {'future': 7},
        ),
      );
      final read = TeamVaultHeader.parse(
        jsonEncode({
          ...json(header),
          'member_lists': [signed.toJson()],
          // Somebody with the bucket could pad the file until the next
          // change makes it too large for everybody.
          'padding': 'x' * (TeamVaultHeader.maxLength - 10000),
        }),
      )..verify(crypto, vaultId: header.vaultId, pin: MemberListPin.of(signed));
      final changed = add(read, ben, 'Ben');
      expect(json(changed), isNot(contains('padding')));
      expect(changed.current.unknownFields, {'future': 7});
    });

    test('a version with a fraction is refused', () {
      expect(
        () => TeamVaultHeader.parse(
          header.toJsonString().replaceFirst(
            '"format_version": 2',
            '"format_version": 2.0',
          ),
        ),
        throwsA(isA<UnsupportedFormatVersion>()),
      );
    });
  });

  group('personal and team headers refuse each other', () {
    final personal = jsonDecode(
      Directory('../../docs/format/vectors/mini-vault')
          .listSync()
          .whereType<Directory>()
          .map((d) => File('${d.path}/vault.json').readAsStringSync())
          .single,
    ) as Map<String, Object?>;

    test('a team vault.json is not a personal vault', () {
      expect(
        () => VaultHeader.parse(header.toJsonString()),
        throwsA(isA<UnsupportedFormatVersion>()),
      );
      expect(
        () => TeamVaultHeader.parse(jsonEncode(personal)),
        throwsA(isA<UnsupportedFormatVersion>()),
      );
    });

    test('version 1 is personal, whatever else it says', () {
      expect(VaultHeader.parse(jsonEncode(personal)).vaultType, 'personal');
      for (final type in ['team', 'Personal', '', null, 1]) {
        expect(
          () =>
              VaultHeader.parse(jsonEncode({...personal, 'vault_type': type})),
          malformed,
          reason: '$type',
        );
      }
    });
  });
}
