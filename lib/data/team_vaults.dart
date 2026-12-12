import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault_core/vault_core.dart';
import 'package:vault_s3/vault_s3.dart' show AwsCredentials;

import '../services/credential_store.dart';
import 'providers.dart';
import 'sync_controller.dart';
import 'sync_setup.dart';
import 'vault_session.dart';

/// Whether this build opens team vaults. Off in the public app, which still
/// keeps the items a team build leaves in a personal vault (ADR-0008).
final teamVaultsEnabledProvider = Provider<bool>(
  (ref) => ref.watch(teamFeaturesProvider.select((f) => f.isAvailable)),
);

/// The team vaults on this device, next to `vaults/` and never in it:
/// released versions open whatever comes first there (ADR-0008).
final teamVaultsDirProvider = Provider<Directory>(
  (ref) => Directory('${ref.watch(appSupportDirProvider).path}/team-vaults'),
);

/// A team vault this person is in.
@immutable
class TeamVaultState {
  const TeamVaultState({
    required this.vaultId,
    required this.name,
    this.vault,
    this.setup,
    this.status = const SyncOff(),
    this.problem,
    this.notices = const [],
  });

  final String vaultId;

  /// As last seen; the vault's own name once it's open.
  final String name;

  /// Null when it isn't on this device yet, or couldn't be opened.
  final TeamVault? vault;

  /// Where it syncs, on this device.
  final SyncSetup? setup;
  final SyncStatus status;

  /// What stops this vault, for the user to decide about.
  final TeamProblem? problem;

  /// What the last sync had to say.
  final List<String> notices;

  bool get isOpen => vault != null;

  TeamVaultState copyWith({
    String? name,
    TeamVault? vault,
    SyncSetup? setup,
    SyncStatus? status,
    TeamProblem? Function()? problem,
    List<String>? notices,
  }) => TeamVaultState(
    vaultId: vaultId,
    name: name ?? this.name,
    vault: vault ?? this.vault,
    setup: setup ?? this.setup,
    status: status ?? this.status,
    problem: problem == null ? this.problem : problem(),
    notices: notices ?? this.notices,
  );
}

/// Why a team vault doesn't sync or open (SPEC §11.7, §11.8).
enum TeamProblemKind {
  /// The vault is in the personal vault's list but not on this device.
  notHere,

  /// An owner removed this person.
  removed,

  /// This person's copy of the key is damaged; an owner can repair it.
  keyUnavailable,

  /// The bucket's member list isn't signed by an owner this device trusts.
  untrusted,

  /// The bucket has an older member list than this device has seen.
  rolledBack,

  /// The bucket has another member list under the same version.
  forked,

  /// `vault.json` or a local file can't be read.
  unreadable,

  /// The storage doesn't enforce conditional writes.
  unsuitableStorage,
}

@immutable
class TeamProblem {
  const TeamProblem(this.kind, {this.at, this.by});

  final TeamProblemKind kind;

  /// [TeamProblemKind.removed]: when, by the owner's clock, and who.
  final DateTime? at;
  final String? by;

  /// What happened, in facts. An attack and a mistake look the same, so
  /// this says both where that is so.
  String get message => switch (kind) {
    TeamProblemKind.notHere =>
      'This vault isn’t on this device yet. Enter its storage settings to '
          'download it.',
    TeamProblemKind.removed =>
      '${by ?? 'An owner'} removed you from this vault. It no longer syncs. '
          'What was already on this device is still here.',
    TeamProblemKind.keyUnavailable =>
      'Your key to this vault can’t be opened. Ask an owner to send the keys '
          'again.',
    TeamProblemKind.untrusted =>
      'The member list in the storage was changed by someone who isn’t an '
          'owner. Sync is paused, and nothing was taken from the storage.',
    TeamProblemKind.rolledBack =>
      'The storage holds an older member list than this device has seen. '
          'It may have been restored from a backup, or tampered with. Sync is '
          'paused.',
    TeamProblemKind.forked =>
      'The storage holds a different member list than this device has seen. '
          'It may have been restored from a backup, or tampered with. Sync is '
          'paused.',
    TeamProblemKind.unreadable =>
      'This vault’s member list can’t be read. Sync is paused.',
    TeamProblemKind.unsuitableStorage =>
      'This storage doesn’t enforce conditional writes, so it can’t hold a '
          'team vault: two owners could undo each other’s changes.',
  };

  static TeamProblem? of(Object error) => switch (error) {
    RemovedFromVault(:final at, :final by) => TeamProblem(
      TeamProblemKind.removed,
      at: at,
      by: by,
    ),
    NotAMember() => const TeamProblem(TeamProblemKind.removed),
    MemberKeyUnavailable() => const TeamProblem(TeamProblemKind.keyUnavailable),
    MemberListRejected(:final problem) => TeamProblem(switch (problem) {
      MemberListProblem.untrusted => TeamProblemKind.untrusted,
      MemberListProblem.rolledBack => TeamProblemKind.rolledBack,
      MemberListProblem.forked => TeamProblemKind.forked,
    }),
    StorageNotSuitable() => const TeamProblem(
      TeamProblemKind.unsuitableStorage,
    ),
    VaultFormatException() => const TeamProblem(TeamProblemKind.unreadable),
    _ => null,
  };
}

/// Opens, syncs and changes this person's team vaults (SPEC §11).
///
/// Works only while the personal vault is open, because that is where the
/// identity is, and only when [teamVaultsEnabledProvider] says so. Each
/// vault syncs on its own: after it opens, 2 s after an edit, when the app
/// comes to the front and every 60 s, like the personal one.
class TeamVaults extends Notifier<List<TeamVaultState>> {
  final _identities = <String, IdentityKeys>{};
  final _running = <String, Future<void>>{};
  final _soon = <String, Timer>{};

  /// The index each vault had when this class last set or saw it: another
  /// one means the user edited the vault.
  final _seen = <String, VaultIndex>{};
  Timer? _periodic;
  Future<void> _opening = Future.value();

  @override
  List<TeamVaultState> build() {
    if (!ref.watch(teamVaultsEnabledProvider)) return const [];
    ref.listen(vaultSessionProvider, _onSession);
    final lifecycle = AppLifecycleListener(onResume: _syncAll);
    ref.onDispose(() {
      lifecycle.dispose();
      _forget();
    });
    if (ref.read(vaultSessionProvider) is Unlocked) {
      _opening = Future(_openAll);
    }
    return const [];
  }

  VaultCrypto get _crypto => ref.read(cryptoProvider);
  VaultSessionNotifier get _session => ref.read(vaultSessionProvider.notifier);

  /// The open session; null once it locked, or this is gone: everything
  /// that waited for something asks again.
  Unlocked? get _unlocked {
    if (!ref.mounted) return null;
    final session = ref.read(vaultSessionProvider);
    return session is Unlocked ? session : null;
  }

  TeamVaultState _of(String vaultId) =>
      state.firstWhere((v) => v.vaultId == vaultId);

  void _update(
    String vaultId,
    TeamVaultState Function(TeamVaultState old) change,
  ) {
    if (!ref.mounted) return;
    state = [for (final v in state) v.vaultId == vaultId ? change(v) : v];
  }

  // ------------------------------------------------------------- session

  void _onSession(VaultSession? previous, VaultSession next) {
    if (next is! Unlocked) {
      _forget();
      state = const [];
      return;
    }
    if (previous is! Unlocked) {
      _opening = _openAll();
      return;
    }
    // Another device joined a vault, or updated a pin.
    if (!identical(
      previous.vaults.first.index.teamItems,
      next.vaults.first.index.teamItems,
    )) {
      _opening = _opening.then((_) => _openAll());
    }
    for (final entry in next.vaults.skip(1)) {
      final seen = _seen[entry.id];
      _seen[entry.id] = entry.index;
      if (seen != null && !identical(seen, entry.index)) {
        _schedule(entry.id, SyncController.editDelay);
      }
    }
  }

  void _forget() {
    _periodic?.cancel();
    _periodic = null;
    for (final timer in _soon.values) {
      timer.cancel();
    }
    _soon.clear();
    _seen.clear();
    for (final identity in _identities.values) {
      identity.dispose();
    }
    _identities.clear();
  }

  void _loadIdentities(Unlocked session) {
    for (final item in TeamItems.identitiesIn(
      session.vaults.first.index.teamItems,
    )) {
      if (_identities.containsKey(item.id)) continue;
      try {
        _identities[item.id] = TeamItems.identityOf(_crypto, item);
      } on VaultFormatException {
        continue; // reported when a vault needs it, never replaced
      }
    }
  }

  /// Done once every vault that was listed at unlock is open, or says why
  /// it isn't.
  Future<void> get ready => _opening;

  /// Opens every vault the personal vault lists that isn't open yet.
  Future<void> _openAll() async {
    final session = _unlocked;
    if (session == null) return;
    _loadIdentities(session);
    final items = session.vaults.first.index.teamItems;
    for (final item in items) {
      if (item.typeName != TeamItems.vaultType) continue;
      final TeamLink link;
      try {
        link = TeamLink.of(item);
      } on VaultFormatException {
        continue;
      }
      if (state.any((v) => v.vaultId == link.vaultId)) continue;
      state = [
        ...state,
        TeamVaultState(vaultId: link.vaultId, name: item.title),
      ];
      await _openOne(link.vaultId);
      if (_unlocked == null) return;
    }
    _periodic ??= Timer.periodic(SyncController.interval, (_) {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle == null || lifecycle == AppLifecycleState.resumed) {
        _syncAll();
      }
    });
  }

  VaultStore _storeOf(String vaultId) =>
      VaultStore(Directory('${ref.read(teamVaultsDirProvider).path}/$vaultId'));

  Future<void> _openOne(String vaultId) async {
    final store = _storeOf(vaultId);
    if (!store.exists) {
      _update(
        vaultId,
        (v) => v.copyWith(
          problem: () => const TeamProblem(TeamProblemKind.notHere),
        ),
      );
      return;
    }
    Object error = const NotAMember();
    for (final identity in _identities.values.toList()) {
      try {
        await _attach(
          await TeamVault.open(
            crypto: _crypto,
            store: store,
            identity: identity,
            deviceId: ref.read(deviceIdProvider),
            now: ref.read(clockProvider),
          ),
        );
        return;
      } on NotAMember catch (e) {
        error = e;
      } on Object catch (e) {
        error = e;
        break;
      }
    }
    if (_unlocked == null) return;
    _update(
      vaultId,
      (v) => v.copyWith(
        problem: () =>
            TeamProblem.of(error) ??
            const TeamProblem(TeamProblemKind.unreadable),
      ),
    );
  }

  /// Puts an open vault in the session and starts syncing it.
  Future<void> _attach(TeamVault vault) async {
    if (_unlocked == null) {
      vault.lock();
      return;
    }
    final setup = await readSyncSetup(ref.read(credentialStoreProvider), vault);
    if (_unlocked == null) {
      vault.lock();
      return;
    }
    await _session.attach(vault);
    final id = vault.vaultId;
    _seen[id] = _unlocked!.entry(id)!.index;
    _update(
      id,
      (v) => v.copyWith(
        name: vault.names?.vault,
        vault: vault,
        setup: setup,
        status: setup == null ? const SyncOff() : const SyncIdle(),
        problem: () => null,
      ),
    );
    if (setup != null) _schedule(id, Duration.zero);
  }

  // ---------------------------------------------------------------- sync

  void _schedule(String vaultId, Duration delay) {
    _soon.remove(vaultId)?.cancel();
    _soon[vaultId] = Timer(delay, () => syncNow(vaultId));
  }

  void _syncAll() {
    for (final v in state) {
      if (v.isOpen && v.setup != null) unawaited(syncNow(v.vaultId));
    }
  }

  /// Syncs [vaultId] now, or joins the run already going.
  Future<void> syncNow(String vaultId) =>
      _running[vaultId] ??= _run(vaultId, (_) async {})
          .then((_) {}, onError: (_) {}) // shown as the vault's status
          .whenComplete(() {
            // Not an arrow: the removed future is this one, and returning it
            // would make it wait for itself.
            _running.remove(vaultId);
          });

  /// Runs [action] with the vault's engine after a sync, under its write
  /// lock, and shows the outcome. Errors are both shown and thrown.
  Future<T> _run<T>(
    String vaultId,
    Future<T> Function(TeamSyncEngine engine) action,
  ) async {
    final current = _of(vaultId);
    final vault = current.vault, setup = current.setup;
    if (vault == null || setup == null) {
      throw StateError('This vault has no storage on this device');
    }
    DateTime? last() => switch (_of(vaultId).status) {
      SyncIdle(:final lastSync) ||
      SyncRunning(:final lastSync) ||
      SyncOffline(:final lastSync) ||
      SyncFailed(:final lastSync) ||
      SyncKeyChanged(:final lastSync) => lastSync,
      SyncOff() => null,
    };
    final before = last();
    _update(vaultId, (v) => v.copyWith(status: SyncRunning(lastSync: before)));
    final backend = openBackend(ref.read(storageBackendFactoryProvider), setup);
    try {
      final (result, report) = await _session.exclusive(() async {
        final engine = _engine(vault, backend, setup);
        final report = await engine.sync();
        final result = await action(engine);
        if (vault.canEdit && report.unreadable == 0) {
          final gc = BlobCollector(
            vault: vault,
            backend: backend,
            rootPrefix: setup.settings.rootPrefix,
            now: ref.read(clockProvider),
          );
          if (await gc.isDue()) await gc.run();
        }
        return (result, report);
      }, vault: vault);
      await _refresh(vault);
      await _updateLink(vault);
      if (_unlocked == null) return result;
      final entry = _unlocked?.entry(vaultId);
      _update(
        vaultId,
        (v) => v.copyWith(
          name: vault.isLocked ? null : vault.names?.vault,
          status: SyncIdle(
            lastSync: ref.read(clockProvider)(),
            conflicts:
                entry?.index.items.values
                    .where((i) => i.conflict != null)
                    .length ??
                0,
          ),
          problem: () => null,
          notices: report.notices,
        ),
      );
      return result;
    } on Object catch (error) {
      if (!vault.isLocked && _unlocked != null) await _refresh(vault);
      final problem = TeamProblem.of(error);
      _update(
        vaultId,
        (v) => v.copyWith(
          status: _statusOf(error, problem, before),
          problem: problem == null ? null : () => problem,
        ),
      );
      rethrow;
    } finally {
      closeBackend(backend);
    }
  }

  static SyncStatus _statusOf(
    Object error,
    TeamProblem? problem,
    DateTime? lastSync,
  ) => switch (error) {
    _ when problem != null => SyncFailed(problem.message, lastSync: lastSync),
    StorageUnavailable() ||
    RemovalUnconfirmed() => SyncOffline(lastSync: lastSync),
    StorageAccessDenied() => SyncFailed(
      'The storage refused the access keys. Check them in this vault’s '
      'settings.',
      lastSync: lastSync,
    ),
    StorageNotFound() => SyncFailed(
      'The vault wasn’t found in the storage. Check this vault’s settings.',
      lastSync: lastSync,
    ),
    PreconditionFailed() => SyncFailed(
      'Other devices kept changing the vault. Try again shortly.',
      lastSync: lastSync,
    ),
    _ => SyncIdle(lastSync: lastSync),
  };

  TeamSyncEngine _engine(
    TeamVault vault,
    StorageBackend backend,
    SyncSetup setup,
  ) => TeamSyncEngine(
    vault: vault,
    backend: backend,
    capabilities: setup.capabilities ?? _unknown,
    rootPrefix: setup.settings.rootPrefix,
    now: ref.read(clockProvider),
  );

  /// Never tested, or the keys can only read: enough to read along.
  static const _unknown = StorageCapabilities(
    conditionalCreate: false,
    conditionalUpdate: false,
    conditionalDelete: false,
  );

  /// Re-reads the vault without taking it for a user's edit.
  Future<void> _refresh(TeamVault vault) async {
    if (_unlocked?.entry(vault.vaultId) == null) return;
    _seen.remove(vault.vaultId);
    await _session.reload(vault);
    if (_unlocked?.entry(vault.vaultId) case final entry?) {
      _seen[vault.vaultId] = entry.index;
    }
  }

  /// Keeps the pin in the personal vault up to date when the owners change,
  /// for this person's other devices (SPEC §11.8), and the name with it.
  Future<void> _updateLink(TeamVault vault) async {
    final session = _unlocked;
    if (session == null || vault.isLocked) return;
    for (final item in session.vaults.first.index.teamItems) {
      if (item.typeName != TeamItems.vaultType) continue;
      final TeamLink link;
      try {
        link = TeamLink.of(item);
      } on VaultFormatException {
        continue;
      }
      if (link.vaultId != vault.vaultId) continue;
      final name = vault.names?.vault ?? item.title;
      final pin = vault.pin;
      Set<String> owners(MemberListPin p) => {
        for (final o in p.toJson()['owners']! as List) o as String,
      };
      final known = owners(link.pin), now = owners(pin);
      final sameOwners = known.length == now.length && known.containsAll(now);
      if (pin.version <= link.pin.version ||
          (sameOwners && name == item.title)) {
        return;
      }
      await _savePersonal(_linkItem(session.personal, vault, name, of: item));
      return;
    }
  }

  Item _linkItem(Vault personal, TeamVault vault, String name, {Item? of}) {
    final fields = TeamLink(vaultId: vault.vaultId, pin: vault.pin).toFields();
    final fresh = personal.newTeamItem(
      typeName: TeamItems.vaultType,
      title: name,
      extraFields: {...?of?.unknownFields, ...fields},
    );
    if (of == null) return fresh;
    return Item(
      id: of.id,
      typeName: of.typeName,
      title: name,
      createdAt: of.createdAt,
      updatedAt: fresh.updatedAt,
      rev: of.rev,
      deviceId: of.deviceId,
      unknownFields: fresh.unknownFields,
    );
  }

  Future<void> _savePersonal(Item item) async {
    final personal = _unlocked!.personal;
    await _session.exclusive(() => personal.putItem(item));
    await _session.reload(personal);
  }

  // ------------------------------------------------------------ identity

  /// This person's identity, made and kept in the personal vault the first
  /// time. Belongs to this class: don't dispose it.
  Future<IdentityKeys> identity() async {
    final session = _unlocked;
    if (session == null) throw StateError('The vault is locked');
    _loadIdentities(session);
    final items = TeamItems.identitiesIn(session.vaults.first.index.teamItems);
    for (final item in items) {
      if (_identities[item.id] case final identity?) return identity;
    }
    if (items.isNotEmpty) {
      // Never replace one that can't be read: it may open vaults elsewhere.
      throw const VaultFormatException('the team identity can not be read');
    }
    final identity = IdentityKeys.generate(_crypto);
    final item = session.personal.newTeamItem(
      typeName: TeamItems.identityType,
      title: 'Team identity',
      extraFields: TeamItems.identityFields(identity),
    );
    _identities[item.id] = identity;
    await _savePersonal(item);
    return identity;
  }

  /// Takes the key of a printed owner ([IdentityKeys.toPrinted]) into the
  /// personal vault, as one more identity to open team vaults with. It isn't
  /// used for new join requests. Throws [RecoveryKeyFormatException] for a
  /// typo.
  Future<void> addPrintedIdentity(String text) async {
    await identity();
    final printed = IdentityKeys.fromPrinted(_crypto, text);
    if (_identities.values.any((i) => i.publicKeys == printed.publicKeys)) {
      printed.dispose();
      return;
    }
    final item = _unlocked!.personal.newTeamItem(
      typeName: TeamItems.identityType,
      title: 'Printed owner',
      extraFields: TeamItems.identityFields(printed),
    );
    _identities[item.id] = printed;
    await _savePersonal(item);
  }

  /// What to send an owner to be added to their vault.
  Future<JoinRequest> joinRequest(String name) async =>
      JoinRequest.create(await identity(), name);

  // -------------------------------------------------- create, join, fetch

  /// Tests [settings] for a team vault. Keys that may only read (a viewer's)
  /// pass as [_unknown] when [reading].
  Future<SyncSetup> _tested(
    String vaultId,
    SyncSettings settings,
    AwsCredentials credentials, {
    required bool reading,
  }) async {
    StorageCapabilities capabilities;
    try {
      capabilities = await ref.read(storageProbeProvider)(
        settings,
        credentials,
        '${settings.rootPrefix}$vaultId/.devvault-probe',
      );
    } on StorageAccessDenied {
      if (!reading) rethrow;
      capabilities = _unknown;
    }
    if (!reading && !TeamSyncEngine.canHost(capabilities)) {
      throw const StorageNotSuitable();
    }
    return SyncSetup(
      settings: settings,
      credentials: credentials,
      capabilities: capabilities,
    );
  }

  /// Makes a team vault in the storage described by [settings], with this
  /// person as its only member, and returns its id. Throws
  /// [StorageNotSuitable] or a [StorageException], leaving nothing behind.
  Future<String> create({
    required String vaultName,
    required String memberName,
    required SyncSettings settings,
    required AwsCredentials credentials,
  }) async {
    final me = await identity();
    final id = VaultKeys.uuidV4(_crypto);
    final setup = await _tested(id, settings, credentials, reading: false);
    final vault = await TeamVault.create(
      crypto: _crypto,
      store: _storeOf(id),
      identity: me,
      vaultName: vaultName,
      memberName: memberName,
      deviceId: ref.read(deviceIdProvider),
      now: ref.read(clockProvider),
      vaultId: id,
    );
    await _install(vault, setup);
    return id;
  }

  /// Joins the vault of [invitation], once [confirmedFingerprint] was
  /// compared with the owner who sent it.
  Future<void> join({
    required Invitation invitation,
    required String confirmedFingerprint,
    required SyncSettings settings,
    required AwsCredentials credentials,
  }) async {
    if (confirmedFingerprint != invitation.fingerprint) {
      throw const FingerprintNotConfirmed();
    }
    await _fetch(invitation.vaultId, invitation.pin, settings, credentials);
  }

  /// Downloads a vault this person is in to this device, checked against
  /// the pin in the personal vault.
  Future<void> fetch(
    String vaultId, {
    required SyncSettings settings,
    required AwsCredentials credentials,
  }) async {
    final link = _unlocked!.vaults.first.index.teamItems
        .where((i) => i.typeName == TeamItems.vaultType)
        .map(TeamLink.of)
        .firstWhere((l) => l.vaultId == vaultId);
    await _fetch(vaultId, link.pin, settings, credentials);
  }

  Future<void> _fetch(
    String vaultId,
    MemberListPin pin,
    SyncSettings settings,
    AwsCredentials credentials,
  ) async {
    await identity();
    final setup = await _tested(vaultId, settings, credentials, reading: true);
    final backend = openBackend(ref.read(storageBackendFactoryProvider), setup);
    try {
      Object error = const NotAMember();
      for (final identity in _identities.values.toList()) {
        try {
          final vault = await TeamSyncEngine.fetch(
            crypto: _crypto,
            store: _storeOf(vaultId),
            identity: identity,
            backend: backend,
            vaultId: vaultId,
            pin: pin,
            deviceId: ref.read(deviceIdProvider),
            now: ref.read(clockProvider),
            rootPrefix: setup.settings.rootPrefix,
          );
          await _install(vault, setup);
          return;
        } on NotAMember catch (e) {
          error = e;
        }
      }
      throw error;
    } finally {
      closeBackend(backend);
    }
  }

  /// First sync of a vault that is new on this device, then everything that
  /// remembers it. A failure before that takes the local copy away again.
  Future<void> _install(TeamVault vault, SyncSetup setup) async {
    final id = vault.vaultId;
    final backend = openBackend(ref.read(storageBackendFactoryProvider), setup);
    try {
      await _engine(vault, backend, setup).sync();
      await writeSyncSetup(ref.read(credentialStoreProvider), vault, setup);
    } on Object {
      vault.lock();
      await _erase(id);
      rethrow;
    } finally {
      closeBackend(backend);
    }
    final session = _unlocked;
    if (session == null) {
      vault.lock();
      throw StateError('The vault is locked');
    }
    final name = vault.names?.vault ?? 'Team vault';
    if (!state.any((v) => v.vaultId == id)) {
      state = [...state, TeamVaultState(vaultId: id, name: name)];
    }
    final known = session.vaults.first.index.teamItems.any((i) {
      try {
        return i.typeName == TeamItems.vaultType &&
            TeamLink.of(i).vaultId == id;
      } on VaultFormatException {
        return false;
      }
    });
    if (!known) await _savePersonal(_linkItem(session.personal, vault, name));
    await _attach(vault);
  }

  /// New keys or settings for a vault that is already here.
  Future<void> changeStorage(
    String vaultId, {
    required SyncSettings settings,
    required AwsCredentials credentials,
  }) async {
    final vault = _of(vaultId).vault!;
    final setup = await _tested(
      vaultId,
      settings,
      credentials,
      reading: !vault.isOwner,
    );
    await _session.exclusive(
      () => writeSyncSetup(ref.read(credentialStoreProvider), vault, setup),
      vault: vault,
    );
    _update(vaultId, (v) => v.copyWith(setup: setup));
    await syncNow(vaultId);
  }

  // ------------------------------------------------------------- members

  /// Adds the sender of [request] and returns the invitation to send back.
  /// [confirmedFingerprint] is the one compared with that person.
  Future<Invitation> addMember(
    String vaultId,
    JoinRequest request, {
    required String confirmedFingerprint,
    required TeamRole role,
  }) => _run(vaultId, (engine) async {
    await engine.addMember(
      request,
      confirmedFingerprint: confirmedFingerprint,
      role: role,
    );
    return Invitation.create(vaultId, engine.vault.pin);
  });

  /// The invitation for somebody who is already in the vault.
  Invitation invitation(String vaultId) =>
      Invitation.create(vaultId, _of(vaultId).vault!.pin);

  Future<void> changeRole(String vaultId, String memberId, TeamRole role) =>
      _run(vaultId, (engine) => engine.changeRole(memberId, role));

  Future<void> rename(String vaultId, String name) =>
      _run(vaultId, (engine) => engine.rename(name));

  /// Seals the key again for everyone (a member's copy was damaged).
  Future<void> sealAgain(String vaultId) =>
      _run(vaultId, (engine) => engine.sealAgain());

  Future<void> rotateKey(String vaultId) =>
      _run(vaultId, (engine) => engine.rotateKey());

  /// Keeps something of the app's own in the vault, for every member's
  /// device: an item whose [typeName] starts with `team_`, which nothing
  /// lists (SPEC §11.3). With [replaces], that item takes it over. This works
  /// in a vault [EditPolicy] has made read-only, but not for a viewer.
  Future<void> saveOwnItem(
    String vaultId, {
    required String typeName,
    required String title,
    required Map<String, Object?> fields,
    Item? replaces,
  }) => _run(vaultId, (engine) async {
    final vault = engine.vault;
    if (!typeName.startsWith('team_')) {
      throw ArgumentError.value(typeName, 'typeName', 'must start with team_');
    }
    if (!vault.canEdit) {
      throw VaultReadOnly(editBlockOf(vault, EditPolicy())!);
    }
    final fresh = vault.newTeamItem(
      typeName: typeName,
      title: title,
      extraFields: fields,
    );
    await vault.putItem(
      replaces == null
          ? fresh
          : Item(
              id: replaces.id,
              typeName: typeName,
              title: title,
              createdAt: replaces.createdAt,
              updatedAt: fresh.updatedAt,
              rev: replaces.rev,
              deviceId: replaces.deviceId,
              unknownFields: {...replaces.unknownFields, ...fields},
            ),
    );
    await engine.sync();
  });

  /// Removes [memberId] and returns the items that were in the vault then:
  /// that person may have a copy of each. [RemovalUnconfirmed] means the
  /// storage didn't answer; it isn't done until a later sync says so.
  Future<List<Item>> removeMember(String vaultId, String memberId) =>
      _run(vaultId, (engine) async {
        final exposed = VaultIndex(await engine.vault.loadAll()).all;
        await engine.removeMembers({memberId});
        return exposed;
      });

  /// Deletes this device's copy of the vault. The vault itself, and this
  /// person's place in it, stay as they are, and it can be downloaded again.
  Future<void> removeFromDevice(String vaultId) async {
    _soon.remove(vaultId)?.cancel();
    await _running[vaultId];
    if (_unlocked == null) throw StateError('The vault is locked');
    _session.detach(vaultId);
    _seen.remove(vaultId);
    await _erase(vaultId);
    state = [
      for (final v in state)
        v.vaultId == vaultId
            ? TeamVaultState(
                vaultId: v.vaultId,
                name: v.name,
                problem: const TeamProblem(TeamProblemKind.notHere),
              )
            : v,
    ];
  }

  /// [removeFromDevice], and takes the vault out of the personal vault's
  /// list on every device: for somebody who was removed from it.
  Future<void> forget(String vaultId) async {
    await removeFromDevice(vaultId);
    final session = _unlocked!;
    for (final item in session.vaults.first.index.teamItems) {
      if (item.typeName != TeamItems.vaultType) continue;
      try {
        if (TeamLink.of(item).vaultId != vaultId) continue;
      } on VaultFormatException {
        continue;
      }
      await _session.exclusive(
        () => session.personal.delete(item.id, TombstoneKind.item),
      );
    }
    await _session.reload();
    state = [
      for (final v in state)
        if (v.vaultId != vaultId) v,
    ];
  }

  Future<void> _erase(String vaultId) => eraseTeamVault(
    Directory('${ref.read(teamVaultsDirProvider).path}/$vaultId'),
    ref.read(credentialStoreProvider),
  );
}

/// Deletes the team vault in [root] from this device, with its sync state,
/// pin, journal and storage keys.
Future<void> eraseTeamVault(Directory root, CredentialStore credentials) async {
  final vaultId = root.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
  for (final folder in [root, ...VaultSessionNotifier.workFolders(root)]) {
    if (folder.existsSync()) await folder.delete(recursive: true);
  }
  for (final suffix in ['.pin.json', '.rotation']) {
    final file = File('${root.path}$suffix');
    if (file.existsSync()) await file.delete();
  }
  try {
    await credentials.delete(SyncSetupNotifier.credentialKey(vaultId));
  } on Object {
    // Stored under an id nothing uses any more.
  }
}

final teamVaultsProvider = NotifierProvider<TeamVaults, List<TeamVaultState>>(
  TeamVaults.new,
);

/// Syncs the vault in front now.
void syncFrontNow(WidgetRef ref) {
  final session = ref.read(vaultSessionProvider);
  if (session is Unlocked && !session.front.isPersonal) {
    ref.read(teamVaultsProvider.notifier).syncNow(session.front.id);
  } else {
    ref.read(syncControllerProvider.notifier).syncNow();
  }
}

/// The sync status of the vault in front, for the status chip.
final frontSyncStatusProvider = Provider<SyncStatus>((ref) {
  final front = ref.watch(
    vaultSessionProvider.select(
      (s) => s is Unlocked && !s.front.isPersonal ? s.front.id : null,
    ),
  );
  if (front == null) return ref.watch(syncControllerProvider);
  return ref
          .watch(teamVaultsProvider)
          .where((v) => v.vaultId == front)
          .firstOrNull
          ?.status ??
      const SyncOff();
});
