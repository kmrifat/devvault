import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../crypto/vault_crypto.dart';
import '../format/envelope.dart';
import '../format/format_error.dart';
import '../keys/vault_keys.dart';
import '../store/vault_store.dart';
import '../vault/reencrypt.dart';
import 'identity_keys.dart';
import 'member_list.dart';
import 'team_format.dart';
import 'team_vault_header.dart';

/// Replaces the vault key of a team vault, usually to remove members (SPEC
/// §11.10). In three steps, because the new `vault.json` has to reach the
/// bucket before anything is re-encrypted:
///
/// 1. [begin] signs the new `vault.json` and keeps it, with the new key, in
///    a device-local journal sealed with the old key.
/// 2. The caller writes [vaultJson] to the bucket, conditionally. Refused:
///    [abandon]. Unknown: look whether the bucket's file has the new `vk_id`
///    before going on. Until it is there, nobody has been removed.
/// 3. [finish] re-encrypts the local copy.
///
/// After a crash, [pending] finds the journal.
class TeamRotation {
  TeamRotation._(
    this._crypto,
    this._store,
    this._oldKey,
    this._newKey,
    this.vaultJson,
    this.next,
    this._committed,
    this._header,
  );

  final VaultCrypto _crypto;
  final VaultStore _store;

  /// Copies of this object's own, so they live exactly as long as it does.
  final SecureKey _oldKey;
  final SecureKey _newKey;
  bool _closed = false;

  /// The new `vault.json`, byte for byte as it goes to the bucket.
  final Uint8List vaultJson;

  /// [vaultJson], parsed.
  final TeamVaultHeader next;

  /// The `vault.json` being replaced.
  final TeamVaultHeader _header;
  bool _committed;

  /// Whether [finish] has started: objects may already be under the new
  /// key, so the rotation can only be finished.
  bool get isCommitted => _committed;

  /// `state(1) || new vault key(32) || vault.json`.
  static const int _jsonOffset = 1 + VaultCrypto.keyBytes;
  static const String journalLabel = '${TeamFormat.label}/rotation-journal';

  /// Prepares a rotation of the vault in [store], whose `vault.json` is
  /// [header] (verified) and whose key is [vaultKey] (which stays the
  /// caller's). The members in [remove] are left out of the new list.
  ///
  /// Throws [NotAnOwner], [NotAMember] for an unknown id,
  /// [CannotRemoveYourself], or [RotationPending] when an earlier rotation
  /// is unfinished.
  static Future<TeamRotation> begin(
    VaultCrypto crypto, {
    required VaultStore store,
    required TeamVaultHeader header,
    required SecureKey vaultKey,
    required IdentityKeys owner,
    required DateTime now,
    Set<String> remove = const {},
  }) async {
    final unfinished = await pending(
      crypto,
      store: store,
      header: header,
      vaultKey: vaultKey,
    );
    if (unfinished != null) {
      unfinished.dispose();
      throw const RotationPending();
    }
    final members = header.current.members;
    final ids = {for (final m in members) m.id};
    if (!ids.containsAll(remove)) throw const NotAMember();
    final me = header.current.memberWith(owner.publicKeys);
    if (me != null && remove.contains(me.id)) {
      throw const CannotRemoveYourself();
    }

    final newKey = crypto.randomKey();
    try {
      final next = TeamMembership.next(
        crypto,
        header,
        owner: owner,
        vaultKey: vaultKey,
        newVaultKey: newKey,
        members: [
          for (final m in members)
            if (!remove.contains(m.id)) m,
        ],
        now: now,
      );
      final vaultJson = VaultCrypto.utf8Bytes(next.toJsonString());
      await store.writeJournal(
        _sealJournal(
          crypto,
          header,
          vaultKey,
          newKey,
          vaultJson,
          committed: false,
        ),
      );
      return TeamRotation._(
        crypto,
        store,
        vaultKey.copy(),
        newKey,
        vaultJson,
        next,
        false,
        header,
      );
    } catch (_) {
      newKey.dispose();
      rethrow;
    }
  }

  /// Moves this device to [next], a verified `vault.json` with another key
  /// that an owner put in the bucket; [newKey] is that key, opened with this
  /// member's own wrap. Takes ownership of [newKey]. It is committed by
  /// nature: all that is left is [finish].
  static Future<TeamRotation> adopt(
    VaultCrypto crypto, {
    required VaultStore store,
    required TeamVaultHeader header,
    required SecureKey vaultKey,
    required TeamVaultHeader next,
    required SecureKey newKey,
  }) async {
    final vaultJson = VaultCrypto.utf8Bytes(next.toJsonString());
    await store.writeJournal(
      _sealJournal(
        crypto,
        header,
        vaultKey,
        newKey,
        vaultJson,
        committed: true,
      ),
    );
    return TeamRotation._(
      crypto,
      store,
      vaultKey.copy(),
      newKey,
      vaultJson,
      next,
      true,
      header,
    );
  }

  /// The unfinished rotation in [store], or null. [header] is the local
  /// `vault.json` and [vaultKey] its key.
  ///
  /// Two kinds of journal are deleted: one that [vaultKey] doesn't open, left
  /// over from a rotation that finished; and one that was never committed and
  /// doesn't follow [header], because another owner's change came first.
  ///
  /// A committed one that doesn't hold a valid next `vault.json` throws
  /// [VaultFormatException] or [MemberListRejected], and is kept: it may
  /// have the only key to some objects.
  static Future<TeamRotation?> pending(
    VaultCrypto crypto, {
    required VaultStore store,
    required TeamVaultHeader header,
    required SecureKey vaultKey,
  }) async {
    final journal = await store.readJournal();
    if (journal == null) return null;
    final Uint8List plaintext;
    try {
      if (journal.length < VaultCrypto.nonceBytes) {
        throw const DecryptionFailed();
      }
      plaintext = crypto.aeadDecrypt(
        cipherText: Uint8List.sublistView(journal, VaultCrypto.nonceBytes),
        additionalData: _journalAad(header),
        nonce: Uint8List.sublistView(journal, 0, VaultCrypto.nonceBytes),
        key: vaultKey,
      );
    } on DecryptionFailed {
      await store.deleteJournal();
      return null;
    }
    if (plaintext.length <= _jsonOffset || plaintext[0] > 1) {
      throw const VaultFormatException('rotation journal is malformed');
    }
    final committed = plaintext[0] == 1;
    final newKey = crypto.keyFromBytes(
      Uint8List.sublistView(plaintext, 1, _jsonOffset),
    );
    final vaultJson = plaintext.sublist(_jsonOffset);
    plaintext.fillRange(0, plaintext.length, 0);
    try {
      final String source;
      try {
        source = utf8.decode(vaultJson);
      } on FormatException {
        throw const VaultFormatException('rotation journal is not UTF-8');
      }
      final next = TeamVaultHeader.parse(source)
        ..verify(crypto, vaultId: header.vaultId, pin: header.pin);
      // Another owner's rotation can be several versions ahead.
      final follows = committed
          ? next.current.version > header.current.version
          : next.current.version == header.current.version + 1;
      if (!follows || next.current.vkId != VaultKeys.vkId(crypto, newKey)) {
        throw const VaultFormatException('rotation journal does not match');
      }
      return TeamRotation._(
        crypto,
        store,
        vaultKey.copy(),
        newKey,
        vaultJson,
        next,
        committed,
        header,
      );
    } catch (e) {
      newKey.dispose();
      if (committed ||
          (e is! VaultFormatException && e is! MemberListRejected)) {
        rethrow;
      }
      await store.deleteJournal();
      return null;
    }
  }

  /// Call once [vaultJson] is in the bucket (at once for a vault that
  /// doesn't sync). Re-encrypts every object in the store, then replaces the local
  /// `vault.json` and removes the journal and the old blobs. Returns the new
  /// vault key, which is the caller's. The old one is still the caller's to
  /// dispose.
  Future<SecureKey> finish() async {
    _checkOpen();
    if (!_committed) {
      await _store.writeJournal(
        _sealJournal(
          _crypto,
          _header,
          _oldKey,
          _newKey,
          vaultJson,
          committed: true,
        ),
      );
      _committed = true;
    }
    await reencryptBases(
      _crypto,
      _store,
      vaultId: next.vaultId,
      oldKey: _oldKey,
      newKey: _newKey,
    );
    final retired = await reencryptStore(
      _crypto,
      _store,
      vaultId: next.vaultId,
      oldKey: _oldKey,
      newKey: _newKey,
    );
    await _store.writeTeamHeader(next);
    await _store.deleteJournal();
    for (final id in retired) {
      await _store.delete(ObjectType.blob, id);
    }
    final newKey = _newKey.copy();
    dispose();
    return newKey;
  }

  /// Drops the rotation: the bucket took another change first. Nothing has
  /// been re-encrypted yet, so the vault is as it was.
  Future<void> abandon() async {
    _checkOpen();
    if (_committed) throw StateError('This rotation has to be finished');
    await _store.deleteJournal();
    dispose();
  }

  /// Forgets the keys without touching the journal: when the vault locks
  /// before it is known whether the bucket took [vaultJson]. [pending] finds
  /// the rotation again.
  void dispose() {
    if (_closed) return;
    _closed = true;
    _oldKey.dispose();
    _newKey.dispose();
  }

  void _checkOpen() {
    if (_closed) throw StateError('This rotation is over');
  }

  static Uint8List _journalAad(TeamVaultHeader header) => VaultCrypto.utf8Bytes(
    '$journalLabel|${header.vaultId}|${header.current.vkId}',
  );

  static Uint8List _sealJournal(
    VaultCrypto crypto,
    TeamVaultHeader header,
    SecureKey vaultKey,
    SecureKey newKey,
    Uint8List vaultJson, {
    required bool committed,
  }) {
    final plaintext = Uint8List(_jsonOffset + vaultJson.length)
      ..[0] = committed ? 1 : 0
      ..setAll(_jsonOffset, vaultJson);
    newKey.runUnlockedSync((b) => plaintext.setAll(1, b));
    final nonce = crypto.randomBytes(VaultCrypto.nonceBytes);
    final sealed = crypto.aeadEncrypt(
      message: plaintext,
      additionalData: _journalAad(header),
      nonce: nonce,
      key: vaultKey,
    );
    plaintext.fillRange(0, plaintext.length, 0);
    return Uint8List.fromList([...nonce, ...sealed]);
  }

  @override
  String toString() => 'TeamRotation(to version ${next.current.version})';
}

/// An earlier rotation on this device isn't finished: see
/// [TeamRotation.pending].
class RotationPending implements Exception {
  const RotationPending();

  @override
  String toString() => 'RotationPending';
}

/// Whoever rotates the key knows the new one, so nobody can remove
/// themselves: another owner has to.
class CannotRemoveYourself implements Exception {
  const CannotRemoveYourself();

  @override
  String toString() => 'CannotRemoveYourself';
}
