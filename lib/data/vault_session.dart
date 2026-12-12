import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault_core/vault_core.dart';

import '../services/biometric_key_store.dart';
import 'providers.dart';

/// Where the app is with its vault. Drives routing: no vault → create,
/// locked → unlock, unlocked → the vault.
sealed class VaultSession {
  const VaultSession();
}

/// No vault on this device yet.
final class NoVault extends VaultSession {
  const NoVault();
}

/// A vault exists and is locked.
final class Locked extends VaultSession {
  const Locked(this.store, this.header);

  final VaultStore store;

  /// The plaintext `vault.json`, or `null` if it can't be parsed (unlocking
  /// will then report the problem).
  final VaultHeader? header;

  static Locked of(VaultStore store) {
    VaultHeader? header;
    try {
      header = store.readHeaderSync();
    } on Object {
      header = null;
    }
    return Locked(store, header);
  }
}

/// One open vault, with its decrypted contents.
@immutable
class VaultEntry {
  const VaultEntry(this.vault, this.index, {this.name});

  final OpenVault vault;
  final VaultIndex index;

  /// A team vault's name; null for the personal vault.
  final String? name;

  String get id => vault.vaultId;
  bool get isPersonal => vault is Vault;
}

/// The personal vault is open, and maybe team vaults with it. One of them
/// is in front: [vault] and [index] are what the screens show and edit.
final class Unlocked extends VaultSession {
  Unlocked(Vault personal, VaultIndex index)
    : this.of([VaultEntry(personal, index)], personal.vaultId);

  Unlocked.of(List<VaultEntry> vaults, String frontId)
    : vaults = List.unmodifiable(vaults),
      front = vaults.firstWhere((v) => v.id == frontId);

  /// Every open vault, the personal one first.
  final List<VaultEntry> vaults;
  final VaultEntry front;

  OpenVault get vault => front.vault;
  VaultIndex get index => front.index;

  /// The personal vault: what the password, the recovery key, biometrics
  /// and Settings are about, whatever is in front.
  Vault get personal => vaults.first.vault as Vault;

  VaultEntry? entry(String vaultId) =>
      vaults.where((v) => v.id == vaultId).firstOrNull;

  /// The vault that has the item [itemId]. The personal vault comes first:
  /// an id in a team vault was chosen by somebody else.
  VaultEntry? entryWithItem(String itemId) =>
      vaults.where((v) => v.index.items.containsKey(itemId)).firstOrNull;
}

/// The vault in front can't be edited. The reason is meant for the user.
class VaultReadOnly implements Exception {
  const VaultReadOnly(this.reason);

  final String reason;

  @override
  String toString() => 'VaultReadOnly: $reason';
}

/// A move copied the item, then found it had been edited: it is now in both
/// vaults, and the original has the newer version.
class ItemChangedMeanwhile implements Exception {
  const ItemChangedMeanwhile();

  @override
  String toString() => 'ItemChangedMeanwhile';
}

/// Why [vault] can't be edited, or null when it can.
String? editBlockOf(OpenVault vault, EditPolicy policy) => switch (vault) {
  TeamVault(canEdit: false) =>
    'You’re a viewer in this vault. An owner can change that.',
  final TeamVault team => policy.readOnlyReason(team),
  _ => null,
};

/// [editBlockOf] for the open vault with this id.
final editBlockProvider = Provider.family<String?, String>((ref, vaultId) {
  final session = ref.watch(vaultSessionProvider);
  final vault = session is Unlocked ? session.entry(vaultId)?.vault : null;
  final policy = ref.watch(editPolicyProvider);
  void changed() => ref.invalidateSelf();
  policy.addListener(changed);
  ref.onDispose(() => policy.removeListener(changed));
  return vault == null ? null : editBlockOf(vault, policy);
});

/// [editBlockProvider] for the vault in front.
final frontEditBlockProvider = Provider<String?>((ref) {
  final front = ref.watch(
    vaultSessionProvider.select((s) => s is Unlocked ? s.front.id : null),
  );
  return front == null ? null : ref.watch(editBlockProvider(front));
});

/// Finds the vault on this device: the first folder under [vaultsDir],
/// named after its vault id, that holds a `vault.json`. Working folders
/// next to it (`.sync`, `.adopting`, `.erasing`) are skipped. One personal
/// vault per device; team vaults live in their own folder, because released
/// versions open whatever comes first here (ADR-0008).
VaultStore? findVault(Directory vaultsDir) {
  if (!vaultsDir.existsSync()) return null;
  final folders =
      vaultsDir
          .listSync()
          .whereType<Directory>()
          .where(
            (d) => isCanonicalUuid(
              d.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
            ),
          )
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final folder in folders) {
    final store = VaultStore(folder);
    if (store.exists) return store;
  }
  return null;
}

/// The vault session: create, unlock, lock and reload.
class VaultSessionNotifier extends Notifier<VaultSession> {
  @override
  VaultSession build() {
    final store = findVault(ref.read(vaultsDirProvider));
    return store == null ? const NoVault() : Locked.of(store);
  }

  /// Looks for a vault on disk again (after joining one from a bucket).
  void findOnDisk() {
    final store = findVault(ref.read(vaultsDirProvider));
    state = store == null ? const NoVault() : Locked.of(store);
  }

  VaultCrypto get _crypto => ref.read(cryptoProvider);
  String get _deviceId => ref.read(deviceIdProvider);
  DateTime Function() get _now => ref.read(clockProvider);

  /// Creates the vault and leaves it unlocked. Returns the recovery key,
  /// which the caller shows once (design frame D02) and then disposes.
  Future<RecoveryKey> create(String password) async {
    final vaultId = VaultKeys.uuidV4(_crypto);
    final store = VaultStore(
      Directory('${ref.read(vaultsDirProvider).path}/$vaultId'),
    );
    final (vault, recoveryKey) = await Vault.create(
      crypto: _crypto,
      store: store,
      password: password,
      deviceId: _deviceId,
      now: _now,
      vaultId: vaultId,
      opsLimit: ref.read(kdfOpsLimitProvider),
      memLimit: ref.read(kdfMemLimitProvider),
    );
    await _open(vault);
    return recoveryKey;
  }

  /// Unlocks with the master password. Throws [WrongPassword] or
  /// [VaultKeyMismatch]; the session stays locked.
  Future<void> unlock(String password) async {
    final vault = await Vault.unlock(
      crypto: _crypto,
      store: _lockedStore,
      password: password,
      deviceId: _deviceId,
      now: _now,
    );
    await _open(vault);
  }

  /// Unlocks with the recovery key as typed. Throws
  /// [RecoveryKeyFormatException] for a typo, [WrongRecoveryKey] for
  /// another vault's key.
  Future<void> unlockWithRecovery(String typed) async {
    final recoveryKey = RecoveryKey.parse(_crypto, typed);
    try {
      final vault = await Vault.unlockWithRecovery(
        crypto: _crypto,
        store: _lockedStore,
        recoveryKey: recoveryKey,
        deviceId: _deviceId,
        now: _now,
      );
      await _open(vault);
    } finally {
      recoveryKey.dispose();
    }
  }

  BiometricKeyStore get _biometric => ref.read(biometricKeyStoreProvider);

  /// Unlocks with the vault key kept behind biometrics (SPEC §9.1). Returns
  /// false if the user cancelled the prompt. Throws [BiometricKeyGone] when
  /// the key is gone or no longer matches the vault (rotated elsewhere); the
  /// stored key is deleted then, and the password is the way in.
  Future<bool> unlockWithBiometrics({required String reason}) async {
    final store = _lockedStore;
    final vaultId = switch (state) {
      Locked(:final header?) => header.vaultId,
      _ => throw const BiometricKeyGone(),
    };
    final Uint8List? bytes;
    try {
      bytes = await _biometric.read(vaultId, reason: reason);
    } on BiometricKeyGone {
      await _forgetBiometricKey(vaultId);
      rethrow;
    }
    if (bytes == null) return false;
    final key = _crypto.keyFromBytes(bytes);
    bytes.fillRange(0, bytes.length, 0);
    final Vault vault;
    try {
      vault = await Vault.unlockWithKey(
        crypto: _crypto,
        store: store,
        vaultKey: key,
        deviceId: _deviceId,
        now: _now,
      );
    } on VaultKeyMismatch {
      await _forgetBiometricKey(vaultId);
      throw const BiometricKeyGone();
    }
    await _open(vault);
    return true;
  }

  /// Keeps the vault key on this device behind biometrics, so it can be
  /// unlocked without the password. Returns false if the user cancelled the
  /// prompt (Android asks before storing). Throws [BiometricKeyUnavailable].
  Future<bool> enableBiometricUnlock({required String reason}) async {
    final vault = _personal;
    final bytes = vault.withVaultKeyBytes(Uint8List.fromList);
    try {
      return await _biometric.save(vault.vaultId, bytes, reason: reason);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
      ref.read(_biometricRevision.notifier).bump();
    }
  }

  /// Deletes the key kept behind biometrics.
  Future<void> disableBiometricUnlock() =>
      _forgetBiometricKey(_personal.vaultId);

  Future<void> _forgetBiometricKey(String vaultId) async {
    try {
      await _biometric.delete(vaultId);
    } finally {
      ref.read(_biometricRevision.notifier).bump();
    }
  }

  /// Swaps in the vault [adopt] reopens under a new key (a rotation done on
  /// another device), under the write lock. A key kept behind biometrics
  /// is the old one, so it's deleted (SPEC §9.1).
  Future<KeyAdoption> adoptKey(
    Future<KeyAdoption> Function(Vault current) adopt,
  ) => exclusive(() async {
    final current = _personal;
    final adoption = await adopt(current);
    await _forgetBiometricKey(current.vaultId);
    await _open(adoption.vault);
    return adoption;
  });

  /// Whether [password] is the current master password. Runs Argon2id, so
  /// it takes as long as an unlock.
  Future<bool> checkPassword(String password) async {
    try {
      final key = await VaultKeys.unlockWithPassword(
        _crypto,
        _personal.header,
        password,
      );
      key.dispose();
      return true;
    } on WrongPassword {
      return false;
    }
  }

  /// Sets a new master password. Writes `vault.json` only. A key kept
  /// behind biometrics is deleted (SPEC §9.1): the user turns it on again.
  Future<void> changePassword(String newPassword) => exclusive(() async {
    final vault = _personal;
    await vault.changePassword(newPassword);
    await _forgetBiometricKey(vault.vaultId);
  });

  final _writing = <String, Future<void>>{};

  /// Runs [action] once no other write to [vault] (the personal one unless
  /// given) is running, so an edit and a sync never touch its files at the
  /// same time. Vaults don't wait for each other. When nothing is running
  /// it starts at once, in the caller's zone.
  Future<T> exclusive<T>(
    Future<T> Function() action, {
    OpenVault? vault,
  }) async {
    final key = (vault ?? _personal).vaultId;
    for (var running = _writing[key]; running != null;) {
      await running;
      running = _writing[key];
    }
    final done = Completer<void>();
    _writing[key] = done.future;
    try {
      return await action();
    } finally {
      unawaited(_writing.remove(key));
      done.complete();
    }
  }

  /// Runs a user's change on the vault that is in front now, whatever is in
  /// front when it gets its turn, and refreshes that vault's index. Throws
  /// [VaultReadOnly] before anything is written when it can't be edited.
  Future<T> _change<T>(
    Future<T> Function(OpenVault vault, VaultIndex index) action,
  ) async {
    final entry = _unlocked.front;
    if (editBlockOf(entry.vault, ref.read(editPolicyProvider))
        case final reason?) {
      throw VaultReadOnly(reason);
    }
    return exclusive(() async {
      final index = _unlocked.entry(entry.id)?.index;
      if (index == null) throw StateError('The vault was closed');
      final result = await action(entry.vault, index);
      await reload(entry.vault);
      return result;
    }, vault: entry.vault);
  }

  /// Opens a team vault next to the personal one.
  Future<void> attach(TeamVault vault) => _open(vault);

  /// Closes a team vault: it was removed from this device.
  void detach(String vaultId) {
    final current = state;
    if (current is! Unlocked) return;
    final entry = current.entry(vaultId);
    if (entry == null || entry.isPersonal) return;
    entry.vault.lock();
    final rest = [
      for (final v in current.vaults)
        if (v.id != vaultId) v,
    ];
    state = Unlocked.of(
      rest,
      current.front.id == vaultId ? rest.first.id : current.front.id,
    );
  }

  /// Puts the open vault [vaultId] in front.
  void show(String vaultId) {
    final current = state;
    if (current is! Unlocked || current.entry(vaultId) == null) return;
    if (current.front.id == vaultId) return;
    ref.read(clipboardGuardProvider).clearNow();
    state = Unlocked.of(current.vaults, vaultId);
  }

  /// Rotates the vault key (SPEC §9): every item, app, organization,
  /// tombstone and file is re-encrypted under a new key, with a new
  /// recovery key, which is returned for the caller to show once and
  /// dispose. Needs the master password. Other synced devices pause until
  /// they adopt the new key.
  Future<RecoveryKey> rotateVaultKey(String password) => exclusive(() async {
    final vault = _personal;
    final recoveryKey = await vault.rotateVaultKey(password);
    // The stored key is the old one now (SPEC §9.1).
    await _forgetBiometricKey(vault.vaultId);
    await _open(vault);
    return recoveryKey;
  });

  /// The new recovery key of a rotation that was interrupted and finished
  /// by this unlock, handed over once (null almost always).
  RecoveryKey? takePendingRecoveryKey() => switch (state) {
    Unlocked(:final personal) => personal.takePendingRecoveryKey(),
    _ => null,
  };

  /// Issues a new recovery key; the old one stops working. Writes
  /// `vault.json` only. The caller shows the key once and disposes it.
  Future<RecoveryKey> replaceRecoveryKey() => exclusive(() async {
    return _personal.replaceRecoveryKey();
  });

  Unlocked get _unlocked => switch (state) {
    final Unlocked unlocked => unlocked,
    _ => throw StateError('The vault is locked'),
  };

  Vault get _personal => _unlocked.personal;
  OpenVault get _vault => _unlocked.vault;

  /// A new, unsaved item of [type] (fresh id, this device).
  Item newItem(ItemType type, String title) =>
      _vault.newItem(type: type, title: title);

  /// Saves [item] and refreshes the index. Returns it as stored.
  Future<Item> saveItem(Item item) => _change((vault, index) async {
    final saved = await vault.putItem(item);
    return saved;
  });

  /// Deletes the item [id] (a tombstone, so other devices delete it too)
  /// and refreshes the index.
  Future<void> deleteItem(String id) => _change((vault, index) async {
    await vault.delete(id, TombstoneKind.item);
  });

  /// A new, unsaved app (fresh id, this device).
  AppRecord newApp(String name) => _vault.newApp(name: name);

  /// Saves [app] and refreshes the index. Returns it as stored.
  Future<AppRecord> saveApp(AppRecord app) => _change((vault, index) async {
    final saved = await vault.putApp(app);
    return saved;
  });

  /// Saves every app in [apps] (an organization renamed across its apps)
  /// and refreshes the index once.
  Future<void> saveApps(Iterable<AppRecord> apps) =>
      _change((vault, index) async {
        for (final app in apps) {
          await vault.putApp(app);
        }
      });

  /// Deletes the app [id]. Its items stay, grouped under "No app".
  Future<void> deleteApp(String id) => _change((vault, index) async {
    await vault.delete(id, TombstoneKind.app);
  });

  /// A new, unsaved organization (fresh id, this device).
  OrganizationRecord newOrganization(String name, {String? notes}) =>
      _vault.newOrganization(name: name, notes: notes);

  /// Saves [org] and refreshes the index. Returns it as stored.
  Future<OrganizationRecord> saveOrganization(OrganizationRecord org) =>
      _change((vault, index) async {
        final saved = await vault.putOrganization(org);
        return saved;
      });

  /// Sets the notes of the organization [name] ('' clears them), as
  /// [organizationNotes] reads them: on its oldest record, made when it has
  /// none. Other records with the name have their notes cleared, since
  /// they were shown as part of this one. Throws [StateError] before
  /// writing anything when a record has a newer schema.
  Future<void> setOrganizationNotes(String name, String notes) =>
      _change((vault, index) async {
        final records = _recordsOf(index, name);
        if (records.any((org) => org.isReadOnly)) {
          throw StateError('An organization record is read-only');
        }
        if (records.isEmpty) {
          if (notes.trim().isEmpty) return;
          await vault.putOrganization(
            vault.newOrganization(name: name, notes: notes),
          );
        } else {
          final [first, ...others] = records;
          if (first.notes != notes.trim()) {
            await vault.putOrganization(first.copyWith(notes: notes));
          }
          for (final other in others) {
            if (other.notes != null) {
              await vault.putOrganization(other.copyWith(notes: ''));
            }
          }
        }
      });

  /// Renames the organization [from] to [to] (SPEC §6.7): every record
  /// named [from] (or a new one, when there is none) and every app that
  /// names it. Throws [StateError] before writing anything when a record
  /// has a newer schema and can't be rewritten.
  Future<void> renameOrganization(String from, String to) =>
      _change((vault, index) async {
        final records = [
          for (final org in index.organizationRecords.values)
            if (org.name == from) org,
        ];
        if (records.any((org) => org.isReadOnly)) {
          throw StateError('An organization record is read-only');
        }
        if (records.isEmpty) {
          await vault.putOrganization(vault.newOrganization(name: to));
        }
        for (final org in records) {
          await vault.putOrganization(org.copyWith(name: to));
        }
        for (final app in index.apps.values) {
          if (app.organization == from) {
            await vault.putApp(app.copyWith(organization: to));
          }
        }
      });

  /// Deletes the organization [name] (SPEC §6.7): tombstones every record
  /// with that name and clears it on every app that names it. The apps
  /// and their items stay.
  Future<void> deleteOrganization(String name) => _change((vault, index) async {
    for (final org in index.organizationRecords.values) {
      if (org.name == name) {
        await vault.delete(org.id, TombstoneKind.organization);
      }
    }
    for (final app in index.apps.values) {
      if (app.organization == name) {
        await vault.putApp(app.copyWith(organization: ''));
      }
    }
  });

  /// Copies the item [itemId] from the vault [from] to the vault [to], with
  /// its files and its app, and returns the copy's id. Everything gets a new
  /// id there; an app with the same name and organization is used again.
  ///
  /// With [move], the original is deleted once the copy is saved. So a
  /// failure can leave it in both vaults, never in neither. The original's
  /// encrypted copies may stay in its storage's history.
  ///
  /// Throws [VaultReadOnly], or [StateError] for an item with an unresolved
  /// conflict: which of its versions is meant isn't known.
  Future<String> copyItem(
    String itemId, {
    required String from,
    required String to,
    bool move = false,
  }) async {
    final policy = ref.read(editPolicyProvider);
    final source = _unlocked.entry(from)!.vault;
    final target = _unlocked.entry(to)!.vault;
    if (from == to) throw ArgumentError.value(to, 'to', 'the same vault');
    for (final vault in [target, if (move) source]) {
      if (editBlockOf(vault, policy) case final reason?) {
        throw VaultReadOnly(reason);
      }
    }
    // Read everything first: a damaged file stops this before any write.
    final (item, app, files) = await exclusive(() async {
      final item = await source.readItem(itemId);
      if (item == null) throw StateError('The item is gone');
      if (item.conflict != null) throw StateError('Resolve the conflict first');
      return (
        item,
        _unlocked.entry(from)?.index.apps[item.appId],
        [for (final a in item.attachments) await source.readAttachment(a)],
      );
    }, vault: source);

    final copy = await exclusive(() async {
      final apps = _unlocked.entry(to)!.index.apps.values;
      String? appId;
      if (app != null) {
        appId = apps
            .where(
              (a) => a.name == app.name && a.organization == app.organization,
            )
            .firstOrNull
            ?.id;
        appId ??= (await target.putApp(
          target.newApp(
            name: app.name,
            organization: app.organization,
            kindName: app.kindName,
            colorName: app.colorName,
            bundleIds: app.bundleIds,
            packageNames: app.packageNames,
            identifiers: app.identifiers,
            notes: app.notes,
          ),
        )).id;
      }
      final fresh = target.newItem(
        type: ItemType.genericSecret,
        title: item.title,
      );
      final saved = await target.putItem(
        Item(
          id: fresh.id,
          typeName: item.typeName,
          title: item.title,
          appId: appId,
          platform: item.platform,
          environment: item.environment,
          tags: item.tags,
          fields: item.fields,
          attachments: [
            for (final (i, a) in item.attachments.indexed)
              await target.addAttachment(
                files[i],
                filename: a.filename,
                mime: a.mime,
              ),
          ],
          expiresAt: item.expiresAt,
          expiresSource: item.expiresSource,
          notes: item.notes,
          createdAt: item.createdAt,
          updatedAt: fresh.updatedAt,
          rev: fresh.rev,
          deviceId: fresh.deviceId,
          unknownFields: item.unknownFields,
        ),
      );
      await reload(target);
      return saved.id;
    }, vault: target);

    if (move) {
      await exclusive(() async {
        // Edited meanwhile: the copy is older, so the original stays.
        final now = await source.readItem(itemId);
        if (now?.rev != item.rev) throw const ItemChangedMeanwhile();
        await source.delete(itemId, TombstoneKind.item);
        await reload(source);
      }, vault: source);
    }
    return copy;
  }

  /// Re-reads [vault] (the personal one unless given) after a write, so the
  /// index matches the disk.
  Future<void> reload([OpenVault? vault]) async {
    final current = state;
    if (current is! Unlocked) return;
    final target = vault ?? current.personal;
    if (current.entry(target.vaultId) == null) return;
    await _open(target);
  }

  /// Wipes the vault key, drops every decrypted record and takes any copied
  /// secret off the clipboard.
  void lock() {
    final current = state;
    if (current is! Unlocked) return;
    ref.read(clipboardGuardProvider).clearNow();
    for (final entry in current.vaults) {
      entry.vault.lock();
    }
    state = Locked(current.personal.store, current.personal.header);
  }

  /// Deletes the locked vault from this device, for when neither the
  /// master password nor the recovery key is left and nothing can open it.
  /// Goes with it: its working folders (`.sync`, which holds the storage
  /// settings, and `.adopting`) and the key behind biometrics. Afterwards
  /// there is no vault, so the app goes to create. Nothing in a bucket is
  /// touched; [StartOver] clears what the rest of the app kept for it.
  ///
  /// The folder is renamed out of [findVault]'s sight first, so a crash
  /// half way through never leaves a vault that is partly there.
  Future<void> eraseLocked() async {
    final store = _lockedStore;
    final root = store.root;
    final vaultId = root.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
    final doomed = Directory('${root.path}.erasing');
    if (doomed.existsSync()) await doomed.delete(recursive: true);
    await root.rename(doomed.path);
    try {
      try {
        await _forgetBiometricKey(vaultId);
      } on Object {
        // The vault it opened is gone; nothing can use it.
      }
      for (final folder in [doomed, ...workFolders(root)]) {
        if (folder.existsSync()) await folder.delete(recursive: true);
      }
    } finally {
      state = const NoVault();
    }
  }

  /// The folders kept next to the vault at [root] while it syncs or adopts
  /// a rotated key.
  static List<Directory> workFolders(Directory root) => [
    Directory('${root.path}.sync'),
    Directory('${root.path}.adopting'),
  ];

  VaultStore get _lockedStore => switch (state) {
    Locked(:final store) => store,
    _ => throw StateError('No locked vault to open'),
  };

  /// Reads [vault] and puts it in the session: the personal vault opens it,
  /// a team vault joins it. What is in front stays there.
  Future<void> _open(OpenVault vault) async {
    final index = VaultIndex(await vault.loadAll());
    final entry = VaultEntry(
      vault,
      index,
      name: vault is TeamVault ? vault.names?.vault : null,
    );
    final current = state;
    if (current is! Unlocked) {
      if (vault is! Vault) throw StateError('The vault is locked');
      state = Unlocked.of([entry], vault.vaultId);
      return;
    }
    state = Unlocked.of([
      for (final v in current.vaults) v.id == entry.id ? entry : v,
      if (current.entry(entry.id) == null) entry,
    ], current.front.id);
  }
}

/// The records of the organization [name], oldest first (then by id).
List<OrganizationRecord> _recordsOf(VaultIndex index, String name) =>
    [
      for (final org in index.organizationRecords.values)
        if (org.name == name) org,
    ]..sort((a, b) {
      final byAge = a.createdAt.compareTo(b.createdAt);
      return byAge != 0 ? byAge : a.id.compareTo(b.id);
    });

/// The notes of the organization [name]: those of its records (records
/// with the same name are one organization, SPEC §6.7, each keeping its
/// own note), oldest first, a blank line between. Null when none has any.
String? organizationNotes(VaultIndex index, String name) {
  final notes = [
    for (final org in _recordsOf(index, name))
      if (org.notes case final notes? when notes.trim().isNotEmpty) notes,
  ];
  return notes.isEmpty ? null : notes.join('\n\n');
}

final vaultSessionProvider =
    NotifierProvider<VaultSessionNotifier, VaultSession>(
      VaultSessionNotifier.new,
    );

/// What Settings shows about the open vault, read from `vault.json`: its
/// id, its folder and the cost of its key derivation. No key material.
class VaultFacts {
  const VaultFacts({
    required this.vaultId,
    required this.folder,
    required this.kdfOpsLimit,
    required this.kdfMemLimit,
  });

  factory VaultFacts.of(Vault vault) => VaultFacts(
    vaultId: vault.vaultId,
    folder: vault.store.root.path,
    kdfOpsLimit: vault.header.kdf.opsLimit,
    kdfMemLimit: vault.header.kdf.memLimit,
  );

  final String vaultId;
  final String folder;
  final int kdfOpsLimit;
  final int kdfMemLimit;

  Map<String, Object?> toJson() => {
    'vault_id': vaultId,
    'folder': folder,
    'kdf_ops_limit': kdfOpsLimit,
    'kdf_mem_limit': kdfMemLimit,
  };

  factory VaultFacts.fromJson(Map<String, Object?> json) => VaultFacts(
    vaultId: json['vault_id']! as String,
    folder: json['folder']! as String,
    kdfOpsLimit: json['kdf_ops_limit']! as int,
    kdfMemLimit: json['kdf_mem_limit']! as int,
  );

  @override
  bool operator ==(Object other) =>
      other is VaultFacts &&
      other.vaultId == vaultId &&
      other.folder == folder &&
      other.kdfOpsLimit == kdfOpsLimit &&
      other.kdfMemLimit == kdfMemLimit;

  @override
  int get hashCode => Object.hash(vaultId, folder, kdfOpsLimit, kdfMemLimit);
}

/// The open vault's facts; null while it's locked.
final vaultFactsProvider = Provider<VaultFacts?>(
  (ref) => switch (ref.watch(vaultSessionProvider)) {
    Unlocked(:final personal) => VaultFacts.of(personal),
    _ => null,
  },
);

/// What Settings asks of the open vault. In the main window it is the
/// session itself; macOS's Settings window, which runs apart from the
/// vault, sends each call to the main window.
abstract interface class VaultActions {
  /// Whether [password] is the master password. Never changes anything.
  Future<bool> checkPassword(String password);

  Future<void> changePassword(String newPassword);

  /// A new recovery key; the old one stops working.
  Future<RecoveryKey> replaceRecoveryKey();

  /// Re-encrypts the vault under a new key (SPEC §9); its recovery key.
  Future<RecoveryKey> rotateVaultKey(String password);

  /// Keeps the vault key behind biometrics. False if the user cancelled.
  /// Throws [BiometricKeyUnavailable].
  Future<bool> enableBiometricUnlock({required String reason});

  Future<void> disableBiometricUnlock();
}

/// [VaultActions] on this window's session.
class SessionVaultActions implements VaultActions {
  const SessionVaultActions(this._ref);

  final Ref _ref;

  VaultSessionNotifier get _session => _ref.read(vaultSessionProvider.notifier);

  @override
  Future<bool> checkPassword(String password) =>
      _session.checkPassword(password);

  @override
  Future<void> changePassword(String newPassword) =>
      _session.changePassword(newPassword);

  @override
  Future<RecoveryKey> replaceRecoveryKey() => _session.replaceRecoveryKey();

  @override
  Future<RecoveryKey> rotateVaultKey(String password) =>
      _session.rotateVaultKey(password);

  @override
  Future<bool> enableBiometricUnlock({required String reason}) =>
      _session.enableBiometricUnlock(reason: reason);

  @override
  Future<void> disableBiometricUnlock() => _session.disableBiometricUnlock();
}

final vaultActionsProvider = Provider<VaultActions>(SessionVaultActions.new);

/// Device-bound unlock for this device's vault: what the device offers and
/// whether the vault key is stored behind it.
class BiometricUnlock {
  const BiometricUnlock(
    this.biometry, {
    this.unavailable,
    required this.enabled,
    required this.storable,
  });

  /// Null when the device has no biometrics.
  final Biometry? biometry;

  /// Why [biometry] can't be used right now (nothing enrolled, a MacBook's
  /// lid closed), or null when it can.
  final BiometryUnavailable? unavailable;

  /// Whether the vault key is stored behind [biometry].
  final bool enabled;

  /// False when the device has biometrics but this build can't keep a key
  /// behind them (a macOS build without the keychain entitlement).
  final bool storable;

  bool get available => biometry != null;

  /// Whether unlocking with [biometry] can be offered right now.
  bool get usable => enabled && unavailable == null;
}

/// Bumped when the stored key changes, so [biometricUnlockProvider] asks
/// the key store again.
class _Revision extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

final _biometricRevision = NotifierProvider<_Revision, int>(_Revision.new);

final biometricUnlockProvider = FutureProvider<BiometricUnlock>((ref) async {
  ref.watch(_biometricRevision);
  final store = ref.watch(biometricKeyStoreProvider);
  final vaultId = ref.watch(
    vaultSessionProvider.select(
      (s) => switch (s) {
        Locked(:final header) => header?.vaultId,
        Unlocked(:final personal) => personal.vaultId,
        NoVault() => null,
      },
    ),
  );
  final state = await store.biometry();
  final storable = state != null && await store.canStore();
  final enabled = storable && vaultId != null && await store.has(vaultId);
  return BiometricUnlock(
    state?.kind,
    unavailable: state?.unavailable,
    enabled: enabled,
    storable: storable,
  );
});

/// The recovery key of a vault created moments ago, held until the user
/// confirms they saved it (design frame D02), then disposed.
class PendingRecoveryKey extends Notifier<RecoveryKey?> {
  @override
  RecoveryKey? build() => null;

  void hold(RecoveryKey key) {
    state?.dispose();
    state = key;
  }

  /// The user saved it: wipe it from memory for good.
  void confirmSaved() {
    state?.dispose();
    state = null;
  }
}

final pendingRecoveryKeyProvider =
    NotifierProvider<PendingRecoveryKey, RecoveryKey?>(PendingRecoveryKey.new);

/// Set after unlocking with the recovery key: the user must choose a new
/// master password before the vault opens (design frame D00, recovery).
class PasswordResetPending extends Notifier<bool> {
  @override
  bool build() => false;

  void require() => state = true;
  void done() => state = false;
}

final passwordResetPendingProvider =
    NotifierProvider<PasswordResetPending, bool>(PasswordResetPending.new);
