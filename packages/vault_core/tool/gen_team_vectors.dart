// The team vault vectors (SPEC §11), written by gen_vectors.dart into
// docs/format/vectors/team.json. They have their own random stream, so the
// personal vectors never move because of them.
//
// Sections are generated in a fixed order and each takes its randomness from
// the same stream: add new ones at the end.
import 'dart:convert';
import 'dart:io';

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
  };
  File('${out.path}/team.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(vectors)}\n',
  );
}
