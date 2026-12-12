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
  };
  File('${out.path}/team.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(vectors)}\n',
  );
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
