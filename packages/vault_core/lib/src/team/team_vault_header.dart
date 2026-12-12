import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sodium/sodium_sumo.dart';

import '../crypto/vault_crypto.dart';
import '../format/envelope.dart';
import '../format/format_error.dart';
import '../format/json_reader.dart';
import '../format/vault_header.dart';
import '../keys/vault_keys.dart';
import 'identity_keys.dart';
import 'join_request.dart';
import 'member_list.dart';
import 'member_wrap.dart';
import 'team_format.dart';

/// `vault.json` of a team vault (SPEC §11.6): the signed member lists and
/// the vault key sealed to each member.
///
/// [TeamVaultHeader.parse] checks only the shape. Before using anything in a
/// file that came from storage, call [verify] with this device's pin.
@immutable
class TeamVaultHeader {
  TeamVaultHeader({
    required this.vaultId,
    required List<SignedMemberList> lists,
    required Map<String, Uint8List> wrappedVk,
  }) : lists = List.unmodifiable(lists),
       wrappedVk = Map.unmodifiable(wrappedVk) {
    if (!isCanonicalUuid(vaultId)) {
      throw const VaultFormatException('vault_id is not a lowercase UUID');
    }
    checkListOrder(vaultId, lists);
  }

  factory TeamVaultHeader.parse(String source) {
    if (source.length > maxLength) {
      throw const VaultFormatException('vault.json is too large');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(source);
    } on FormatException {
      throw const VaultFormatException('vault.json is not JSON');
    }
    final r = JsonReader(decoded, 'vault.json');
    if (r.value('format') != VaultHeader.format) {
      throw const VaultFormatException('not a DevVault vault');
    }
    final version = r.value('format_version');
    if (version is! int || version != formatVersion) {
      throw UnsupportedFormatVersion(version);
    }
    if (r.value('vault_type') != team) {
      throw const VaultFormatException('not a team vault');
    }
    return TeamVaultHeader(
      vaultId: r.string('vault_id'),
      lists: [
        for (final l in r.list('member_lists')) SignedMemberList.fromJson(l),
      ],
      wrappedVk: {
        for (final MapEntry(:key, :value) in r.map('wrapped_vk').entries)
          key: TeamFormat.decodeBase64(value, 'wrapped_vk'),
      },
    );
  }

  /// Version of this file. Clients that only know personal vaults (version
  /// 1) refuse it. Envelopes keep their own version, 1.
  static const int formatVersion = 2;
  static const String team = 'team';
  static const int maxLength = 16 * 1024 * 1024;

  final String vaultId;

  /// The current list last; before it, the ones a reader needs to follow
  /// changes of owners.
  final List<SignedMemberList> lists;

  /// Member id to the vault key sealed for them. Not signed: the `vk_id` in
  /// the signed list says which key is right (SPEC §11.7).
  final Map<String, Uint8List> wrappedVk;

  MemberList get current => lists.last.list;

  /// The pin that accepting this file gives: for a file that has passed
  /// [verify], or that this device made. Never for one just read from storage.
  MemberListPin get pin => MemberListPin.of(lists.last);

  /// Checks the member lists against this device's [pin] and that the file
  /// is for [vaultId]. Throws [MemberListRejected].
  void verify(
    VaultCrypto crypto, {
    required String vaultId,
    required MemberListPin pin,
  }) {
    if (vaultId != this.vaultId) {
      throw const VaultFormatException('vault.json is for another vault');
    }
    verifyMemberLists(crypto, vaultId: vaultId, lists: lists, pin: pin);
  }

  /// Opens the vault key with [identity]. Call [verify] first. Throws
  /// [NotAMember], or [MemberKeyUnavailable] when the wrap is damaged.
  SecureKey openVaultKey(VaultCrypto crypto, IdentityKeys identity) {
    final me = current.memberWith(identity.publicKeys);
    if (me == null) throw const NotAMember();
    final wrapped = wrappedVk[me.id];
    if (wrapped == null) throw const MemberKeyUnavailable();
    return MemberWrap.open(
      crypto,
      identity: identity,
      vaultId: vaultId,
      memberId: me.id,
      vkId: current.vkId,
      wrapped: wrapped,
    );
  }

  /// Top-level fields this version doesn't know are not kept: nobody signed
  /// them, so anybody with the bucket can have put them there.
  Map<String, Object?> toJson() => {
    'format': VaultHeader.format,
    'format_version': formatVersion,
    'vault_type': team,
    'vault_id': vaultId,
    'member_lists': [for (final l in lists) l.toJson()],
    'wrapped_vk': {
      for (final MapEntry(:key, :value) in wrappedVk.entries)
        key: base64.encode(value),
    },
  };

  /// Pretty, key-sorted JSON, like a personal `vault.json`.
  String toJsonString() =>
      '${const JsonEncoder.withIndent('  ').convert(sortKeys(toJson()))}\n';

  @override
  String toString() => 'TeamVaultHeader($vaultId, $current)';
}

/// Changes to a team vault's members (SPEC §11.9). Each returns a new
/// header; it counts only once it is written to the bucket with a
/// conditional write.
abstract final class TeamMembership {
  /// A new team vault with [identity] as its only member and owner. The
  /// caller owns the returned key.
  static (TeamVaultHeader, SecureKey) create(
    VaultCrypto crypto, {
    required IdentityKeys identity,
    required String vaultName,
    required String memberName,
    required DateTime now,
    String? vaultId,
  }) {
    final id = vaultId ?? VaultKeys.uuidV4(crypto);
    final me = TeamMember(
      id: VaultKeys.uuidV4(crypto),
      keys: identity.publicKeys,
      roleName: TeamRole.owner.name,
      addedAt: now,
    );
    final names = MemberNames(vault: vaultName, members: {me.id: memberName});
    final vaultKey = crypto.randomKey();
    try {
      final list = MemberList(
        vaultId: id,
        version: 1,
        vkId: VaultKeys.vkId(crypto, vaultKey),
        signedBy: me.id,
        signedAt: now,
        members: [me],
        names: names.seal(crypto, id, vaultKey),
      );
      final header = TeamVaultHeader(
        vaultId: id,
        lists: [SignedMemberList.sign(identity, list)],
        wrappedVk: _wraps(crypto, id, [me], vaultKey),
      );
      return (header, vaultKey);
    } catch (_) {
      vaultKey.dispose();
      rethrow;
    }
  }

  /// Adds the sender of [request], whose fingerprint the owner has
  /// confirmed with them. They can read everything already in the vault.
  static TeamVaultHeader addMember(
    VaultCrypto crypto,
    TeamVaultHeader header, {
    required IdentityKeys owner,
    required SecureKey vaultKey,
    required JoinRequest request,
    required TeamRole role,
    required DateTime now,
  }) {
    final current = header.current;
    for (final m in current.members) {
      if (m.keys.sharesAKeyWith(request.keys)) throw const AlreadyAMember();
    }
    if (current.members.length >= MemberList.maxMembers) {
      throw StateError('A team vault has at most ${MemberList.maxMembers}');
    }
    final member = TeamMember(
      id: VaultKeys.uuidV4(crypto),
      keys: request.keys,
      roleName: role.name,
      addedAt: now,
    );
    return next(
      crypto,
      header,
      owner: owner,
      vaultKey: vaultKey,
      members: [...current.members, member],
      newNames: {member.id: request.name},
      now: now,
    );
  }

  /// Gives the member [memberId] another [role]. Throws [LastOwner] when no
  /// owner would be left.
  static TeamVaultHeader changeRole(
    VaultCrypto crypto,
    TeamVaultHeader header, {
    required IdentityKeys owner,
    required SecureKey vaultKey,
    required String memberId,
    required TeamRole role,
    required DateTime now,
  }) {
    if (header.current.memberById(memberId) == null) throw const NotAMember();
    return next(
      crypto,
      header,
      owner: owner,
      vaultKey: vaultKey,
      members: [
        for (final m in header.current.members)
          m.id == memberId ? m.withRole(role) : m,
      ],
      now: now,
    );
  }

  /// Gives the vault another name.
  static TeamVaultHeader rename(
    VaultCrypto crypto,
    TeamVaultHeader header, {
    required IdentityKeys owner,
    required SecureKey vaultKey,
    required String vaultName,
    required DateTime now,
  }) => next(
    crypto,
    header,
    owner: owner,
    vaultKey: vaultKey,
    members: header.current.members,
    vaultName: vaultName,
    now: now,
  );

  /// The same members, with the vault key sealed again for each: repairs a
  /// damaged wrap.
  static TeamVaultHeader sealAgain(
    VaultCrypto crypto,
    TeamVaultHeader header, {
    required IdentityKeys owner,
    required SecureKey vaultKey,
    required DateTime now,
  }) => next(
    crypto,
    header,
    owner: owner,
    vaultKey: vaultKey,
    members: header.current.members,
    now: now,
  );

  /// The next version of [header], with [members], signed by [owner] and
  /// sealed for every one of them.
  ///
  /// [newVaultKey] replaces the vault key (a rotation, SPEC §11.10). Without
  /// it, nobody may be left out: a removed member would keep a working key.
  @internal
  static TeamVaultHeader next(
    VaultCrypto crypto,
    TeamVaultHeader header, {
    required IdentityKeys owner,
    required SecureKey vaultKey,
    required List<TeamMember> members,
    required DateTime now,
    Map<String, String> newNames = const {},
    String? vaultName,
    SecureKey? newVaultKey,
  }) {
    final current = header.current;
    final me = current.memberWith(owner.publicKeys);
    if (me == null || !me.isOwner) throw const NotAnOwner();
    if (VaultKeys.vkId(crypto, vaultKey) != current.vkId) {
      throw const VaultKeyMismatch();
    }
    if (!members.any((m) => m.isOwner)) throw const LastOwner();
    final staying = {for (final m in members) m.id};
    if (newVaultKey == null &&
        !current.members.every((m) => staying.contains(m.id))) {
      throw ArgumentError('Removing a member needs a new vault key');
    }
    final names = MemberNames.open(crypto, current, vaultKey);
    final newVaultName = vaultName ?? names?.vault;
    if (newVaultName == null) {
      // Only a faulty client could have signed these. Renaming repairs it.
      throw const VaultFormatException('the names in this vault are damaged');
    }
    final key = newVaultKey ?? vaultKey;
    final list = MemberList(
      vaultId: header.vaultId,
      version: current.version + 1,
      vkId: VaultKeys.vkId(crypto, key),
      signedBy: me.id,
      signedAt: now,
      members: members,
      previous: retainedMemberLists(header.lists).last.hash,
      names: MemberNames(
        vault: newVaultName,
        members: {
          for (final MapEntry(key: id, value: name) in {
            ...?names?.members,
            ...newNames,
          }.entries)
            if (staying.contains(id)) id: name,
        },
      ).seal(crypto, header.vaultId, key),
      unknownFields: current.unknownFields,
    );
    final updated = TeamVaultHeader(
      vaultId: header.vaultId,
      lists: appendMemberList(header.lists, SignedMemberList.sign(owner, list)),
      wrappedVk: _wraps(crypto, header.vaultId, members, key),
    );
    if (updated.toJsonString().length > TeamVaultHeader.maxLength) {
      throw const VaultFormatException('vault.json would be too large');
    }
    return updated;
  }

  static Map<String, Uint8List> _wraps(
    VaultCrypto crypto,
    String vaultId,
    List<TeamMember> members,
    SecureKey vaultKey,
  ) => {
    for (final m in members)
      m.id: MemberWrap.seal(
        crypto,
        vaultId: vaultId,
        memberId: m.id,
        boxPublic: m.keys.boxPublic,
        vaultKey: vaultKey,
      ),
  };
}

/// This identity isn't in the vault's member list: never added, or removed.
class NotAMember implements Exception {
  const NotAMember();

  @override
  String toString() => 'NotAMember';
}

/// Only an owner can change the members.
class NotAnOwner implements Exception {
  const NotAnOwner();

  @override
  String toString() => 'NotAnOwner';
}

/// The change would leave the vault without an owner, and then nobody could
/// ever change its members again.
class LastOwner implements Exception {
  const LastOwner();

  @override
  String toString() => 'LastOwner';
}

/// Somebody with one of these keys is already a member.
class AlreadyAMember implements Exception {
  const AlreadyAMember();

  @override
  String toString() => 'AlreadyAMember';
}
