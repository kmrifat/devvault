import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../format/envelope.dart';
import '../format/format_error.dart';
import 'member_list.dart';
import 'team_format.dart';

/// What an owner sends back to somebody they added (SPEC §11.5): which
/// vault, and the [MemberListPin] to check it against. It holds no secret.
///
/// The new member has to compare [fingerprint] with the owner over another
/// channel before opening the vault: anybody who controls the bucket could
/// show them a vault of their own.
@immutable
class Invitation {
  const Invitation._({
    required this.vaultId,
    required this.pin,
    required this.fingerprint,
    required this.text,
  });

  /// An invitation to [vaultId] as of [pin], whose list has the new member.
  factory Invitation.create(String vaultId, MemberListPin pin) =>
      Invitation._fromPayload(
        TeamFormat.encodeJson({'vault_id': vaultId, ...pin.toJson()}),
      );

  /// Reads an invitation. Every problem throws [InvalidInvitation].
  factory Invitation.parse(String text) {
    try {
      return Invitation._fromPayload(
        TeamFormat.decodeText(
          text,
          prefix: prefix,
          maxLength: maxLength,
          what: 'an invitation',
        ),
      );
    } on VaultFormatException {
      throw const InvalidInvitation();
    }
  }

  factory Invitation._fromPayload(Uint8List payload) {
    final json = TeamFormat.decodeJson(payload, 'invitation');
    final vaultId = json['vault_id'];
    if (vaultId is! String || !isCanonicalUuid(vaultId)) {
      throw const VaultFormatException('vault_id is not a lowercase UUID');
    }
    return Invitation._(
      vaultId: vaultId,
      pin: MemberListPin.fromJson(json),
      fingerprint: TeamFormat.fingerprint('invitation', payload),
      text: TeamFormat.encodeText(prefix, payload),
    );
  }

  static const String prefix = 'devvault-team:1:';
  static const int maxLength = 65536;

  final String vaultId;
  final MemberListPin pin;

  /// What the owner and the new member compare (SPEC §11.4).
  final String fingerprint;

  /// The invitation as text, for a code or a QR.
  final String text;

  @override
  String toString() => 'Invitation($fingerprint)';
}

/// This text isn't an invitation to a team vault.
class InvalidInvitation implements Exception {
  const InvalidInvitation();

  @override
  String toString() => 'InvalidInvitation';
}
