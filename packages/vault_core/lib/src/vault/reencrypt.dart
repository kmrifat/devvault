import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../crypto/vault_crypto.dart';
import '../format/envelope.dart';
import '../keys/vault_keys.dart';
import '../model/records.dart';
import '../store/vault_store.dart';
import '../sync/sync_state.dart';
import 'vault.dart';

/// The id the blob [oldId] gets under [newKey] (SPEC §9). Derived, not
/// random, so a resumed rotation finds the blobs it already wrote.
String blobIdAfterRotation(
  VaultCrypto crypto,
  SecureKey newKey,
  String oldId,
) => VaultKeys.uuidFromBytes(
  crypto.keyedHash(
    key: newKey,
    message: VaultCrypto.utf8Bytes('devvault/v1/rotated-blob|$oldId'),
  ),
);

/// The ids of every blob [record] uses: an item's files, those of the
/// versions its conflict keeps, and an app's icon.
Set<String> blobIdsOf(SyncedRecord record) {
  final ids = <String>{};
  _mapBlobIds(record.toJson(), (id) {
    ids.add(id);
    return id;
  });
  return ids;
}

/// [record] with every blob id in it (see [blobIdsOf]) replaced by what
/// [newId] gives for it.
T withBlobIds<T extends SyncedRecord>(
  T record,
  String Function(String id) newId,
) {
  if (blobIdsOf(record).isEmpty) return record;
  final json = _mapBlobIds(record.toJson(), newId);
  return switch (record) {
    Item() => Item.fromJson(json) as T,
    AppRecord() => AppRecord.fromJson(json) as T,
    _ => record,
  };
}

/// Works on JSON, so that anything else a conflict holds stays as it is.
Map<String, Object?> _mapBlobIds(
  Map<String, Object?> json,
  String Function(String id) newId,
) {
  Object? attachment(Object? a) => switch (a) {
    {'blob_id': final String id} => {
      ...a as Map<String, Object?>,
      'blob_id': newId(id),
    },
    _ => a,
  };
  return {
    ...json,
    if (json['icon_blob_id'] case final String id) 'icon_blob_id': newId(id),
    if (json['attachments'] case final List<Object?> files)
      'attachments': [for (final a in files) attachment(a)],
    if (json['conflict'] case final Map<String, Object?> conflict)
      'conflict': {
        ...conflict,
        if (conflict['versions'] case final List<Object?> versions)
          'versions': [
            for (final v in versions)
              v is Map<String, Object?> ? _mapBlobIds(v, newId) : v,
          ],
      },
  };
}

/// Moves every object in [store] from [oldKey] to [newKey], for a rotation
/// of a personal (SPEC §9) or a team vault (SPEC §11.10). Safe to run again
/// after a crash. Returns the old blobs, to delete once `vault.json` has
/// the new key.
Future<List<String>> reencryptStore(
  VaultCrypto crypto,
  VaultStore store, {
  required String vaultId,
  required SecureKey oldKey,
  required SecureKey newKey,
}) async {
  ObjectSlot slotOf(ObjectType type, String id) =>
      ObjectSlot(vaultId: vaultId, objectId: id, type: type);

  // Opens an object with the old key, or reports that it's already been
  // moved to the new one, or that neither key opens it (left alone and
  // quarantined later).
  (Uint8List, bool)? openEither(ObjectSlot slot, Uint8List envelope) {
    for (final (key, isOld) in [(oldKey, true), (newKey, false)]) {
      try {
        return (
          Envelope.open(crypto, slot: slot, key: key, envelope: envelope),
          isOld,
        );
      } on DecryptionFailed {
        continue;
      }
    }
    return null;
  }

  final newBlobId = await _newBlobIds(crypto, store, oldKey, newKey);

  // 1. Blobs: re-encrypt each old blob under its derived new id.
  final retiredBlobs = <String>[];
  for (final id in await store.list(ObjectType.blob)) {
    final envelope = (await store.read(ObjectType.blob, id))!;
    final opened = openEither(slotOf(ObjectType.blob, id), envelope);
    if (opened == null || !opened.$2) continue; // corrupt, or already new
    final newId = blobIdAfterRotation(crypto, newKey, id);
    if (await store.read(ObjectType.blob, newId) == null) {
      await store.write(
        ObjectType.blob,
        newId,
        Envelope.seal(
          crypto,
          slot: slotOf(ObjectType.blob, newId),
          key: newKey,
          plaintext: opened.$1,
        ),
      );
    }
    retiredBlobs.add(id);
  }

  // 2. Records: re-encrypt in place, pointing at the new blob ids.
  for (final type in Vault.recordTypes) {
    for (final id in await store.list(type)) {
      final slot = slotOf(type, id);
      final envelope = (await store.read(type, id))!;
      final opened = openEither(slot, envelope);
      if (opened == null || !opened.$2) continue;
      final plaintext = _withRotatedBlobs(type, opened.$1, newBlobId);
      await store.write(
        type,
        id,
        Envelope.seal(crypto, slot: slot, key: newKey, plaintext: plaintext),
      );
    }
  }
  return retiredBlobs;
}

/// The id each blob a record names has under [newKey].
///
/// Up to 1.3.1 a rotation moved the files of a conflict's versions, and an
/// app's icon, but left the old id in the record. The blob is then under
/// the id that rotation, to [oldKey], gave it: such a reference is put
/// right here. Call it while [store] still has the old blobs.
Future<String Function(String id)> _newBlobIds(
  VaultCrypto crypto,
  VaultStore store,
  SecureKey oldKey,
  SecureKey newKey,
) async {
  final blobs = {...await store.list(ObjectType.blob)};
  return (id) {
    var current = id;
    if (!blobs.contains(id)) {
      final moved = blobIdAfterRotation(crypto, oldKey, id);
      if (blobs.contains(moved)) current = moved;
    }
    return blobIdAfterRotation(crypto, newKey, current);
  };
}

/// A record's plaintext with its blob ids replaced by [newBlobId]'s.
Uint8List _withRotatedBlobs(
  ObjectType type,
  Uint8List plaintext,
  String Function(String id) newBlobId,
) {
  final json = jsonDecode(utf8.decode(plaintext));
  final record = switch (type) {
    ObjectType.item => Item.fromJson(json),
    ObjectType.app => AppRecord.fromJson(json),
    _ => null,
  };
  if (record == null || blobIdsOf(record).isEmpty) return plaintext;
  return Uint8List.fromList(encodeRecord(withBlobIds(record, newBlobId)));
}

/// Moves the merge bases of [store] to [newKey] too, so that a three-way
/// merge still works after a team vault's key changed (SPEC §11.10). Run
/// before [reencryptStore]: a record that equals its base gets the same new
/// bytes as its base, and so still counts as unchanged.
Future<void> reencryptBases(
  VaultCrypto crypto,
  VaultStore store, {
  required String vaultId,
  required SecureKey oldKey,
  required SecureKey newKey,
}) async {
  final bases = SyncStateStore(store);
  final newBlobId = await _newBlobIds(crypto, store, oldKey, newKey);
  for (final key in await bases.baseKeys()) {
    final slot = recordSlotOf(key);
    if (slot == null) continue;
    final (type, id) = slot;
    final base = (await bases.base(key))!;
    final place = ObjectSlot(vaultId: vaultId, objectId: id, type: type);
    final Uint8List plaintext;
    try {
      plaintext = Envelope.open(
        crypto,
        slot: place,
        key: oldKey,
        envelope: base,
      );
    } on DecryptionFailed {
      continue; // moved before a crash, or never readable
    }
    final moved = Envelope.seal(
      crypto,
      slot: place,
      key: newKey,
      plaintext: _withRotatedBlobs(type, plaintext, newBlobId),
    );
    final local = await store.read(type, id);
    await bases.putBase(key, moved);
    if (local != null && sameBytes(local, base)) {
      await store.write(type, id, moved);
    }
  }
}

/// `items/<id>.enc` to (item, id), for records only; null for anything else.
(ObjectType, String)? recordSlotOf(String key) {
  final parts = key.split('/');
  if (parts.length != 2 || !parts[1].endsWith('.enc')) return null;
  final id = parts[1].substring(0, parts[1].length - 4);
  if (!isCanonicalUuid(id)) return null;
  for (final type in OpenVault.recordTypes) {
    if (type.folder == parts[0]) return (type, id);
  }
  return null;
}

bool sameBytes(List<int>? a, List<int>? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
