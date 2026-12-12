import 'package:meta/meta.dart';

import '../crypto/vault_crypto.dart';
import '../format/envelope.dart';
import '../format/format_error.dart';
import '../model/records.dart';
import 'identity_keys.dart';
import 'member_list.dart';

/// The two items a personal vault keeps for team vaults (SPEC §11.3,
/// §11.8). They are items so that versions that don't know them still sync,
/// merge and rotate them. They aren't credentials: nothing lists, searches,
/// exports or hands them to an agent.
abstract final class TeamItems {
  static const String identityType = 'team_identity';
  static const String vaultType = 'team_vault';

  /// Any item whose type starts with `team_` is a client's own (SPEC §11.3):
  /// a team build keeps others than the two above.
  static bool isTeamItem(Item item) => item.typeName.startsWith('team_');

  /// The extra top-level field of an identity item. **Secret.**
  static Map<String, Object?> identityFields(IdentityKeys identity) => {
    'identity': identity.toStored(),
  };

  /// The identity in [item]. Throws [VaultFormatException] when it can't be
  /// read; it must then be left as it is, never replaced.
  static IdentityKeys identityOf(VaultCrypto crypto, Item item) =>
      IdentityKeys.fromStored(crypto, item.unknownFields['identity']);

  /// The identity items in [items], the one to use for new vaults first
  /// (SPEC §11.3): two devices that were offline can each have made one.
  static List<Item> identitiesIn(Iterable<Item> items) =>
      items.where((i) => i.typeName == identityType).toList()..sort((a, b) {
        final byAge = a.createdAt.compareTo(b.createdAt);
        return byAge != 0 ? byAge : a.id.compareTo(b.id);
      });
}

/// What a person's devices know about a team vault they are in, from a
/// `team_vault` item: enough to check the bucket's copy the first time.
@immutable
class TeamLink {
  const TeamLink({required this.vaultId, required this.pin});

  /// Throws [VaultFormatException] when [item] can't be read.
  factory TeamLink.of(Item item) {
    final json = item.unknownFields['team'];
    if (json is! Map<String, Object?>) {
      throw const VaultFormatException('team must be an object');
    }
    final vaultId = json['vault_id'];
    if (vaultId is! String || !isCanonicalUuid(vaultId)) {
      throw const VaultFormatException('team.vault_id is not a UUID');
    }
    return TeamLink(vaultId: vaultId, pin: MemberListPin.fromJson(json));
  }

  final String vaultId;
  final MemberListPin pin;

  /// The item's extra top-level field.
  Map<String, Object?> toFields() => {
    'team': {'vault_id': vaultId, ...pin.toJson()},
  };
}

/// Which of two `team_vault` items has the newer pin, or null when neither
/// can be told to (they aren't both readable links to one vault).
Item? newerTeamLink(Item a, Item b) {
  if (a.typeName != TeamItems.vaultType || b.typeName != a.typeName) {
    return null;
  }
  try {
    final x = TeamLink.of(a), y = TeamLink.of(b);
    if (x.vaultId != y.vaultId) return null;
    return y.pin.version > x.pin.version ? b : a;
  } on VaultFormatException {
    return null;
  }
}
