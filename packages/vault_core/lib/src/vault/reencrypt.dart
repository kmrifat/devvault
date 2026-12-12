import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../crypto/vault_crypto.dart';
import '../format/envelope.dart';
import '../keys/vault_keys.dart';
import '../model/records.dart';
import '../store/vault_store.dart';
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

  // 2. Records: re-encrypt in place; items point at the new blob ids.
  for (final type in Vault.recordTypes) {
    for (final id in await store.list(type)) {
      final slot = slotOf(type, id);
      final envelope = (await store.read(type, id))!;
      final opened = openEither(slot, envelope);
      if (opened == null || !opened.$2) continue;
      var plaintext = opened.$1;
      if (type == ObjectType.item) {
        final item = Item.fromJson(jsonDecode(utf8.decode(plaintext)));
        final moved = item.copyWith(
          attachments: [
            for (final a in item.attachments)
              Attachment(
                blobId: blobIdAfterRotation(crypto, newKey, a.blobId),
                filename: a.filename,
                mime: a.mime,
                size: a.size,
                sha256: a.sha256,
                unknownFields: a.unknownFields,
              ),
          ],
        );
        plaintext = Uint8List.fromList(encodeRecord(moved));
      }
      await store.write(
        type,
        id,
        Envelope.seal(crypto, slot: slot, key: newKey, plaintext: plaintext),
      );
    }
  }
  return retiredBlobs;
}
