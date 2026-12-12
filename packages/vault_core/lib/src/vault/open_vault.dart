part of 'vault.dart';

/// An unlocked vault, personal ([Vault]) or team ([TeamVault]): reads and
/// writes encrypted records and files, which are the same in both.
///
/// Holds the vault key until [lock]. Every write is stamped with this
/// device's id and a hybrid-logical-clock `rev`.
sealed class OpenVault {
  OpenVault({
    required this._crypto,
    required this.store,
    required SecureKey this._vaultKey,
    required this.deviceId,
    required this._now,
  }) : _clock = Hlc.zero(deviceId);

  final VaultCrypto _crypto;
  final VaultStore store;
  final String deviceId;
  final DateTime Function() _now;
  SecureKey? _vaultKey;
  Hlc _clock;

  /// Largest attachment v1 accepts: blobs are sealed in one AEAD call.
  static const int maxAttachmentBytes = 25 * 1024 * 1024;

  String get vaultId;
  bool get isLocked => _vaultKey == null;

  /// Runs [use] with the raw vault key, for a device-bound unlock to store
  /// in the platform's biometric-protected key store (SPEC §9.1). [use]
  /// must not keep or log the bytes: they're only valid during the call.
  T withVaultKeyBytes<T>(T Function(Uint8List bytes) use) =>
      _key.runUnlockedSync(use);

  /// Wipes the vault key. The vault can't be used afterwards.
  void lock() {
    _vaultKey?.dispose();
    _vaultKey = null;
  }

  /// The id a rotation to this vault's key gave the blob [oldId] (SPEC §9),
  /// for a device catching up on a rotation done elsewhere.
  String rotatedBlobId(String oldId) =>
      blobIdAfterRotation(_crypto, _key, oldId);

  /// The id the blob [id] is under here. That is [id], except in a record
  /// that a rotation up to 1.3.1 left with the old id of a file it moved
  /// (SPEC §9): then it is the id that rotation gave the file.
  Future<String> currentBlobId(String id) async {
    if (await store.has(ObjectType.blob, id)) return id;
    final moved = rotatedBlobId(id);
    return await store.has(ObjectType.blob, moved) ? moved : id;
  }

  /// Every type of JSON record, in the order they're loaded and rotated.
  static const List<ObjectType> recordTypes = [
    ObjectType.item,
    ObjectType.app,
    ObjectType.organization,
    ObjectType.tombstone,
  ];

  /// A new random object id.
  String newId() => VaultKeys.uuidV4(_crypto);

  /// A new item, stamped but not yet saved; pass it to [putItem].
  Item newItem({
    required ItemType type,
    required String title,
    Map<String, ItemField> fields = const {},
  }) {
    final now = _now();
    return Item(
      id: newId(),
      typeName: type.wireName,
      title: title,
      fields: fields,
      createdAt: now,
      updatedAt: now,
      rev: _clock,
      deviceId: deviceId,
    );
  }

  /// A new item that isn't a credential but the client's own (SPEC §11.3),
  /// stamped but not yet saved. [extraFields] go at the record's top level.
  Item newTeamItem({
    required String typeName,
    required String title,
    required Map<String, Object?> extraFields,
  }) {
    final now = _now();
    return Item(
      id: newId(),
      typeName: typeName,
      title: title,
      createdAt: now,
      updatedAt: now,
      rev: _clock,
      deviceId: deviceId,
      unknownFields: extraFields,
    );
  }

  /// A new app, stamped but not yet saved; pass it to [putApp].
  AppRecord newApp({
    required String name,
    String? organization,
    String? kindName,
    String? colorName,
    List<String> bundleIds = const [],
    List<String> packageNames = const [],
    List<AppIdentifier> identifiers = const [],
    String? notes,
  }) {
    final now = _now();
    return AppRecord(
      id: newId(),
      name: name,
      organization: organization,
      kindName: kindName,
      colorName: colorName,
      bundleIds: bundleIds,
      packageNames: packageNames,
      identifiers: identifiers,
      notes: notes,
      createdAt: now,
      updatedAt: now,
      rev: _clock,
      deviceId: deviceId,
    );
  }

  /// A new organization, stamped but not yet saved; pass it to
  /// [putOrganization].
  OrganizationRecord newOrganization({required String name, String? notes}) {
    final now = _now();
    return OrganizationRecord(
      id: newId(),
      name: name,
      notes: notes,
      createdAt: now,
      updatedAt: now,
      rev: _clock,
      deviceId: deviceId,
    );
  }

  /// Saves [item], stamping a new `rev`, this device and the update time.
  Future<Item> putItem(Item item) async {
    if (item.isReadOnly) {
      throw StateError('Item ${item.id} has a newer schema and is read-only');
    }
    final now = _now();
    final stamped = item.copyWith(
      rev: _tick(now),
      deviceId: deviceId,
      updatedAt: now,
    );
    await _writeRecord(stamped);
    return stamped;
  }

  /// Saves [app], stamping a new `rev` and this device.
  Future<AppRecord> putApp(AppRecord app) async {
    final now = _now();
    final stamped = app.copyWith(
      updatedAt: now,
      rev: _tick(now),
      deviceId: deviceId,
    );
    await _writeRecord(stamped);
    return stamped;
  }

  /// Saves [organization], stamping a new `rev`, this device and the update
  /// time.
  Future<OrganizationRecord> putOrganization(
    OrganizationRecord organization,
  ) async {
    if (organization.isReadOnly) {
      throw StateError(
        'Organization ${organization.id} has a newer schema and is read-only',
      );
    }
    final now = _now();
    final stamped = organization.copyWith(
      updatedAt: now,
      rev: _tick(now),
      deviceId: deviceId,
    );
    await _writeRecord(stamped);
    return stamped;
  }

  /// Deletes a record: writes its tombstone, then removes the record file.
  /// Its blobs stay until garbage collection (P2).
  Future<Tombstone> delete(String id, TombstoneKind kind) async {
    final now = _now();
    final tombstone = Tombstone(
      id: id,
      kind: kind,
      deletedAt: now,
      rev: _tick(now),
      deviceId: deviceId,
    );
    await _writeRecord(tombstone);
    await store.delete(kind.recordType, id);
    return tombstone;
  }

  /// Encrypts [bytes] as a new blob and returns the attachment entry to put
  /// on an item.
  Future<Attachment> addAttachment(
    Uint8List bytes, {
    required String filename,
    String mime = 'application/octet-stream',
  }) async {
    if (bytes.length > maxAttachmentBytes) {
      throw AttachmentTooLarge(bytes.length);
    }
    return Attachment(
      blobId: await addBlob(bytes),
      filename: filename,
      mime: mime,
      size: bytes.length,
      sha256: _hex(VaultCrypto.sha256(bytes)),
    );
  }

  /// Stores [bytes] as a new blob and returns its id.
  Future<String> addBlob(Uint8List bytes) async {
    final blobId = newId();
    final envelope = Envelope.seal(
      _crypto,
      slot: _slot(ObjectType.blob, blobId),
      key: _key,
      plaintext: bytes,
    );
    await store.write(ObjectType.blob, blobId, envelope);
    return blobId;
  }

  /// The bytes of the blob [id], or null if it is missing or unreadable.
  Future<Uint8List?> readBlob(String id) async {
    final current = await currentBlobId(id);
    final envelope = await store.read(ObjectType.blob, current);
    if (envelope == null) return null;
    try {
      return Envelope.open(
        _crypto,
        slot: _slot(ObjectType.blob, current),
        key: _key,
        envelope: envelope,
      );
    } on DecryptionFailed {
      return null;
    }
  }

  /// The original file bytes of [attachment], checked against its sha256.
  /// Throws [AttachmentCorrupt] if the blob is missing, unreadable or
  /// doesn't match.
  Future<Uint8List> readAttachment(Attachment attachment) async {
    final bytes = await readBlob(attachment.blobId);
    if (bytes == null ||
        bytes.length != attachment.size ||
        _hex(VaultCrypto.sha256(bytes)) != attachment.sha256) {
      throw AttachmentCorrupt(attachment.blobId);
    }
    return bytes;
  }

  /// Decrypts every item, app, organization and tombstone. Objects that
  /// fail to open or parse are listed in [VaultContents.quarantined]
  /// instead of failing the whole load (SPEC §5). Also moves this device's
  /// clock past every `rev` it saw.
  Future<VaultContents> loadAll() async {
    final items = <String, Item>{};
    final apps = <String, AppRecord>{};
    final organizations = <String, OrganizationRecord>{};
    final tombstones = <String, Tombstone>{};
    final quarantined = <ObjectSlot>[];

    for (final type in recordTypes) {
      for (final id in await store.list(type)) {
        final slot = _slot(type, id);
        final record = await _readRecord(slot);
        if (record == null) {
          quarantined.add(slot);
          continue;
        }
        _clock = _clock.receive(record.rev, _now());
        switch (record) {
          case final Item item:
            items[id] = item;
          case final AppRecord app:
            apps[id] = app;
          case final OrganizationRecord organization:
            organizations[id] = organization;
          case final Tombstone tombstone:
            tombstones[id] = tombstone;
        }
      }
    }
    return VaultContents(
      items: items,
      apps: apps,
      organizations: organizations,
      tombstones: tombstones,
      quarantined: quarantined,
    );
  }

  /// Opens [envelope] as the record at [type]/[id] (sync: a pulled object
  /// or a merge base). Returns null when it doesn't decrypt or doesn't
  /// belong in that slot, the same test [loadAll] uses for quarantine.
  SyncedRecord? openRecord(ObjectType type, String id, Uint8List envelope) {
    final slot = _slot(type, id);
    try {
      final record = decodeRecord(
        type,
        Envelope.open(_crypto, slot: slot, key: _key, envelope: envelope),
      );
      return record.id == id ? record : null;
    } on DecryptionFailed {
      return null;
    } on VaultFormatException {
      return null;
    }
  }

  /// Seals [bytes] with the vault's key for a file that stays on this
  /// device (SPEC §3), such as a list the app keeps beside the vault.
  /// [purpose] names the file: what was sealed for one doesn't open as
  /// another. After the key is rotated it no longer opens.
  Uint8List sealLocal(String purpose, List<int> bytes) {
    final nonce = _crypto.randomBytes(VaultCrypto.nonceBytes);
    return Uint8List.fromList([
      ...nonce,
      ..._crypto.aeadEncrypt(
        message: Uint8List.fromList(bytes),
        additionalData: _localData(purpose),
        nonce: nonce,
        key: _key,
      ),
    ]);
  }

  /// Opens what [sealLocal] sealed. Throws [DecryptionFailed].
  Uint8List openLocal(String purpose, Uint8List sealed) {
    if (sealed.length < VaultCrypto.nonceBytes) throw const DecryptionFailed();
    return _crypto.aeadDecrypt(
      cipherText: Uint8List.sublistView(sealed, VaultCrypto.nonceBytes),
      additionalData: _localData(purpose),
      nonce: Uint8List.sublistView(sealed, 0, VaultCrypto.nonceBytes),
      key: _key,
    );
  }

  Uint8List _localData(String purpose) =>
      VaultCrypto.utf8Bytes('devvault/v1/local|$purpose|$vaultId');

  /// Moves this device's clock past a record another device wrote, so
  /// local edits after a sync order after it.
  void observe(Hlc rev) => _clock = _clock.receive(rev, _now());

  /// Reads one item, or `null` if it doesn't exist. Throws if it exists
  /// but can't be opened.
  Future<Item?> readItem(String id) async {
    final slot = _slot(ObjectType.item, id);
    if (await store.read(ObjectType.item, id) == null) return null;
    final record = await _readRecord(slot);
    if (record is! Item) throw const DecryptionFailed();
    return record;
  }

  Future<SyncedRecord?> _readRecord(ObjectSlot slot) async {
    final envelope = await store.read(slot.type, slot.objectId);
    if (envelope == null) return null;
    try {
      final plaintext = Envelope.open(
        _crypto,
        slot: slot,
        key: _key,
        envelope: envelope,
      );
      final record = decodeRecord(slot.type, plaintext);
      // A record whose own id disagrees with its file name was moved.
      return record.id == slot.objectId ? record : null;
    } on DecryptionFailed {
      return null;
    } on VaultFormatException {
      return null;
    }
  }

  Future<void> _writeRecord(SyncedRecord record) => store.write(
    record.objectType,
    record.id,
    Envelope.seal(
      _crypto,
      slot: _slot(record.objectType, record.id),
      key: _key,
      plaintext: Uint8List.fromList(encodeRecord(record)),
    ),
  );

  Hlc _tick(DateTime now) => _clock = _clock.tick(now);

  ObjectSlot _slot(ObjectType type, String id) =>
      ObjectSlot(vaultId: vaultId, objectId: id, type: type);

  SecureKey get _key => _vaultKey ?? (throw StateError('The vault is locked'));

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// Everything decrypted from a vault, plus what couldn't be.
class VaultContents {
  VaultContents({
    required this.items,
    required this.apps,
    this.organizations = const {},
    required this.tombstones,
    required this.quarantined,
  });

  final Map<String, Item> items;
  final Map<String, AppRecord> apps;
  final Map<String, OrganizationRecord> organizations;
  final Map<String, Tombstone> tombstones;

  /// Objects that failed to decrypt or parse. Shown to the user, never
  /// silently dropped or overwritten.
  final List<ObjectSlot> quarantined;
}

/// The file is over [OpenVault.maxAttachmentBytes].
class AttachmentTooLarge implements Exception {
  const AttachmentTooLarge(this.bytes);

  final int bytes;

  @override
  String toString() => 'AttachmentTooLarge($bytes bytes)';
}

/// A blob is missing, can't be decrypted, or doesn't match its sha256.
class AttachmentCorrupt implements Exception {
  const AttachmentCorrupt(this.blobId);

  final String blobId;

  @override
  String toString() => 'AttachmentCorrupt($blobId)';
}
