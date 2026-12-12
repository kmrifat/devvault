import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sodium/sodium_sumo.dart';

import '../crypto/vault_crypto.dart';
import '../format/envelope.dart';
import '../format/format_error.dart';
import '../format/json_reader.dart';
import '../format/timestamps.dart';
import 'identity_keys.dart';
import 'team_format.dart';

/// What a member may do (SPEC §11.6). Only [owner] is enforced by the
/// format: a [viewer] holds the same vault key as everyone else.
enum TeamRole {
  owner,
  editor,
  viewer;

  /// A role this version doesn't know counts as the least: [viewer].
  static TeamRole parse(String name) => switch (name) {
    'owner' => owner,
    'editor' => editor,
    _ => viewer,
  };
}

/// One member of a team vault, as the signed list has them.
@immutable
class TeamMember {
  TeamMember({
    required this.id,
    required this.keys,
    required this.roleName,
    required this.addedAt,
    Map<String, Object?> unknownFields = const {},
  }) : unknownFields = Map.unmodifiable(unknownFields) {
    if (!isCanonicalUuid(id)) {
      throw const VaultFormatException('member.id is not a lowercase UUID');
    }
  }

  factory TeamMember.fromJson(Object? json) {
    final r = JsonReader(json, 'member');
    return TeamMember(
      id: r.string('id'),
      keys: MemberKeys.fromJson(r.raw, 'member'),
      roleName: r.string('role'),
      addedAt: r.timestamp('added_at'),
      unknownFields: r.unknown(const {
        'id',
        'sign_public',
        'box_public',
        'role',
        'added_at',
      }),
    );
  }

  final String id;
  final MemberKeys keys;

  /// The role as written, kept when this version doesn't know it.
  final String roleName;
  final DateTime addedAt;
  final Map<String, Object?> unknownFields;

  TeamRole get role => TeamRole.parse(roleName);
  bool get isOwner => role == TeamRole.owner;

  TeamMember withRole(TeamRole role) => TeamMember(
    id: id,
    keys: keys,
    roleName: role.name,
    addedAt: addedAt,
    unknownFields: unknownFields,
  );

  Map<String, Object?> toJson() => {
    ...unknownFields,
    'id': id,
    ...keys.toJson(),
    'role': roleName,
    'added_at': formatTimestamp(addedAt),
  };

  @override
  String toString() => 'TeamMember($id, $roleName)';
}

/// The members of a team vault at one version (SPEC §11.6).
@immutable
class MemberList {
  MemberList({
    required this.vaultId,
    required this.version,
    required this.vkId,
    required this.signedBy,
    required this.signedAt,
    required List<TeamMember> members,
    required Uint8List names,
    this.previous,
    Map<String, Object?> unknownFields = const {},
  }) : members = List.unmodifiable(members),
       names = Uint8List.fromList(names).asUnmodifiableView(),
       unknownFields = Map.unmodifiable(unknownFields) {
    if (!isCanonicalUuid(vaultId) || !isCanonicalUuid(signedBy)) {
      throw const VaultFormatException('member list: not a lowercase UUID');
    }
    if (version < 1 || version > maxVersion) {
      throw const VaultFormatException('member list: version out of range');
    }
    final previous = this.previous;
    if ((previous == null) != (version == 1) ||
        (previous != null && !_hex32.hasMatch(previous))) {
      throw const VaultFormatException('member list: previous');
    }
    if (!_hex32.hasMatch(vkId)) {
      throw const VaultFormatException('member list: vk_id is not 32 bytes');
    }
    if (members.isEmpty || members.length > maxMembers) {
      throw const VaultFormatException('member list: number of members');
    }
    if (!members.any((m) => m.isOwner)) {
      throw const VaultFormatException('member list: no owner');
    }
    String text(Uint8List key) => base64.encode(key);
    if ({for (final m in members) m.id}.length != members.length ||
        {for (final m in members) text(m.keys.signPublic)}.length !=
            members.length ||
        {for (final m in members) text(m.keys.boxPublic)}.length !=
            members.length) {
      throw const VaultFormatException('member list: a member is repeated');
    }
  }

  /// Parses the bytes of a list. They prove nothing until
  /// [verifyMemberLists] has accepted them.
  factory MemberList.parse(List<int> bytes) {
    final r = JsonReader(
      TeamFormat.decodeJson(bytes, 'member list'),
      'member list',
    );
    if (r.integer('schema') != schema) {
      throw const VaultFormatException('member list: unknown schema');
    }
    if (r.value('members') is! List) {
      throw const VaultFormatException('member list.members must be a list');
    }
    return MemberList(
      vaultId: r.string('vault_id'),
      version: r.integer('version'),
      vkId: r.string('vk_id'),
      signedBy: r.string('signed_by'),
      signedAt: r.timestamp('signed_at'),
      members: [for (final m in r.list('members')) TeamMember.fromJson(m)],
      names: TeamFormat.decodeBase64(r.value('names'), 'member list.names'),
      previous: r.optionalString('previous'),
      unknownFields: r.unknown(const {
        'schema',
        'vault_id',
        'version',
        'vk_id',
        'signed_by',
        'signed_at',
        'members',
        'names',
        'previous',
      }),
    );
  }

  static const int schema = 1;
  static const int maxMembers = 256;
  static const int maxVersion = 0x1FFFFFFFFFFFFF; // 2^53 - 1
  static final RegExp _hex32 = RegExp(r'^[0-9a-f]{64}$');

  final String vaultId;
  final int version;

  /// [SignedMemberList.hash] of the list before this one in the file, null
  /// in version 1. The current signature so covers the whole history.
  final String? previous;

  /// Fingerprint of the vault key this list goes with (SPEC §4.4).
  final String vkId;

  /// Id of the owner who signed it.
  final String signedBy;

  /// By the signer's clock. For showing, never for deciding.
  final DateTime signedAt;
  final List<TeamMember> members;

  /// The [MemberNames] of this list, sealed under the vault key.
  final Uint8List names;
  final Map<String, Object?> unknownFields;

  Iterable<TeamMember> get owners => members.where((m) => m.isOwner);

  /// The member with exactly these [keys], or null.
  TeamMember? memberWith(MemberKeys keys) {
    for (final m in members) {
      if (m.keys == keys) return m;
    }
    return null;
  }

  TeamMember? memberById(String id) {
    for (final m in members) {
      if (m.id == id) return m;
    }
    return null;
  }

  Map<String, Object?> toJson() => {
    ...unknownFields,
    'schema': schema,
    'vault_id': vaultId,
    'version': version,
    'vk_id': vkId,
    'signed_by': signedBy,
    'signed_at': formatTimestamp(signedAt),
    'members': [for (final m in members) m.toJson()],
    'names': base64.encode(names),
    'previous': previous,
  };

  @override
  String toString() =>
      'MemberList(version $version, ${members.length} members)';
}

/// A [MemberList] as carried in `vault.json`: the exact bytes that were
/// signed, and the signature.
@immutable
class SignedMemberList {
  SignedMemberList._(Uint8List bytes, Uint8List signature, this.list)
    : bytes = Uint8List.fromList(bytes).asUnmodifiableView(),
      signature = Uint8List.fromList(signature).asUnmodifiableView();

  /// Signs [list] with [identity], which must be the member it names in
  /// [MemberList.signedBy].
  factory SignedMemberList.sign(IdentityKeys identity, MemberList list) {
    final bytes = TeamFormat.encodeJson(list.toJson());
    return SignedMemberList._(bytes, identity.sign(label, bytes), list);
  }

  factory SignedMemberList.fromJson(Object? json) {
    final r = JsonReader(json, 'member_lists entry');
    final bytes = TeamFormat.decodeBase64(r.value('list'), 'list');
    return SignedMemberList._(
      bytes,
      TeamFormat.decodeBase64(
        r.value('signature'),
        'signature',
        length: TeamFormat.signatureBytes,
      ),
      MemberList.parse(bytes),
    );
  }

  static const String label = '${TeamFormat.label}/member-list\n';

  final Uint8List bytes;
  final Uint8List signature;
  final MemberList list;

  int get version => list.version;

  /// hex(SHA-256([bytes])).
  String get hash => [
    for (final b in VaultCrypto.sha256(bytes))
      b.toRadixString(16).padLeft(2, '0'),
  ].join();

  bool isSignedBy(VaultCrypto crypto, Uint8List signPublic) => crypto.verify(
    message: Uint8List.fromList([...utf8.encode(label), ...bytes]),
    signature: signature,
    publicKey: signPublic,
  );

  Map<String, Object?> toJson() => {
    'list': base64.encode(bytes),
    'signature': base64.encode(signature),
  };

  @override
  String toString() => 'SignedMemberList(version $version)';
}

/// The names in a team vault, encrypted with its key so that the storage
/// provider can't see who the members are (SPEC §11.6).
@immutable
class MemberNames {
  MemberNames({required this.vault, required Map<String, String> members})
    : members = Map.unmodifiable(members) {
    if (!TeamFormat.isValidName(vault) ||
        !members.values.every(TeamFormat.isValidName)) {
      throw const VaultFormatException('this name can not be used');
    }
  }

  /// Whether [name] can be a vault's or a member's name (SPEC §11.6): what
  /// a form checks before it asks for one.
  static bool isValid(String name) => TeamFormat.isValidName(name);

  /// The vault's name, as its creator typed it.
  final String vault;

  /// Member id to the name that member typed.
  final Map<String, String> members;

  Uint8List seal(VaultCrypto crypto, String vaultId, SecureKey vaultKey) =>
      Envelope.seal(
        crypto,
        slot: _slot(vaultId),
        key: vaultKey,
        plaintext: TeamFormat.encodeJson({
          'schema': 1,
          'vault': vault,
          'members': members,
        }),
      );

  /// The names in [list], or null when they can't be opened or read: names
  /// are labels, and clients then show fingerprints. A single unusable name
  /// is left out.
  static MemberNames? open(
    VaultCrypto crypto,
    MemberList list,
    SecureKey vaultKey,
  ) {
    try {
      final r = JsonReader(
        TeamFormat.decodeJson(
          Envelope.open(
            crypto,
            slot: _slot(list.vaultId),
            key: vaultKey,
            envelope: list.names,
          ),
          'names',
        ),
        'names',
      );
      return MemberNames(
        vault: r.string('vault'),
        members: {
          for (final MapEntry(:key, :value) in r.map('members').entries)
            if (value is String && TeamFormat.isValidName(value)) key: value,
        },
      );
    } on DecryptionFailed {
      return null;
    } on VaultFormatException {
      return null;
    }
  }

  static ObjectSlot _slot(String vaultId) => ObjectSlot(
    vaultId: vaultId,
    objectId: vaultId,
    type: ObjectType.memberNames,
  );

  @override
  String toString() => 'MemberNames(${members.length})';
}

/// The newest member list a device has accepted (SPEC §11.8): what it
/// checks the next one against.
@immutable
class MemberListPin {
  MemberListPin({
    required this.version,
    required this.listHash,
    required Iterable<Uint8List> owners,
  }) : owners = List.unmodifiable([
         for (final o in owners) Uint8List.fromList(o).asUnmodifiableView(),
       ]) {
    if (version < 1 || version > MemberList.maxVersion) {
      throw const VaultFormatException('pin: version out of range');
    }
    if (!MemberList._hex32.hasMatch(listHash)) {
      throw const VaultFormatException('pin: list_hash is not 32 bytes');
    }
    if (this.owners.isEmpty ||
        this.owners.length > MemberList.maxMembers ||
        this.owners.any((o) => o.length != TeamFormat.keyBytes) ||
        _ownerSet(this.owners).length != this.owners.length) {
      throw const VaultFormatException('pin: owners');
    }
  }

  /// The pin for [signed], a list this device has verified or made itself.
  factory MemberListPin.of(SignedMemberList signed) => MemberListPin(
    version: signed.version,
    listHash: signed.hash,
    owners: signed.list.owners.map((m) => m.keys.signPublic),
  );

  factory MemberListPin.fromJson(Map<String, Object?> json) {
    final r = JsonReader(json, 'pin');
    return MemberListPin(
      version: r.integer('version'),
      listHash: r.string('list_hash'),
      owners: [
        for (final o in r.list('owners'))
          TeamFormat.decodeBase64(o, 'pin.owners', length: TeamFormat.keyBytes),
      ],
    );
  }

  final int version;
  final String listHash;

  /// The Ed25519 key of every owner in that list.
  final List<Uint8List> owners;

  Map<String, Object?> toJson() => {
    'version': version,
    'list_hash': listHash,
    'owners': [for (final o in owners) base64.encode(o)],
  };

  @override
  String toString() => 'MemberListPin(version $version)';
}

/// Checks [lists], from a `vault.json`, against what this device accepted
/// last (SPEC §11.8), and returns the current list. Nothing in the file may
/// be used before this succeeds.
///
/// Throws [MemberListRejected]; the pin then stays as it is.
SignedMemberList verifyMemberLists(
  VaultCrypto crypto, {
  required String vaultId,
  required List<SignedMemberList> lists,
  required MemberListPin pin,
}) {
  checkListOrder(vaultId, lists);
  const untrusted = MemberListRejected(MemberListProblem.untrusted);

  // 1. From what this device trusts to the current list.
  var trusted = pin.owners;
  for (final entry in lists) {
    if (entry.version < pin.version) continue;
    if (entry.version == pin.version) {
      if (entry.hash != pin.listHash) {
        throw const MemberListRejected(MemberListProblem.forked);
      }
    } else if (!trusted.any((key) => entry.isSignedBy(crypto, key))) {
      throw untrusted;
    }
    trusted = [for (final o in entry.list.owners) o.keys.signPublic];
  }
  if (lists.last.version < pin.version) {
    throw const MemberListRejected(MemberListProblem.rolledBack);
  }

  // 2. The whole history. This device may not need it any more, but the
  // next writer publishes it again for devices that do.
  SignedMemberList? before;
  for (final entry in lists) {
    final signer = (before ?? entry).list.memberById(entry.list.signedBy);
    if (entry.list.previous != before?.hash ||
        signer == null ||
        !signer.isOwner ||
        !entry.isSignedBy(crypto, signer.keys.signPublic)) {
      throw untrusted;
    }
    before = entry;
  }
  return lists.last;
}

/// The shape every `member_lists` must have: not empty, at most
/// [maxMemberLists], one vault, versions ascending from 1.
void checkListOrder(String vaultId, List<SignedMemberList> lists) {
  if (lists.isEmpty || lists.length > maxMemberLists) {
    throw const VaultFormatException('member_lists: number of lists');
  }
  if (lists.first.version != 1) {
    throw const VaultFormatException('member_lists: version 1 is missing');
  }
  var last = 0;
  for (final entry in lists) {
    if (entry.list.vaultId != vaultId) {
      throw const VaultFormatException('member_lists: another vault');
    }
    if (entry.version <= last) {
      throw const VaultFormatException('member_lists: versions must ascend');
    }
    last = entry.version;
  }
}

const int maxMemberLists = 1024;

/// The entries of a verified [lists] that stay when a new list replaces the
/// current one. The current one is kept only if a later reader needs it to
/// follow a change of owners (SPEC §11.8). The new list's
/// [MemberList.previous] is the hash of the last of these.
List<SignedMemberList> retainedMemberLists(List<SignedMemberList> lists) {
  Set<String> ownersOf(SignedMemberList l) =>
      _ownerSet(l.list.owners.map((m) => m.keys.signPublic));
  final current = lists.last;
  final earlier = lists.sublist(0, lists.length - 1);
  final keep =
      earlier.isEmpty || !_sameSet(ownersOf(earlier.last), ownersOf(current));
  return [...earlier, if (keep) current];
}

/// [lists] with [next] as the current list.
List<SignedMemberList> appendMemberList(
  List<SignedMemberList> lists,
  SignedMemberList next,
) {
  final kept = retainedMemberLists(lists);
  if (next.version != lists.last.version + 1 ||
      next.list.previous != kept.last.hash) {
    throw ArgumentError('not the list after version ${lists.last.version}');
  }
  return [...kept, next];
}

Set<String> _ownerSet(Iterable<Uint8List> keys) => {
  for (final k in keys) base64.encode(k),
};

bool _sameSet(Set<String> a, Set<String> b) =>
    a.length == b.length && a.containsAll(b);

enum MemberListProblem {
  /// Not signed by an owner this device trusts.
  untrusted,

  /// Older than a list this device has already accepted.
  rolledBack,

  /// A different list under the version this device accepted.
  forked,
}

/// The bucket's member list can't be accepted. This can be an attack or a
/// mistake, such as a bucket restored from a backup; it can't be told which.
class MemberListRejected implements Exception {
  const MemberListRejected(this.problem);

  final MemberListProblem problem;

  @override
  String toString() => 'MemberListRejected(${problem.name})';
}
