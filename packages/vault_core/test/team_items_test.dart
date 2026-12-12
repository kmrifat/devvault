import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vault_core/vault_core.dart';

const _a = '00000000-0000-4000-8000-0000000000aa';
const _b = '00000000-0000-4000-8000-0000000000bb';
const _vault = '7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e';

void main() {
  late VaultCrypto crypto;
  setUpAll(() async => crypto = await VaultCrypto.init());

  Item item(
    String type,
    Map<String, Object?> fields, {
    int rev = 1,
    String device = _a,
    String title = 'T',
    int age = 1,
    String? id,
  }) => Item(
    id: id ?? _vault,
    typeName: type,
    title: title,
    createdAt: DateTime.utc(2026, 1, age),
    updatedAt: DateTime.utc(2026),
    rev: Hlc(rev, 0, device),
    deviceId: device,
    unknownFields: fields,
  );

  Item link(int version, {int rev = 1, String device = _a, String? vaultId}) =>
      item(
        TeamItems.vaultType,
        TeamLink(
          vaultId: vaultId ?? _vault,
          pin: MemberListPin(
            version: version,
            listHash: '$version' * 64,
            owners: [Uint8List(32)..[0] = version],
          ),
        ).toFields(),
        rev: rev,
        device: device,
        title: 'v$version',
      );

  Item reread(Item i) => decodeRecord(ObjectType.item, encodeRecord(i)) as Item;

  test('an identity item reads back and shows nothing in toString', () {
    final identity = IdentityKeys.generate(crypto);
    final stored = reread(
      item(TeamItems.identityType, TeamItems.identityFields(identity)),
    );
    expect(TeamItems.isTeamItem(stored), isTrue);
    expect(
      TeamItems.identityOf(crypto, stored).publicKeys,
      identity.publicKeys,
    );
    expect('$stored', isNot(contains(identity.toStored()['seed'])));
    expect(
      () => TeamItems.identityOf(crypto, item(TeamItems.identityType, {})),
      throwsA(isA<VaultFormatException>()),
    );
  });

  test('of several identities the oldest comes first', () {
    final items = [
      item(TeamItems.identityType, {}, age: 3, id: _a),
      item(TeamItems.vaultType, {}, age: 1, id: _vault),
      item(TeamItems.identityType, {}, age: 2, id: _b),
      item(TeamItems.identityType, {}, age: 2, id: _a),
    ];
    expect(
      [for (final i in TeamItems.identitiesIn(items)) (i.id, i.createdAt.day)],
      [(_a, 2), (_b, 2), (_a, 3)],
    );
  });

  test('a link reads back; a malformed one is refused', () {
    final read = TeamLink.of(reread(link(7)));
    expect(read.vaultId, _vault);
    expect(read.pin.version, 7);
    for (final bad in <Map<String, Object?>>[
      {},
      {'team': 'x'},
      {
        'team': {'vault_id': 'x'},
      },
      {
        'team': {'vault_id': _vault},
      },
    ]) {
      expect(
        () => TeamLink.of(item(TeamItems.vaultType, bad)),
        throwsA(isA<VaultFormatException>()),
      );
    }
  });

  test('two versions of a link: the newer pin wins on both devices, with no '
      'conflict', () {
    final base = link(1);
    final mine = link(5, rev: 2);
    final theirs = link(3, rev: 9, device: _b);
    for (final b in [base, null]) {
      for (final (l, r) in [(mine, theirs), (theirs, mine)]) {
        final merged = mergeItems(base: b, local: l, remote: r);
        expect(merged.conflicted, isFalse);
        expect(TeamLink.of(merged.value).pin.version, 5);
        expect(merged.value.title, 'v5');
        expect(merged.value.conflict, isNull);
      }
    }
  });

  test('links to different vaults merge like any item', () {
    final merged = mergeItems(
      local: link(1),
      remote: link(2, rev: 2, device: _b, vaultId: _b),
    );
    expect(merged.conflicted, isTrue);
  });

  test('the index keeps them apart from the credentials', () {
    final secret = item('generic_secret', {}, id: _b, title: 'Stripe');
    final index = VaultIndex(
      VaultContents(
        items: {_vault: link(1), _b: secret},
        apps: const {},
        tombstones: const {},
        quarantined: const [],
      ),
    );
    expect(index.items.keys, [_b]);
    expect(index.all, [secret]);
    expect(index.teamItems.single.title, 'v1');
    expect(TeamItems.isTeamItem(item('team_something_new', {})), isTrue);
    expect(TeamItems.isTeamItem(item('teamwork', {})), isFalse);
    expect(index.filter(query: 'v1'), isEmpty);
  });
}
