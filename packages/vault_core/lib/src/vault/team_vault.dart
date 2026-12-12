part of 'vault.dart';

/// An unlocked team vault (SPEC §11): opened with this person's identity.
///
/// Membership and the key change only through `TeamSyncEngine`, because a
/// change counts only once it is in the bucket.
class TeamVault extends OpenVault {
  TeamVault._({
    required super.crypto,
    required super.store,
    required this._header,
    required this._pin,
    required this.identity,
    required super.vaultKey,
    required super.deviceId,
    required super.now,
  });

  TeamVaultHeader _header;
  MemberListPin _pin;

  /// This person. Not disposed by [lock]: it belongs to whoever opened the
  /// vault, and opens their other team vaults too.
  final IdentityKeys identity;

  @override
  String get vaultId => _header.vaultId;

  TeamVaultHeader get header => _header;

  /// The newest member list this device has accepted. Ahead of [header]
  /// when the new key couldn't be opened, or this person was removed.
  MemberListPin get pin => _pin;

  MemberList get members => _header.current;

  /// The vault's and the members' names, or null when they can't be read.
  MemberNames? get names => MemberNames.open(_crypto, _header.current, _key);

  TeamMember get me => _header.current.memberWith(identity.publicKeys)!;
  bool get isOwner => me.isOwner;

  /// Whether this person's role lets them change items. Nothing stops a
  /// changed app from doing it anyway (SPEC §11.6).
  bool get canEdit => me.role != TeamRole.viewer;

  /// A new team vault in [store], with [identity] as its only member. It
  /// reaches the bucket with the first sync.
  static Future<TeamVault> create({
    required VaultCrypto crypto,
    required VaultStore store,
    required IdentityKeys identity,
    required String vaultName,
    required String memberName,
    required String deviceId,
    required DateTime Function() now,
    String? vaultId,
  }) async {
    if (store.exists) throw StateError('A vault already exists here');
    final (header, key) = TeamMembership.create(
      crypto,
      identity: identity,
      vaultName: vaultName,
      memberName: memberName,
      now: now(),
      vaultId: vaultId,
    );
    return _install(
      crypto: crypto,
      store: store,
      header: header,
      vaultKey: key,
      identity: identity,
      deviceId: deviceId,
      now: now,
    );
  }

  static Future<TeamVault> _install({
    required VaultCrypto crypto,
    required VaultStore store,
    required TeamVaultHeader header,
    required SecureKey vaultKey,
    required IdentityKeys identity,
    required String deviceId,
    required DateTime Function() now,
  }) async {
    try {
      await store.open();
      await store.writePin(header.pin);
      await store.writeTeamHeader(header);
    } catch (_) {
      vaultKey.dispose();
      rethrow;
    }
    return TeamVault._(
      crypto: crypto,
      store: store,
      header: header,
      pin: header.pin,
      identity: identity,
      vaultKey: vaultKey,
      deviceId: deviceId,
      now: now,
    );
  }

  /// Puts a vault found in a bucket on this device. [header] must have
  /// passed its check against an invitation or a stored pin. Throws
  /// [NotAMember] or [MemberKeyUnavailable] before writing anything.
  @internal
  static Future<TeamVault> install({
    required VaultCrypto crypto,
    required VaultStore store,
    required TeamVaultHeader header,
    required IdentityKeys identity,
    required String deviceId,
    required DateTime Function() now,
  }) {
    if (store.exists) throw StateError('A vault already exists here');
    return _install(
      crypto: crypto,
      store: store,
      header: header,
      vaultKey: header.openVaultKey(crypto, identity),
      identity: identity,
      deviceId: deviceId,
      now: now,
    );
  }

  /// Opens the team vault in [store]. Finishes a change of key that was
  /// interrupted after it was committed.
  static Future<TeamVault> open({
    required VaultCrypto crypto,
    required VaultStore store,
    required IdentityKeys identity,
    required String deviceId,
    required DateTime Function() now,
  }) async {
    await store.open();
    final header = await store.readTeamHeader();
    final vault = TeamVault._(
      crypto: crypto,
      store: store,
      header: header,
      pin: await store.readPin() ?? header.pin,
      identity: identity,
      vaultKey: header.openVaultKey(crypto, identity),
      deviceId: deviceId,
      now: now,
    );
    try {
      final rotation = await TeamRotation.pending(
        crypto,
        store: store,
        header: header,
        vaultKey: vault._key,
      );
      if (rotation != null && rotation.isCommitted) {
        await vault.finishRotation(rotation);
      } else {
        vault._pendingRotation = rotation;
      }
      return vault;
    } catch (_) {
      vault.lock();
      rethrow;
    }
  }

  /// A rotation that was prepared here and may or may not be in the bucket.
  /// The next sync finds out.
  TeamRotation? get pendingRotation => _pendingRotation;
  TeamRotation? _pendingRotation;

  @override
  void lock() {
    _pendingRotation?.dispose();
    _pendingRotation = null;
    super.lock();
  }

  /// The next `vault.json`, made by [change] from the current one.
  @internal
  TeamVaultHeader prepare(
    TeamVaultHeader Function(
      VaultCrypto crypto,
      TeamVaultHeader header,
      SecureKey vaultKey,
    )
    change,
  ) => change(_crypto, _header, _key);

  /// Checks [remote], read from the bucket, and moves the pin to it.
  @internal
  Future<void> accept(TeamVaultHeader remote) async {
    remote.verify(_crypto, vaultId: vaultId, pin: _pin);
    if (remote.pin.listHash == _pin.listHash) return;
    await store.writePin(remote.pin);
    _pin = remote.pin;
  }

  /// Takes [accepted] as the local `vault.json`. The key must be the same.
  @internal
  Future<void> replaceHeader(TeamVaultHeader accepted) async {
    if (accepted.current.vkId != _header.current.vkId) {
      throw const VaultKeyMismatch();
    }
    await store.writeTeamHeader(accepted);
    _header = accepted;
  }

  @internal
  Future<TeamRotation> beginRotation(Set<String> remove) async =>
      _pendingRotation = await TeamRotation.begin(
        _crypto,
        store: store,
        header: _header,
        vaultKey: _key,
        owner: identity,
        now: _now(),
        remove: remove,
      );

  @internal
  Future<void> abandonRotation() async {
    await _pendingRotation?.abandon();
    _pendingRotation = null;
  }

  /// Moves this device to the new key of [accepted], which an owner put in
  /// the bucket. Throws [MemberKeyUnavailable] and changes nothing when this
  /// member's copy of the key is damaged.
  @internal
  Future<void> adoptKey(TeamVaultHeader accepted) async {
    final newKey = accepted.openVaultKey(_crypto, identity);
    await finishRotation(
      await TeamRotation.adopt(
        _crypto,
        store: store,
        header: _header,
        vaultKey: _key,
        next: accepted,
        newKey: newKey,
      ),
    );
  }

  /// Re-encrypts the local copy and takes the new key. [rotation] must be in
  /// the bucket.
  @internal
  Future<void> finishRotation(TeamRotation rotation) async {
    final newKey = await rotation.finish();
    _pendingRotation = null;
    final oldKey = _vaultKey;
    _vaultKey = newKey;
    _header = rotation.next;
    oldKey?.dispose();
  }
}
