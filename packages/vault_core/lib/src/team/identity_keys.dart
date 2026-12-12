import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sodium/sodium_sumo.dart';

import '../crypto/vault_crypto.dart';
import '../format/format_error.dart';
import '../keys/recovery_key.dart';
import 'team_format.dart';

/// The public half of an identity: what a team knows about a member.
@immutable
class MemberKeys {
  MemberKeys({required Uint8List signPublic, required Uint8List boxPublic})
    : signPublic = Uint8List.fromList(signPublic).asUnmodifiableView(),
      boxPublic = Uint8List.fromList(boxPublic).asUnmodifiableView() {
    if (signPublic.length != TeamFormat.keyBytes ||
        boxPublic.length != TeamFormat.keyBytes) {
      throw const VaultFormatException('a public key is 32 bytes');
    }
  }

  /// Reads `sign_public` and `box_public` from [json].
  factory MemberKeys.fromJson(Map<String, Object?> json, String what) =>
      MemberKeys(
        signPublic: TeamFormat.decodeBase64(
          json['sign_public'],
          '$what.sign_public',
          length: TeamFormat.keyBytes,
        ),
        boxPublic: TeamFormat.decodeBase64(
          json['box_public'],
          '$what.box_public',
          length: TeamFormat.keyBytes,
        ),
      );

  /// Ed25519: checks this person's signatures.
  final Uint8List signPublic;

  /// X25519: the vault key is sealed to it.
  final Uint8List boxPublic;

  Map<String, Object?> toJson() => {
    'sign_public': base64.encode(signPublic),
    'box_public': base64.encode(boxPublic),
  };

  /// What two people compare before one adds the other (SPEC §11.4).
  String get fingerprint =>
      TeamFormat.fingerprint('identity', [...signPublic, ...boxPublic]);

  /// Whether [other] has either of these two keys.
  bool sharesAKeyWith(MemberKeys other) =>
      _same(other.signPublic, signPublic) || _same(other.boxPublic, boxPublic);

  @override
  bool operator ==(Object other) =>
      other is MemberKeys &&
      _same(other.signPublic, signPublic) &&
      _same(other.boxPublic, boxPublic);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(signPublic), Object.hashAll(boxPublic));

  @override
  String toString() => 'MemberKeys($fingerprint)';

  static bool _same(Uint8List a, Uint8List b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// A person's identity for team vaults (SPEC §11.3): an Ed25519 pair to
/// sign with and an X25519 pair to receive vault keys, both derived from
/// one 32-byte seed.
///
/// Every secret is in a [SecureKey]; [dispose] when done.
class IdentityKeys {
  IdentityKeys._(
    this._crypto,
    this._seed,
    this._signSecret,
    this._boxSecret,
    this.publicKeys,
  );

  /// A new random identity.
  factory IdentityKeys.generate(VaultCrypto crypto) =>
      IdentityKeys.fromSeed(crypto, crypto.randomKey());

  /// The identity of [seed]. Takes ownership of it.
  factory IdentityKeys.fromSeed(VaultCrypto crypto, SecureKey seed) {
    if (seed.length != TeamFormat.keyBytes) {
      seed.dispose();
      throw const VaultFormatException('an identity seed is 32 bytes');
    }
    SecureKey derive(String info) => crypto.hkdfSha256(
      ikm: seed,
      salt: VaultCrypto.utf8Bytes(TeamFormat.identitySalt),
      info: info,
    );
    final signSeed = derive(TeamFormat.identitySignInfo);
    final boxSecret = derive(TeamFormat.identityBoxInfo);
    final signPair = crypto.signKeyPair(signSeed);
    signSeed.dispose();
    return IdentityKeys._(
      crypto,
      seed,
      signPair.secretKey,
      boxSecret,
      MemberKeys(
        signPublic: signPair.publicKey,
        boxPublic: crypto.boxPublicKey(boxSecret),
      ),
    );
  }

  /// Reads the `identity` field of a `team_identity` item. The error never
  /// holds the value.
  factory IdentityKeys.fromStored(VaultCrypto crypto, Object? json) {
    if (json is! Map<String, Object?>) {
      throw const VaultFormatException('identity must be an object');
    }
    final bytes = TeamFormat.decodeBase64(
      json['seed'],
      'identity.seed',
      length: TeamFormat.keyBytes,
    );
    final seed = crypto.keyFromBytes(bytes);
    bytes.fillRange(0, bytes.length, 0);
    return IdentityKeys.fromSeed(crypto, seed);
  }

  /// Reads a printed identity. Throws [RecoveryKeyFormatException] for a
  /// typo.
  factory IdentityKeys.fromPrinted(VaultCrypto crypto, String text) =>
      IdentityKeys.fromSeed(crypto, RecoveryKey.parse(crypto, text).key);

  final VaultCrypto _crypto;
  final SecureKey _seed;
  final SecureKey _signSecret;
  final SecureKey _boxSecret;

  final MemberKeys publicKeys;
  bool _disposed = false;

  /// Wiped secure memory must never be read again.
  void _checkUsable() {
    if (_disposed) throw StateError('This identity was disposed');
  }

  /// The `identity` field of a `team_identity` item. **Secret**: only ever
  /// put it inside an encrypted record.
  Map<String, Object?> toStored() {
    _checkUsable();
    return {'seed': _seed.runUnlockedSync((bytes) => base64.encode(bytes))};
  }

  /// The seed as text for paper, in the form of a recovery key. **Secret.**
  String toPrinted() {
    _checkUsable();
    return RecoveryKey.fromKey(_seed).toDisplayString();
  }

  /// Signs [label] followed by [bytes].
  Uint8List sign(String label, List<int> bytes) {
    _checkUsable();
    return _crypto.sign(
      message: Uint8List.fromList([...utf8.encode(label), ...bytes]),
      secretKey: _signSecret,
    );
  }

  /// Opens what was sealed to this identity's X25519 key. Throws
  /// [DecryptionFailed].
  Uint8List openSealed(Uint8List cipherText) {
    _checkUsable();
    return _crypto.boxSealOpen(
      cipherText: cipherText,
      publicKey: publicKeys.boxPublic,
      secretKey: _boxSecret,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _seed.dispose();
    _signSecret.dispose();
    _boxSecret.dispose();
  }

  @override
  String toString() => 'IdentityKeys(${publicKeys.fingerprint})';
}
