// Generates docs/format/vectors/: known-answer vectors for every primitive
// and a complete mini-vault, all from a fixed seed so the output never
// changes unless the format does.
//
//   cd packages/vault_core && dart run tool/gen_vectors.dart
//
// tools/vectorcheck (Go) verifies these independently; test/vectors_test.dart
// checks that this generator still reproduces the committed files.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vault_core/src/vault/reencrypt.dart';
import 'package:vault_core/vault_core.dart';

import 'gen_team_vectors.dart';

const password = 'correct horse battery staple';
const deviceId = '2530b979-e992-4aaf-8aac-52a2ce7abaf4';

Future<void> main(List<String> args) async {
  final out = Directory(
    args.isNotEmpty ? args.first : '../../docs/format/vectors',
  );
  await generate(out);
  stdout.writeln('Wrote ${out.path}');
}

Future<void> generate(Directory out) async {
  if (out.existsSync()) out.deleteSync(recursive: true);
  out.createSync(recursive: true);
  // Seeded randomness is exactly what reproducible vectors need.
  // ignore: invalid_use_of_visible_for_testing_member
  final crypto = await VaultCrypto.withFixedRandom(
    utf8.encode('devvault vectors v1'),
  );

  String hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  String keyHex(SecureKey k) => k.runUnlockedSync(hex);

  // --- Primitives -----------------------------------------------------------
  final salt = crypto.randomBytes(16);
  final argon = crypto.argon2id(
    password: KdfParams.passwordBytes(password),
    salt: salt,
    opsLimit: 3,
    memLimit: 64 * 1024 * 1024,
  );

  const vaultIdForKeys = '7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e';
  final recoveryKey = RecoveryKey.generate(crypto);
  final kek = crypto.hkdfSha256(
    ikm: recoveryKey.key,
    salt: VaultCrypto.utf8Bytes(vaultIdForKeys),
    info: VaultKeys.recoveryInfo,
  );

  final vk = crypto.randomKey();
  const objectId = '0d1c5e7a-2b3c-4d5e-8f60-718293a4b5c6';
  final envelopes = [
    for (final (type, text) in [
      (ObjectType.item, '{"schema":1}'),
      (ObjectType.blob, 'raw file bytes'),
    ])
      {
        'key': keyHex(vk),
        'vault_id': vaultIdForKeys,
        'object_id': objectId,
        'object_type': type.wireName,
        'plaintext_hex': hex(utf8.encode(text)),
        'envelope_hex': hex(
          Envelope.seal(
            crypto,
            slot: ObjectSlot(
              vaultId: vaultIdForKeys,
              objectId: objectId,
              type: type,
            ),
            key: vk,
            plaintext: Uint8List.fromList(utf8.encode(text)),
          ),
        ),
      },
  ];

  final hlcs = [
    Hlc(1759827600000, 0, deviceId),
    Hlc(1759827600000, 1, deviceId),
    Hlc(1759827600000, 1, 'ffffffff-ffff-4fff-bfff-ffffffffffff'),
    Hlc(1759827600001, 0, '00000000-0000-4000-8000-000000000000'),
  ].map((h) => h.toString()).toList();

  final vectors = {
    'about': 'DevVault format v1 test vectors. See docs/format/SPEC.md.',
    'argon2id': [
      {
        'password': password,
        'password_utf8_nfc_hex': hex(KdfParams.passwordBytes(password)),
        'salt_hex': hex(salt),
        'ops_limit': 3,
        'mem_limit': 64 * 1024 * 1024,
        'parallelism': 1,
        'key_hex': keyHex(argon),
      },
    ],
    'recovery_kek': [
      {
        'recovery_key_hex': keyHex(recoveryKey.key),
        'recovery_key_text': recoveryKey.toDisplayString(),
        'vault_id': vaultIdForKeys,
        'info': VaultKeys.recoveryInfo,
        'kek_hex': keyHex(kek),
      },
    ],
    'vk_id': [
      {
        'vk_hex': keyHex(vk),
        'message': VaultKeys.vkIdMessage,
        'vk_id': VaultKeys.vkId(crypto, vk),
      },
    ],
    'envelope': envelopes,
    'hlc_sorted': hlcs,
    'app_records': _appRecordVectors(),
    'organization_records': _organizationRecordVectors(),
    'rotated_records': _rotatedRecordVectors(crypto, vk, keyHex(vk)),
  };
  File('${out.path}/vectors.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(vectors)}\n',
  );

  // --- Mini-vault -----------------------------------------------------------
  var clock = DateTime.utc(2026, 10, 7, 9);
  DateTime now() => clock = clock.add(const Duration(minutes: 1));
  final vaultsDir = Directory('${out.path}/mini-vault')..createSync();

  // The vault id comes from the seeded randomness, so create it in a staging
  // folder and move it into place under its id.
  final staging = Directory('${vaultsDir.path}/staging');
  final (vault, miniRecovery) = await Vault.create(
    crypto: crypto,
    store: VaultStore(staging),
    password: password,
    deviceId: deviceId,
    now: now,
  );

  final app = await vault.putApp(
    AppRecord(
      id: vault.newId(),
      name: 'Kitchenly',
      bundleIds: const ['com.kitchenly.app'],
      packageNames: const ['com.kitchenly.app'],
      createdAt: clock,
      updatedAt: clock,
      rev: Hlc.zero(deviceId),
      deviceId: deviceId,
    ),
  );
  final p8 = utf8.encode(
    '-----BEGIN PRIVATE KEY-----\n'
    'MIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQgVEK5Tyt5r1rP0d1O\n'
    '-----END PRIVATE KEY-----\n',
  );
  final attachment = await vault.addAttachment(
    Uint8List.fromList(p8),
    filename: 'AuthKey_7X2K9QH4LM.p8',
    mime: 'application/pkcs8',
  );
  final apns = await vault.putItem(
    vault
        .newItem(
          type: ItemType.appleAuthKey,
          title: 'APNs key',
          fields: const {
            'key_id': ItemField(value: '7X2K9QH4LM', source: FieldSource.file),
            'team_id': ItemField(value: 'A1B2C3D4E5', source: FieldSource.user),
          },
        )
        .copyWith(
          appId: app.id,
          platform: 'ios',
          environment: 'production',
          tags: ['push'],
          attachments: [attachment],
        ),
  );
  final cert = await vault.putItem(
    vault
        .newItem(
          type: ItemType.genericSecret,
          title: 'Sentry DSN',
          fields: const {
            'value': ItemField(
              value: 'https://abc@o1.ingest.sentry.io/1',
              source: FieldSource.user,
              secret: true,
            ),
          },
        )
        .copyWith(
          expiresAt: DateTime.utc(2027, 3, 4),
          expiresSource: ExpirySource.user,
        ),
  );
  final doomed = await vault.putItem(
    vault.newItem(type: ItemType.genericSecret, title: 'Old token'),
  );
  await vault.delete(doomed.id, TombstoneKind.item);
  // An app that isn't a mobile app, for an organization (SPEC §6.2).
  final billing = await vault.putApp(
    vault.newApp(
      name: 'Billing API',
      organization: 'Acme Corp',
      kindName: AppKind.backend.wireName,
      identifiers: [
        AppIdentifier.of(IdentifierKind.domain, 'api.acme.example'),
        AppIdentifier.of(
          IdentifierKind.repository,
          'github.com/acme/billing-api',
        ),
        AppIdentifier.of(IdentifierKind.bundleId, 'com.acme.billing'),
      ],
      notes: _billingNotes,
    ),
  );
  // An organization without apps (SPEC §6.7). Acme Corp has no record: it
  // exists through Billing API's organization alone.
  final globex = await vault.putOrganization(
    vault.newOrganization(name: 'Globex', notes: _globexNotes),
  );
  // A secure note (SPEC §6.5): its Markdown body is its notes; no
  // attachment, no fields.
  final runbook = await vault.putItem(
    vault
        .newItem(type: ItemType.secureNote, title: 'Billing runbook')
        .copyWith(appId: billing.id, notes: _runbookNotes),
  );
  vault.lock();
  staging.renameSync('${vaultsDir.path}/${vault.vaultId}');

  final expected = {
    'password': password,
    'recovery_key_text': miniRecovery.toDisplayString(),
    'vault_id': vault.vaultId,
    'vk_id': vault.header.vkId,
    'items': {
      for (final item in [apns, cert, runbook])
        item.id: {
          'type': item.typeName,
          'title': item.title,
          'fields': {for (final f in item.fields.entries) f.key: f.value.value},
          'attachments': [
            for (final a in item.attachments)
              {'blob_id': a.blobId, 'filename': a.filename, 'sha256': a.sha256},
          ],
          'notes': item.notes,
        },
    },
    'apps': {app.id: app.name, billing.id: billing.name},
    // What every app record holds, as SPEC §6.2 reads it.
    'app_records': {
      for (final a in [app, billing])
        a.id: {
          'name': a.name,
          'organization': a.organization,
          'kind': a.kindName,
          'bundle_ids': a.bundleIds,
          'package_names': a.packageNames,
          'identifiers': [for (final i in a.identifiers) i.toJson()],
          'notes': a.notes,
        },
    },
    'organizations': {globex.id: globex.name},
    // What every organization record holds, as SPEC §6.7 reads it.
    'organization_records': {
      for (final o in [globex]) o.id: {'name': o.name, 'notes': o.notes},
    },
    'tombstones': [doomed.id],
  };
  File('${out.path}/mini-vault.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(expected)}\n',
  );

  // Team vaults (SPEC §11), from their own random stream.
  await generateTeam(out);
}

/// SPEC §9: records as they were, and what a rotation to the vault key
/// `vk_hex` makes of them. Every blob id changes, nothing else does.
List<Map<String, Object?>> _rotatedRecordVectors(
  VaultCrypto crypto,
  SecureKey vk,
  String vkHex,
) {
  Map<String, Object?> file(String id, String name) => {
    'blob_id': id,
    'filename': name,
    'mime': 'application/octet-stream',
    'size': 3,
    'sha256':
        '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81',
  };
  Map<String, Object?> item(
    int rev,
    List<Object?> attachments, {
    Map<String, Object?>? conflict,
  }) => {
    'schema': 1,
    'id': '3b9d2f61-5c0e-4a7b-9d18-6e2f4a1c8b70',
    'type': 'android_keystore',
    'title': 'Upload key',
    'app_id': null,
    'platform': null,
    'environment': null,
    'tags': <Object?>[],
    'fields': <String, Object?>{},
    'attachments': attachments,
    'expires_at': null,
    'expires_source': null,
    'notes': null,
    'created_at': '2026-10-07T09:00:00Z',
    'updated_at': '2026-10-07T09:00:00Z',
    'rev': Hlc(1759827600000, rev, deviceId).toString(),
    'device_id': deviceId,
    'conflict': conflict,
  };
  const current = 'a1f0c3d2-7b64-4e19-8c05-2d9e6f7a8b01';
  const lost = 'b2e1d4c3-8c75-4f2a-9d16-3eaf708b9c12';
  const icon = 'c3d2e5b4-9d86-4a3b-8e27-4fb0819cad23';
  final records = [
    (
      'An item with a file, in conflict with a version that has another',
      ObjectType.item,
      item(
        2,
        [file(current, 'upload.jks')],
        conflict: {
          'versions': [
            item(1, [file(lost, 'upload-old.jks')]),
          ],
          'deletions': <Object?>[],
        },
      ),
    ),
    (
      'An app with an icon',
      ObjectType.app,
      {
        'schema': 1,
        'id': '4cae3072-6d1f-4b8c-8e29-7f305b2d9c81',
        'name': 'Kitchenly',
        'bundle_ids': <Object?>[],
        'package_names': <Object?>[],
        'icon_blob_id': icon,
        'created_at': '2026-10-07T09:00:00Z',
        'updated_at': '2026-10-07T09:00:00Z',
        'rev': Hlc(1759827600000, 0, deviceId).toString(),
        'device_id': deviceId,
      },
    ),
  ];
  return [
    for (final (about, type, record) in records)
      {
        'about': about,
        'object_type': type.wireName,
        'vk_hex': vkHex,
        'record': record,
        'canonical': utf8.decode(
          encodeRecord(
            withBlobIds<SyncedRecord>(
              type == ObjectType.item
                  ? Item.fromJson(record)
                  : AppRecord.fromJson(record),
              (id) => blobIdAfterRotation(crypto, vk, id),
            ),
          ),
        ),
      },
  ];
}

/// A Markdown note on an app (SPEC §6.2).
const _billingNotes =
    '## Billing API\n'
    '\n'
    'Rotate the **Stripe** keys every *90 days*:\n'
    '\n'
    '1. Create the new key in the dashboard.\n'
    '2. Run `make rotate-keys`.\n'
    '\n'
    '```sh\n'
    'make deploy ENV=production\n'
    '```\n'
    '\n'
    'Runbook: [wiki](https://wiki.acme.example/billing)';

/// A Markdown note on an organization (SPEC §6.7).
const _globexNotes =
    '**Globex** pays net 30.\n'
    '\n'
    '- Invoices: billing@globex.example\n'
    '- Contract: [MSA](https://globex.example/msa)';

/// The body of a secure note (SPEC §6.5): Markdown, raw HTML and non-ASCII
/// text kept as typed.
const _runbookNotes =
    '# Billing runbook\n'
    '\n'
    '1. Page the on-call: `#billing-oncall`.\n'
    '2. <kbd>Ctrl</kbd>+<kbd>C</kbd> the failing job id.\n'
    '\n'
    '> Caf\u00e9 \u2014 \u65e5\u672c \u{1F511}';

/// SPEC §6.7: organization records as a writer might have stored them,
/// each with the exact bytes a conforming writer stores when it rewrites
/// the record unchanged (`canonical`).
List<Map<String, Object?>> _organizationRecordVectors() {
  Map<String, Object?> record(Map<String, Object?> fields) => {
    'schema': 1,
    'id': '183bd0a5-6f2e-4c1d-9a7b-2e4f6a8c0d1e',
    'name': 'Globex',
    'created_at': '2026-10-07T09:00:00Z',
    'updated_at': '2026-10-07T09:00:00Z',
    'rev': '001759827600000-00000-$deviceId',
    'device_id': deviceId,
    ...fields,
  };
  final cases = <(String, Map<String, Object?>)>[
    (
      'Written before notes existed: rewritten byte for byte.',
      record(const {}),
    ),
    (
      'Name and notes trimmed at both ends; Markdown kept as typed.',
      record({'name': '  Globex ', 'notes': '\n  $_globexNotes\n\n'}),
    ),
    (
      'Notes with raw HTML, an image and non-ASCII text: stored as text, '
          'nothing escaped that needn\'t be.',
      record({
        'notes':
            '<b>Not bold</b> & ![logo](https://globex.example/logo.png)\n'
            '\n'
            '> Caf\u00e9 \u2014 \u65e5\u672c \u{1F511}',
      }),
    ),
    ('Empty notes: left out.', record({'notes': ' \n\t '})),
    ('Null notes: left out.', record({'notes': null})),
    (
      'Fields this version does not know: kept as they are.',
      record({'notes': 'Net 30.', 'pinned': true}),
    ),
  ];
  return [
    for (final (about, json) in cases)
      {
        'about': about,
        'record': json,
        'canonical': utf8.decode(
          encodeRecord(OrganizationRecord.fromJson(json)),
        ),
      },
  ];
}

/// SPEC §6.2: app records as a writer might have stored them, each with
/// the exact bytes a conforming writer stores when it rewrites the record
/// unchanged (`canonical`, the plaintext of §6's "compact, keys sorted"),
/// and every identifier a reader shows, in order.
List<Map<String, Object?>> _appRecordVectors() {
  Map<String, Object?> record(Map<String, Object?> fields) => {
    'schema': 1,
    'id': 'faf3ad88-4000-4edb-a4a8-03ba341039cb',
    'name': 'Billing API',
    'bundle_ids': <String>[],
    'package_names': <String>[],
    'icon_blob_id': null,
    'created_at': '2026-10-07T09:00:00Z',
    'updated_at': '2026-10-07T09:00:00Z',
    'rev': '001759827600000-00000-$deviceId',
    'device_id': deviceId,
    ...fields,
  };
  final cases = <(String, Map<String, Object?>)>[
    (
      'Written before organization, kind and identifiers existed: '
          'rewritten byte for byte.',
      record({
        'name': 'Kitchenly',
        'bundle_ids': ['com.kitchenly.app'],
        'package_names': ['com.kitchenly.android'],
      }),
    ),
    (
      'Every field set; bundle IDs stay in bundle_ids.',
      record({
        'organization': 'Acme Corp',
        'kind': 'backend',
        'bundle_ids': ['com.acme.billing'],
        'identifiers': [
          {'kind': 'domain', 'value': 'api.acme.example'},
          {'kind': 'url', 'value': 'https://billing.acme.example/admin'},
          {'kind': 'repository', 'value': 'github.com/acme/billing-api'},
          {'kind': 'other', 'value': 'Stripe account acct_1Acme'},
        ],
      }),
    ),
    (
      'Normalized: values trimmed, empty ones and repeats within a kind '
          'dropped, bundle_id and package_name entries moved to their '
          'arrays.',
      record({
        'organization': '  Acme Corp ',
        'kind': 'web',
        'bundle_ids': [' com.acme.app ', 'com.acme.app', ''],
        'identifiers': [
          {'kind': 'domain', 'value': ' acme.example '},
          {'kind': 'domain', 'value': 'acme.example'},
          {'kind': 'url', 'value': '   '},
          {'kind': 'bundle_id', 'value': 'com.acme.app'},
          {'kind': 'bundle_id', 'value': 'com.acme.widget'},
          {'kind': 'package_name', 'value': 'com.acme.android'},
          {'kind': 'repository', 'value': 'acme.example'},
        ],
      }),
    ),
    (
      'Empty organization and identifiers: left out.',
      record({'organization': ' ', 'kind': null, 'identifiers': <Object>[]}),
    ),
    (
      'A colour the user picked: trimmed, stored by name.',
      record({'color': ' teal '}),
    ),
    (
      'A colour this version does not know: kept as it is.',
      record({'color': 'magenta'}),
    ),
    ('Empty colour: left out.', record({'color': '  '})),
    (
      'Kinds and fields this version does not know: kept as they are.',
      record({
        'kind': 'game',
        'pinned': true,
        'identifiers': [
          {'kind': 'npm_package', 'value': '@acme/billing', 'scope': 'org'},
          {'kind': 'domain', 'value': 'acme.example', 'primary': true},
        ],
      }),
    ),
    (
      'Notes: Markdown text, kept as typed apart from white space trimmed '
          'at both ends.',
      record({'notes': '\n  $_billingNotes\n\n'}),
    ),
    (
      'Notes with raw HTML, an image and non-ASCII text: stored as text, '
          'nothing escaped that needn\'t be.',
      record({
        'notes':
            '<b>Not bold</b> & ![logo](https://acme.example/logo.png)\n'
            '\n'
            '> Café — \u65e5\u672c \u{1F511}',
      }),
    ),
    ('Empty notes: left out.', record({'notes': ' \n\t '})),
  ];
  return [
    for (final (about, json) in cases)
      () {
        final app = AppRecord.fromJson(json);
        return {
          'about': about,
          'record': json,
          'canonical': utf8.decode(encodeRecord(app)),
          'identifiers': [
            for (final id in app.allIdentifiers)
              {'kind': id.kindName, 'value': id.value},
          ],
        };
      }(),
  ];
}
