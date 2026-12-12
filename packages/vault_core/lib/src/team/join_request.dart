import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../crypto/vault_crypto.dart';
import '../format/format_error.dart';
import 'identity_keys.dart';
import 'team_format.dart';

/// What somebody sends an owner to be added to a team vault (SPEC §11.5):
/// their name and public keys, signed. It holds no secret.
///
/// A request that parses proves only that its sender has the signing key.
/// The owner has to compare [MemberKeys.fingerprint] with the person over
/// another channel before adding them.
@immutable
class JoinRequest {
  const JoinRequest._({
    required this.name,
    required this.keys,
    required this.text,
  });

  /// A request from [identity], under the [name] its owner typed.
  factory JoinRequest.create(IdentityKeys identity, String name) {
    if (!TeamFormat.isValidName(name)) {
      throw const VaultFormatException('this name can not be used');
    }
    final payload = TeamFormat.encodeJson({
      'name': name,
      ...identity.publicKeys.toJson(),
    });
    final signature = identity.sign(TeamFormat.joinRequestLabel, payload);
    return JoinRequest._(
      name: name,
      keys: identity.publicKeys,
      text: TeamFormat.encodeText(prefix, [...signature, ...payload]),
    );
  }

  /// Reads a request. Every problem, a bad signature included, throws the
  /// same [InvalidJoinRequest].
  factory JoinRequest.parse(VaultCrypto crypto, String text) {
    try {
      final bytes = TeamFormat.decodeText(
        text,
        prefix: prefix,
        maxLength: maxLength,
        what: 'a join request',
      );
      if (bytes.length <= TeamFormat.signatureBytes) {
        throw const InvalidJoinRequest();
      }
      final payload = Uint8List.sublistView(bytes, TeamFormat.signatureBytes);
      final json = TeamFormat.decodeJson(payload, 'join request');
      final name = json['name'];
      if (name is! String || !TeamFormat.isValidName(name)) {
        throw const InvalidJoinRequest();
      }
      final keys = MemberKeys.fromJson(json, 'join request');
      final signed = crypto.verify(
        message: Uint8List.fromList([
          ...utf8.encode(TeamFormat.joinRequestLabel),
          ...payload,
        ]),
        signature: Uint8List.sublistView(bytes, 0, TeamFormat.signatureBytes),
        publicKey: keys.signPublic,
      );
      if (!signed) throw const InvalidJoinRequest();
      return JoinRequest._(name: name, keys: keys, text: text.trim());
    } on VaultFormatException {
      throw const InvalidJoinRequest();
    }
  }

  static const String prefix = 'devvault-join:1:';
  static const int maxLength = 4096;

  /// The name the sender typed. The fingerprint doesn't cover it.
  final String name;
  final MemberKeys keys;

  /// The request as text, for a code or a QR.
  final String text;

  @override
  String toString() => 'JoinRequest(${keys.fingerprint})';
}

/// This text isn't a join request.
class InvalidJoinRequest implements Exception {
  const InvalidJoinRequest();

  @override
  String toString() => 'InvalidJoinRequest';
}
