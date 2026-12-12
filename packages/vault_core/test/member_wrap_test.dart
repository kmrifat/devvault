import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vault_core/vault_core.dart';

void main() {
  late VaultCrypto crypto;
  late IdentityKeys ana;
  late SecureKey vk;
  late Uint8List wrapped;
  const vaultId = '7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e';
  const memberId = '0d1c5e7a-2b3c-4d5e-8f60-718293a4b5c6';
  const otherId = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';

  Uint8List seal({String vault = vaultId, String member = memberId}) =>
      MemberWrap.seal(
        crypto,
        vaultId: vault,
        memberId: member,
        boxPublic: ana.publicKeys.boxPublic,
        vaultKey: vk,
      );

  SecureKey open({
    IdentityKeys? identity,
    String vault = vaultId,
    String member = memberId,
    String? vkId,
    Uint8List? bytes,
  }) => MemberWrap.open(
    crypto,
    identity: identity ?? ana,
    vaultId: vault,
    memberId: member,
    vkId: vkId ?? VaultKeys.vkId(crypto, vk),
    wrapped: bytes ?? wrapped,
  );

  setUpAll(() async => crypto = await VaultCrypto.init());
  setUp(() {
    ana = IdentityKeys.generate(crypto);
    vk = crypto.randomKey();
    wrapped = seal();
  });

  final refused = throwsA(isA<MemberKeyUnavailable>());

  test('the member opens the key that was sealed', () {
    expect(wrapped, hasLength(MemberWrap.length));
    expect(MemberWrap.length, 179);
    expect(open(), vk);
    expect(seal(), isNot(wrapped), reason: 'a fresh ephemeral key each time');
  });

  test('another identity can not open it', () {
    expect(() => open(identity: IdentityKeys.generate(crypto)), refused);
  });

  test('a wrap for another vault or member is refused', () {
    expect(() => open(vault: otherId), refused);
    expect(() => open(member: otherId), refused);
    expect(() => open(bytes: seal(vault: otherId)), refused);
    expect(() => open(bytes: seal(member: otherId)), refused);
  });

  test('a key the list does not name is refused', () {
    // Somebody with the bucket seals a key of their own to Ana.
    final planted = MemberWrap.seal(
      crypto,
      vaultId: vaultId,
      memberId: memberId,
      boxPublic: ana.publicKeys.boxPublic,
      vaultKey: crypto.randomKey(),
    );
    expect(() => open(bytes: planted), refused);
    expect(
      () => open(vkId: VaultKeys.vkId(crypto, crypto.randomKey())),
      refused,
    );
  });

  test('every flipped byte and every wrong length is refused', () {
    for (var i = 0; i < wrapped.length; i++) {
      final copy = Uint8List.fromList(wrapped)..[i] ^= 0x01;
      expect(() => open(bytes: copy), refused, reason: 'byte $i');
    }
    for (final length in [0, 1, 47, 48, 178]) {
      expect(
        () => open(bytes: Uint8List.sublistView(wrapped, 0, length)),
        refused,
        reason: '$length bytes',
      );
    }
    expect(() => open(bytes: Uint8List.fromList([...wrapped, 0])), refused);
  });

  test('sealed text without the context is refused', () {
    final context = utf8.encode('${MemberWrap.label}|$vaultId|$memberId|');
    final key = vk.extractBytes();
    for (final plaintext in [
      key,
      [...context, ...key.sublist(1)],
      [...context, ...key, 0],
      context,
    ]) {
      final bytes = crypto.boxSeal(
        message: Uint8List.fromList(plaintext),
        publicKey: ana.publicKeys.boxPublic,
      );
      expect(() => open(bytes: bytes), refused, reason: '${plaintext.length}');
    }
  });

  test('a public key of low order is refused', () {
    final one = Uint8List(32)..[0] = 1;
    for (final bad in [Uint8List(32), one]) {
      expect(
        () => MemberWrap.seal(
          crypto,
          vaultId: vaultId,
          memberId: memberId,
          boxPublic: bad,
          vaultKey: vk,
        ),
        throwsA(isA<VaultFormatException>()),
      );
    }
  });

  test('ids must be canonical', () {
    expect(
      () => seal(member: memberId.toUpperCase()),
      throwsA(isA<VaultFormatException>()),
    );
  });

  test('the vector generator seals like libsodium', () async {
    // ignore: invalid_use_of_visible_for_testing_member
    final fixed = await VaultCrypto.withFixedRandom([1, 2, 3]);
    final bytes = MemberWrap.seal(
      fixed,
      vaultId: vaultId,
      memberId: memberId,
      boxPublic: ana.publicKeys.boxPublic,
      vaultKey: vk,
    );
    expect(open(bytes: bytes), vk);
  });

  test('a disposed identity opens nothing', () {
    ana.dispose();
    expect(open, throwsStateError);
  });
}
