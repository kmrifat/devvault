import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sodium/sodium_sumo.dart';

import '../crypto/vault_crypto.dart';
import '../format/envelope.dart';
import '../format/format_error.dart';
import '../format/vault_header.dart';
import '../keys/recovery_key.dart';
import '../keys/vault_keys.dart';
import '../model/app_identity.dart';
import '../model/item_type.dart';
import '../model/records.dart';
import '../store/vault_store.dart';
import '../sync/hlc.dart';

import '../team/identity_keys.dart';
import '../team/member_list.dart';
import '../team/team_rotation.dart';
import '../team/team_vault_header.dart';
import 'reencrypt.dart';

part 'open_vault.dart';
part 'team_vault.dart';

/// An unlocked personal vault (SPEC §4): opened with the master password or
/// the recovery key.
class Vault extends OpenVault {
  Vault._({
    required super.crypto,
    required super.store,
    required this._header,
    required super.vaultKey,
    required super.deviceId,
    required super.now,
  });

  VaultHeader _header;

  /// See [OpenVault.maxAttachmentBytes].
  static const int maxAttachmentBytes = OpenVault.maxAttachmentBytes;

  /// See [OpenVault.recordTypes].
  static const List<ObjectType> recordTypes = OpenVault.recordTypes;

  VaultHeader get header => _header;

  @override
  String get vaultId => _header.vaultId;

  /// Creates a vault in [store] and returns it unlocked, together with the
  /// recovery key to show the user once. [vaultId] lets the caller choose
  /// the id up front (it names the vault's folder); it's random otherwise.
  static Future<(Vault, RecoveryKey)> create({
    required VaultCrypto crypto,
    required VaultStore store,
    required String password,
    required String deviceId,
    required DateTime Function() now,
    String? vaultId,
    int opsLimit = 3,
    int memLimit = 64 * 1024 * 1024,
  }) async {
    if (store.exists) throw StateError('A vault already exists here');
    final created = await VaultKeys.create(
      crypto,
      password: password,
      now: now(),
      vaultId: vaultId,
      opsLimit: opsLimit,
      memLimit: memLimit,
    );
    await store.open();
    await store.writeHeader(created.header);
    final vault = Vault._(
      crypto: crypto,
      store: store,
      header: created.header,
      vaultKey: created.vaultKey,
      deviceId: deviceId,
      now: now,
    );
    return (vault, created.recoveryKey);
  }

  /// Opens the vault in [store] with the master password. Throws
  /// [WrongPassword] or [VaultKeyMismatch].
  static Future<Vault> unlock({
    required VaultCrypto crypto,
    required VaultStore store,
    required String password,
    required String deviceId,
    required DateTime Function() now,
  }) async {
    await store.open();
    final header = await store.readHeader();
    final vk = await VaultKeys.unlockWithPassword(crypto, header, password);
    final vault = Vault._(
      crypto: crypto,
      store: store,
      header: header,
      vaultKey: vk,
      deviceId: deviceId,
      now: now,
    );
    await vault._resumeRotation(password);
    return vault;
  }

  /// Opens the vault with the recovery key. Follow with [changePassword]
  /// to set a new password.
  static Future<Vault> unlockWithRecovery({
    required VaultCrypto crypto,
    required VaultStore store,
    required RecoveryKey recoveryKey,
    required String deviceId,
    required DateTime Function() now,
  }) async {
    await store.open();
    final header = await store.readHeader();
    final vk = VaultKeys.unlockWithRecovery(crypto, header, recoveryKey);
    return Vault._(
      crypto: crypto,
      store: store,
      header: header,
      vaultKey: vk,
      deviceId: deviceId,
      now: now,
    );
  }

  /// Opens the vault with its raw vault key, as kept by a device-bound
  /// unlock (SPEC §9.1): Face ID, Touch ID or a fingerprint. Takes ownership
  /// of [vaultKey] and disposes of it when it doesn't match the vault's
  /// `vk_id`, throwing [VaultKeyMismatch] (the key was rotated since).
  ///
  /// An interrupted rotation is left for the next password unlock: finishing
  /// it needs the password.
  static Future<Vault> unlockWithKey({
    required VaultCrypto crypto,
    required VaultStore store,
    required SecureKey vaultKey,
    required String deviceId,
    required DateTime Function() now,
  }) async {
    final VaultHeader header;
    try {
      await store.open();
      header = await store.readHeader();
    } catch (_) {
      vaultKey.dispose();
      rethrow;
    }
    if (VaultKeys.vkId(crypto, vaultKey) != header.vkId) {
      vaultKey.dispose();
      throw const VaultKeyMismatch();
    }
    return Vault._(
      crypto: crypto,
      store: store,
      header: header,
      vaultKey: vaultKey,
      deviceId: deviceId,
      now: now,
    );
  }

  /// Rewraps the vault key under [newPassword]. Writes `vault.json` and
  /// nothing else.
  Future<void> changePassword(String newPassword) async {
    final updated = await VaultKeys.changePassword(
      _crypto,
      _header,
      _key,
      newPassword,
    );
    await store.writeHeader(updated);
    _header = updated;
  }

  /// Set when unlocking finished a rotation that was interrupted: the new
  /// recovery key, which the user has not seen yet.
  RecoveryKey? get pendingRecoveryKey => _pendingRecoveryKey;
  RecoveryKey? _pendingRecoveryKey;

  /// Hands over [pendingRecoveryKey] once: the caller shows it and disposes
  /// it, and it is gone from here.
  RecoveryKey? takePendingRecoveryKey() {
    final key = _pendingRecoveryKey;
    _pendingRecoveryKey = null;
    return key;
  }

  /// Replaces the vault key after a suspected compromise (SPEC §9).
  ///
  /// Every item, app, organization and tombstone is re-encrypted in place
  /// and every blob under a new id; `vault.json` is written last, with a
  /// new recovery key, which is returned for the user to save. Old blobs
  /// are then removed.
  ///
  /// The new key is kept in a device-local journal sealed with the old key
  /// until `vault.json` is replaced, so a crash at any point either leaves a
  /// vault that opens with the old key or is finished on the next unlock.
  Future<RecoveryKey> rotateVaultKey(String password) async {
    // Prove the password before touching anything.
    (await VaultKeys.unlockWithPassword(_crypto, _header, password)).dispose();
    final newKey = _crypto.randomKey();
    final newRecoveryKey = RecoveryKey.generate(_crypto);
    await store.writeJournal(_sealJournal(newKey, newRecoveryKey));
    await _finishRotation(password, newKey, newRecoveryKey);
    return newRecoveryKey;
  }

  /// Replaces the recovery key (for example when the old one was lost).
  /// Writes `vault.json` only.
  Future<RecoveryKey> replaceRecoveryKey() async {
    final recoveryKey = RecoveryKey.generate(_crypto);
    final updated = VaultKeys.rewrapRecovery(
      _crypto,
      _header,
      _key,
      recoveryKey,
    );
    await store.writeHeader(updated);
    _header = updated;
    return recoveryKey;
  }

  static const String _journalInfo = 'devvault/v1/rotation-journal';

  Uint8List _journalAad() =>
      VaultCrypto.utf8Bytes('$_journalInfo|$vaultId|${_header.vkId}');

  Uint8List _sealJournal(SecureKey newKey, RecoveryKey newRecoveryKey) {
    final plaintext = Uint8List(64);
    newKey.runUnlockedSync((b) => plaintext.setAll(0, b));
    newRecoveryKey.key.runUnlockedSync((b) => plaintext.setAll(32, b));
    final nonce = _crypto.randomBytes(VaultCrypto.nonceBytes);
    final sealed = _crypto.aeadEncrypt(
      message: plaintext,
      additionalData: _journalAad(),
      nonce: nonce,
      key: _key,
    );
    plaintext.fillRange(0, 64, 0);
    return Uint8List.fromList([...nonce, ...sealed]);
  }

  Future<void> _resumeRotation(String password) async {
    final journal = await store.readJournal();
    if (journal == null) return;
    final Uint8List plaintext;
    try {
      plaintext = _crypto.aeadDecrypt(
        cipherText: Uint8List.sublistView(journal, VaultCrypto.nonceBytes),
        additionalData: _journalAad(),
        nonce: Uint8List.sublistView(journal, 0, VaultCrypto.nonceBytes),
        key: _key,
      );
    } on DecryptionFailed {
      // Sealed with a key this header no longer uses: the rotation already
      // replaced vault.json and only the clean-up was interrupted.
      await store.deleteJournal();
      return;
    }
    final newKey = _crypto.keyFromBytes(
      Uint8List.sublistView(plaintext, 0, 32),
    );
    final newRecoveryKey = RecoveryKey.fromKey(
      _crypto.keyFromBytes(Uint8List.sublistView(plaintext, 32, 64)),
    );
    plaintext.fillRange(0, plaintext.length, 0);
    await _finishRotation(password, newKey, newRecoveryKey);
    _pendingRecoveryKey = newRecoveryKey;
  }

  Future<void> _finishRotation(
    String password,
    SecureKey newKey,
    RecoveryKey newRecoveryKey,
  ) async {
    final oldKey = _key;

    // 1 and 2. Blobs under new ids, then records in place.
    final retiredBlobs = await reencryptStore(
      _crypto,
      store,
      vaultId: vaultId,
      oldKey: oldKey,
      newKey: newKey,
    );

    // 3. vault.json last: from here on only the new key opens the vault.
    final updated = await VaultKeys.rewrapAll(
      _crypto,
      _header,
      newKey,
      password: password,
      recoveryKey: newRecoveryKey,
    );
    await store.writeHeader(updated);
    _header = updated;
    _vaultKey = newKey;
    oldKey.dispose();

    // 4. Clean up.
    await store.deleteJournal();
    for (final id in retiredBlobs) {
      await store.delete(ObjectType.blob, id);
    }
  }

  /// Takes `vault.json` as another device wrote it (a password change
  /// there). Only the key wraps and KDF settings may differ: the vault id
  /// and the vault key fingerprint must match, or it throws
  /// [VaultKeyMismatch] and nothing is written.
  Future<void> adoptHeader(VaultHeader remote) async {
    if (remote.vaultId != vaultId || remote.vkId != _header.vkId) {
      throw const VaultKeyMismatch();
    }
    await store.writeHeader(remote);
    _header = remote;
  }
}
