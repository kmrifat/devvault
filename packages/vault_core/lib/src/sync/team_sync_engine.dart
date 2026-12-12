part of 'sync_engine.dart';

/// Sync of a team vault (SPEC §11.9, §11.10), and the only way to change
/// its members: a change counts once the bucket has it, and not before.
///
/// Beyond what [RecordSyncEngine] does:
/// - the bucket's `vault.json` is checked against this device's pin before
///   anything else is read ([MemberListRejected]);
/// - a new key under a valid list is taken without asking;
/// - a rotation whose device disappeared is finished from this device's own
///   copies;
/// - a record the bucket has under a key this device doesn't accept is left
///   alone, and doesn't stop the rest.
class TeamSyncEngine extends RecordSyncEngine {
  TeamSyncEngine({
    required this.vault,
    required super.backend,
    required this.capabilities,
    super.stateStore,
    super.maxAttempts,
    super.rootPrefix,
    super.now,
  }) : super(vault: vault);

  @override
  final TeamVault vault;

  /// What the storage enforces. Without conditional writes two owners could
  /// undo each other's changes, so `vault.json` is then never written.
  final StorageCapabilities capabilities;

  /// Whether a team vault can live on storage with these [capabilities].
  static bool canHost(StorageCapabilities capabilities) =>
      capabilities.conditionalCreate && capabilities.conditionalUpdate;

  static const _header = VaultHeader.fileName;

  @override
  bool get _leavesUnreadable => true;

  @override
  bool get _mayPush => vault.canEdit;

  // -------------------------------------------------------------- members

  /// Adds the sender of [request]. [confirmedFingerprint] is the one the
  /// owner compared with that person; it must be the request's.
  Future<void> addMember(
    JoinRequest request, {
    required String confirmedFingerprint,
    required TeamRole role,
  }) {
    if (confirmedFingerprint != request.keys.fingerprint) {
      throw const FingerprintNotConfirmed();
    }
    return _change(
      (crypto, header, key) => TeamMembership.addMember(
        crypto,
        header,
        owner: vault.identity,
        vaultKey: key,
        request: request,
        role: role,
        now: _now(),
      ),
    );
  }

  Future<void> changeRole(String memberId, TeamRole role) => _change(
    (crypto, header, key) => TeamMembership.changeRole(
      crypto,
      header,
      owner: vault.identity,
      vaultKey: key,
      memberId: memberId,
      role: role,
      now: _now(),
    ),
  );

  Future<void> rename(String vaultName) => _change(
    (crypto, header, key) => TeamMembership.rename(
      crypto,
      header,
      owner: vault.identity,
      vaultKey: key,
      vaultName: vaultName,
      now: _now(),
    ),
  );

  /// Seals the key again for everyone, for a member whose copy is damaged.
  Future<void> sealAgain() => _change(
    (crypto, header, key) => TeamMembership.sealAgain(
      crypto,
      header,
      owner: vault.identity,
      vaultKey: key,
      now: _now(),
    ),
  );

  /// Writes the next `vault.json`. When another owner was first, their list
  /// is read and the same change applied to it.
  Future<void> _change(
    TeamVaultHeader Function(VaultCrypto, TeamVaultHeader, SecureKey) change,
  ) async {
    _requireConditions();
    for (var attempt = 1; ; attempt++) {
      await sync();
      final next = vault.prepare(change);
      final state = await stateStore.load();
      final String etag;
      try {
        etag = await _putHeader(
          state,
          VaultCrypto.utf8Bytes(next.toJsonString()),
        );
      } on PreconditionFailed {
        if (attempt >= maxAttempts) rethrow;
        continue;
      }
      await vault.accept(next);
      await vault.replaceHeader(next);
      await _saveHeader(state, etag);
      return;
    }
  }

  /// Removes members and replaces the vault's key, so that nothing written
  /// from now on opens with what they have. They may still hold copies of
  /// everything that was in the vault.
  ///
  /// When it returns, the bucket has the new list. [RemovalUnconfirmed] means
  /// that isn't known yet; the next sync finds out and carries on.
  Future<void> removeMembers(Set<String> memberIds) => _rotate(memberIds);

  /// Replaces the vault's key for the same members.
  Future<void> rotateKey() => _rotate(const {});

  Future<void> _rotate(Set<String> remove) async {
    _requireConditions();
    for (var attempt = 1; ; attempt++) {
      await sync();
      final state = await stateStore.load();
      final rotation = await vault.beginRotation(remove);
      final String etag;
      try {
        etag = await _putHeader(state, rotation.vaultJson);
      } on PreconditionFailed {
        // Another owner was first, or our own write arrived and its answer
        // didn't. Nothing is re-encrypted yet, so either way the next round
        // reads what is there.
        await vault.abandonRotation();
        if (attempt >= maxAttempts) rethrow;
        continue;
      } on StorageUnavailable {
        throw const RemovalUnconfirmed();
      } on StorageException {
        await vault.abandonRotation();
        rethrow;
      }
      await _finishCommitted(rotation, state, etag, SyncReport());
      await sync();
      return;
    }
  }

  void _requireConditions() {
    if (!canHost(capabilities)) throw const StorageNotSuitable();
  }

  Future<String> _putHeader(SyncState state, Uint8List bytes) {
    final known = state.remote[_header];
    if (known == null) throw StateError('The vault has not synced yet');
    return backend.put(
      '$_prefix$_header',
      bytes,
      condition: WriteCondition.ifMatch(known.etag),
    );
  }

  Future<void> _saveHeader(SyncState state, String etag) async {
    await stateStore.putBase(_header, (await _readHeaderBytes())!);
    state.remote[_header] = SyncedObject(etag: etag);
    await stateStore.save(state);
  }

  /// [rotation] is in the bucket: take in what others wrote before they saw
  /// it, then move this device over.
  Future<void> _finishCommitted(
    TeamRotation rotation,
    SyncState state,
    String etag,
    SyncReport report,
  ) async {
    await vault.accept(rotation.next);
    // The one listing in which the old key still counts (SPEC §11.10).
    Map<String, RemoteObject>? remote;
    try {
      remote = await _listRemote();
      await _pullObjects(state, remote, report);
    } on StorageException {
      // Their writers push those again under the new key.
    }
    _unreadable.clear();
    _markLeftovers(state, remote);
    await stateStore.save(state);
    await vault.finishRotation(rotation);
    await _saveHeader(state, etag);
  }

  /// Every record the bucket still has as this device last synced it is
  /// under the old key: this device pushes its own copy. Without a listing,
  /// all of them; a conditional write refuses the ones that moved on.
  void _markLeftovers(SyncState state, Map<String, RemoteObject>? remote) {
    for (final MapEntry(:key, :value) in state.remote.entries) {
      if (recordSlotOf(key) == null) continue;
      if (remote == null || remote[key]?.etag == value.etag) {
        state.dirty.add(key);
      }
    }
  }

  // ----------------------------------------------------------------- pull

  @override
  Future<bool> _pullHeader(
    SyncState state,
    Map<String, RemoteObject> remote,
    SyncReport report,
  ) async {
    final object = remote[_header];
    final known = state.remote[_header];
    if (object == null) {
      if (known != null) {
        throw const StorageNotFound('vault.json is gone from the bucket');
      }
      _requireConditions(); // the first push, which follows, creates it
      return false;
    }
    if (known?.etag == object.etag && vault.pendingRotation == null) {
      return false;
    }
    final body = await backend.get('$_prefix$_header');
    if (body == null) return false;
    final theirs = TeamVaultHeader.parse(_text(body.bytes));
    await vault.accept(theirs);

    if (vault.pendingRotation case final rotation?) {
      if (theirs.current.vkId == rotation.next.current.vkId) {
        await _finishCommitted(rotation, state, body.etag, report);
        return true;
      }
      if (theirs.pin.listHash == vault.header.pin.listHash) {
        // It never arrived. Send the same file again.
        final etag = await backend.put(
          '$_prefix$_header',
          rotation.vaultJson,
          condition: WriteCondition.ifMatch(body.etag),
        );
        await _finishCommitted(rotation, state, etag, report);
        return true;
      }
      await vault.abandonRotation();
      report.notices.add(
        'Another owner changed the members first, so your change of key was '
        'not made. Check the members and try again.',
      );
    }

    if (theirs.current.memberWith(vault.identity.publicKeys) == null) {
      throw RemovedFromVault(
        at: theirs.current.signedAt,
        by: vault.names?.members[theirs.current.signedBy],
      );
    }
    if (theirs.current.vkId != vault.header.current.vkId) {
      _markLeftovers(state, remote);
      await stateStore.save(state);
      await vault.adoptKey(theirs);
      await _saveHeader(state, body.etag);
      report
        ..pulled += 1
        ..notices.add('An owner replaced the key of this vault.');
      return true;
    }
    if (theirs.toJsonString() != vault.header.toJsonString()) {
      await vault.replaceHeader(theirs);
      report.pulled++;
    }
    await _saveHeader(state, body.etag);
    return false;
  }

  static String _text(Uint8List bytes) {
    if (bytes.length > TeamVaultHeader.maxLength) {
      throw const VaultFormatException('vault.json is too large');
    }
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw const VaultFormatException('vault.json is not UTF-8');
    }
  }

  /// A blob's id depends on every key it has been through, so a device that
  /// missed a rotation has other ids for the same files. The bucket's count.
  @override
  Item _sameFiles(Item mine, Item theirs) {
    List<Attachment> filesOf(Item item) => [
      ...item.attachments,
      for (final v in Conflict.of(item).versions) ...v.attachments,
    ];
    final known = filesOf(theirs);
    final ids = {
      for (final a in filesOf(mine))
        a.blobId: known
            .where(
              (t) =>
                  t.sha256 == a.sha256 &&
                  t.filename == a.filename &&
                  t.size == a.size,
            )
            .firstOrNull
            ?.blobId,
    };
    return withBlobIds(mine, (id) => ids[id] ?? id);
  }

  // ----------------------------------------------------------------- join

  /// Puts the vault an owner invited this person to on this device. They
  /// have compared [confirmedFingerprint] with that owner. Follow with a
  /// [sync] to get the items.
  static Future<TeamVault> join({
    required VaultCrypto crypto,
    required VaultStore store,
    required IdentityKeys identity,
    required StorageBackend backend,
    required Invitation invitation,
    required String confirmedFingerprint,
    required String deviceId,
    required DateTime Function() now,
    String rootPrefix = '',
  }) {
    if (confirmedFingerprint != invitation.fingerprint) {
      throw const FingerprintNotConfirmed();
    }
    return fetch(
      crypto: crypto,
      store: store,
      identity: identity,
      backend: backend,
      vaultId: invitation.vaultId,
      pin: invitation.pin,
      deviceId: deviceId,
      now: now,
      rootPrefix: rootPrefix,
    );
  }

  /// Puts a vault this person is already in on another of their devices,
  /// checked against the [pin] in their personal vault.
  static Future<TeamVault> fetch({
    required VaultCrypto crypto,
    required VaultStore store,
    required IdentityKeys identity,
    required StorageBackend backend,
    required String vaultId,
    required MemberListPin pin,
    required String deviceId,
    required DateTime Function() now,
    String rootPrefix = '',
  }) async {
    final body = await backend.get('$rootPrefix$vaultId/$_header');
    if (body == null) {
      throw const StorageNotFound('This vault is not in the bucket');
    }
    final header = TeamVaultHeader.parse(_text(body.bytes))
      ..verify(crypto, vaultId: vaultId, pin: pin);
    return TeamVault.install(
      crypto: crypto,
      store: store,
      header: header,
      identity: identity,
      deviceId: deviceId,
      now: now,
    );
  }
}

/// The fingerprint given isn't the one that had to be compared.
class FingerprintNotConfirmed implements Exception {
  const FingerprintNotConfirmed();

  @override
  String toString() => 'FingerprintNotConfirmed';
}

/// This storage doesn't enforce conditional writes, so it can't host a team
/// vault (SPEC §11.9).
class StorageNotSuitable implements Exception {
  const StorageNotSuitable();

  @override
  String toString() => 'StorageNotSuitable';
}

/// The storage didn't answer, so it isn't known whether the removal or the
/// new key arrived. Nobody may be told that it did. The next sync finds out
/// and finishes it.
class RemovalUnconfirmed implements Exception {
  const RemovalUnconfirmed();

  @override
  String toString() => 'RemovalUnconfirmed';
}

/// An owner's signed list no longer has this person in it. Their local copy
/// stays as it was; nothing is sent to the bucket any more.
class RemovedFromVault implements Exception {
  const RemovedFromVault({required this.at, this.by});

  /// By the clock of the owner who signed it.
  final DateTime at;

  /// That owner's name, when this device knows it.
  final String? by;

  @override
  String toString() => 'RemovedFromVault';
}
