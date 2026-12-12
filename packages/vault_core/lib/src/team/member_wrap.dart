import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../crypto/vault_crypto.dart';
import '../format/envelope.dart';
import '../format/format_error.dart';
import '../keys/vault_keys.dart';
import 'identity_keys.dart';
import 'team_format.dart';

/// The vault key sealed to one member of a team vault (SPEC §11.7).
///
/// The sealed text names the vault and the member, so a wrap can't be used
/// for another of either. Anyone can make a wrap for a public key: what
/// makes a key trustworthy is the `vk_id` of a *verified* member list,
/// which [open] requires.
abstract final class MemberWrap {
  static const String label = '${TeamFormat.label}/vk-wrap';

  /// Length of a wrap: `crypto_box_seal` overhead, context and VK.
  static const int length = 48 + _contextLength + VaultCrypto.keyBytes;
  static const int _contextLength = 99;

  /// Seals [vaultKey] for the member [memberId] with [boxPublic].
  ///
  /// Throws [VaultFormatException] for a public key that can't receive
  /// anything (one of low order): nobody's app makes such a key.
  static Uint8List seal(
    VaultCrypto crypto, {
    required String vaultId,
    required String memberId,
    required Uint8List boxPublic,
    required SecureKey vaultKey,
  }) {
    final plaintext = vaultKey.runUnlockedSync(
      (bytes) => Uint8List.fromList([..._context(vaultId, memberId), ...bytes]),
    );
    try {
      return crypto.boxSeal(message: plaintext, publicKey: boxPublic);
    } on SodiumException {
      throw const VaultFormatException('this public key can not be used');
    } finally {
      plaintext.fillRange(0, plaintext.length, 0);
    }
  }

  /// Opens [wrapped] with [identity]'s key and checks that the key inside
  /// is the one with the fingerprint [vkId], from a verified member list.
  ///
  /// Every failure throws the same [MemberKeyUnavailable]. The caller owns
  /// the returned key.
  static SecureKey open(
    VaultCrypto crypto, {
    required IdentityKeys identity,
    required String vaultId,
    required String memberId,
    required String vkId,
    required Uint8List wrapped,
  }) {
    final Uint8List plaintext;
    try {
      plaintext = identity.openSealed(wrapped);
    } on DecryptionFailed {
      throw const MemberKeyUnavailable();
    }
    try {
      final context = _context(vaultId, memberId);
      if (plaintext.length != context.length + VaultCrypto.keyBytes) {
        throw const MemberKeyUnavailable();
      }
      for (var i = 0; i < context.length; i++) {
        if (plaintext[i] != context[i]) throw const MemberKeyUnavailable();
      }
      final key = crypto.keyFromBytes(
        Uint8List.sublistView(plaintext, context.length),
      );
      if (VaultKeys.vkId(crypto, key) != vkId) {
        key.dispose();
        throw const MemberKeyUnavailable();
      }
      return key;
    } finally {
      plaintext.fillRange(0, plaintext.length, 0);
    }
  }

  static Uint8List _context(String vaultId, String memberId) {
    if (!isCanonicalUuid(vaultId) || !isCanonicalUuid(memberId)) {
      throw const VaultFormatException('not a lowercase UUID');
    }
    return VaultCrypto.utf8Bytes('$label|$vaultId|$memberId|');
  }
}

/// This member's copy of the vault key is missing, damaged, or not the key
/// the member list names. Which of these is deliberately not said. Another
/// owner can repair it by sealing the key again.
class MemberKeyUnavailable implements Exception {
  const MemberKeyUnavailable();

  @override
  String toString() => 'MemberKeyUnavailable';
}
