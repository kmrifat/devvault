# DevVault: build plan, A to Z

This is the working plan for DevVault v1. The product spec is *Plan v1.1* (summarised below). The UI is `design/DevVault.fig`: pages **Desktop · bc_ui** (frames D00–D07) and **Mobile · bc_ui** (B1–B4).

Progress is tracked on the Claude WM board (`.taskboard/tasks.json`) with **one card per milestone**. This document is the detailed breakdown behind those cards. Sub-task IDs (`M0-01`, `P1-18`…) are used in branch names, PR titles and card details.

---

## 1. Product summary

- A local-first Flutter app for macOS, Windows, Linux, iOS and Android. It stores developer credential files as **typed records** and encrypts everything end to end.
- Sync goes through storage the user owns (S3-compatible: AWS S3, Cloudflare R2, Backblaze B2, MinIO). There is no server of ours.
- **Principle: the app only shows facts.** Metadata and dates come from the file itself or from the user. Nothing is guessed, defaulted or inferred.
- **Out of scope for v1:** browser extension/autofill, iCloud, web app, Go CLI, revocation checks, and hiding object sizes or counts from the storage provider.

### Decisions already made
| Topic | Decision |
|---|---|
| Hosting / review | Public GitHub repo (`kmrifat/devvault`, open source), one PR per sub-task |
| Board granularity | One card per milestone (8 cards); detail lives here |
| Theme | bc_ui dark + light, `ThemeMode.system`, accent `#0485F7` |
| Default storage suggestion | Cloudflare R2 (no egress fees, conditional writes, `auto` region) |
| Argon2 parallelism | p = 1 (libsodium limitation), see ADR-0003 |
| Desktop updates | Opt-in daily check, signed in-place updates per OS, package managers; see ADR-0007 |
| Personal or team | Free for one person; sharing with others is the paid part, a one-time licence per person with a period of updates. Whole team vaults, no server of ours. The app, the format and all crypto are open; the team screens and licence check are in a private repository. See ADR-0008 |
| Still open | The price, decided separately, and two defaults at the end of [ADR-0008](adr/0008-team-sharing.md) |

---

## 2. Architecture

### Repo layout (pub workspace)
```
DevVault/
├─ pubspec.yaml            # app "devvault" + workspace: [packages/*]
├─ lib/                    # Flutter app (see below)
├─ packages/
│  ├─ vault_core/          # pure Dart: crypto, format, model, HLC, store, index, merge, sync engine
│  ├─ cred_parsers/        # pure Dart: .p8 .cer .p12 .mobileprovision .jks firebase gcp oauth
│  └─ vault_s3/            # pure Dart: SigV4 signer + S3 StorageBackend
├─ tools/vectorcheck/      # Go: independent verifier of the format test vectors (seed of the Go CLI)
├─ integration_test/       # 5-platform round-trip
├─ test/                   # app unit/widget/golden tests
├─ docs/ PLAN.md, format/SPEC.md, format/vectors/, adr/, s3-compat.md, acceptance/
├─ design/                 # DevVault.fig + PNG exports
├─ assets/fonts/           # Inter 400/500/600/700, JetBrains Mono 400/500
└─ .github/workflows/      # checks.yml, core-matrix.yml, roundtrip.yml
```
If a workspace root that is also the Flutter app causes tooling trouble, the app moves to `apps/devvault/`. That decision is recorded in ADR-0001.

### App layout (follows invoice-app conventions)
```
lib/
  main.dart                 # init before first frame, ProviderScope(overrides: [...]), START dart-define
  app/   app.dart router.dart routes.dart theme.dart layout.dart desktop_shell.dart mobile_shell.dart lock_gate.dart
  core/  expiry_rules.dart notification_plan.dart vault_tree.dart search_query.dart      # pure logic
  data/  providers.dart (single file) vault_session.dart settings_store.dart filters.dart
  services/ crypto_init keychain biometric_key clipboard_guard idle_lock file_import file_export notifications s3_credentials sync_service window
  shared/ ui.dart (barrel: bc_ui + lucide + app widgets) widgets/{type_icon_tile, mono_text, secret_row, provenance_label, expiry_card, confirm_dialog, pane}
  features/ unlock/ create_vault/ recovery/ vault/ import/ export/ conflicts/ expiry/ settings/ pairing/ apps/
```
- **State:** flutter_riverpod 3 with hand-written Notifiers. Services are providers overridden in `main()` and in tests.
- **Routing:** go_router 18, a `Routes` abstract final class and `rootNavigatorKey`. **Every route uses `pageBuilder` returning a `MaterialPage`**; otherwise go_router falls back to `NoTransitionPage`. Desktop uses a three-pane `StatefulShellRoute` (D03); iOS/Android use a mobile shell with a floating `BCBottomNav` (B2).
- **UI:** bc_ui 0.7.0 only, with colours from `context.bcTheme` and no literal colours. Screens import `shared/ui.dart` only. JetBrains Mono for IDs and fingerprints (`MonoText`). `TypeIconTile` is drawn with the soft status tokens.
- **Dialogs:** D04 and D05 are `showDialog` + `BCDialog`, not routes.

### Packages (versions to re-check at `pub add`)
| Area | Packages |
|---|---|
| App (known good, from invoice-app) | bc_ui ^0.7.0, flutter_riverpod ^3.4, go_router ^18.0, lucide_icons_flutter ^3.1, path_provider, intl, uuid, file_picker ^13, share_plus ^13, local_auth ^3, flutter_local_notifications ^22, timezone, flutter_timezone, pdf, printing |
| App (verify) | flutter_secure_storage ^10, window_manager, desktop_drop / super_drag_and_drop, biometric_storage, qr_flutter, mobile_scanner |
| vault_core | sodium ^4 (libsodium built by native-asset hooks, incl. Argon2id via sumo and HKDF-SHA256), crypto, collection, meta |
| cred_parsers | pointycastle ^4 (ASN.1, PKCS#12 KDF, RC2, 3DES, AES, PBKDF2), xml, crypto, convert |
| vault_s3 | http, xml, crypto (hand-written SigV4; no AWS SDK) |
| Dev | flutter_lints ^6, lints, test, integration_test, flutter_launcher_icons |

### Crypto summary (full detail in `docs/format/SPEC.md`)
- **Keys:**
  - Master password → Argon2id (ops=3, mem=64 MiB, p=1, 16 B salt, params in vault.json) → KEK_pw.
  - Recovery key (256-bit) → HKDF-SHA256 (salt=vault_id, info=`devvault/v1/recovery-kek`) → KEK_rec.
  - Both KEKs wrap a random 256-bit **VK**.
- **Cipher:** XChaCha20-Poly1305-IETF with a random 24 B nonce per write. AAD = `vault_id|object_id|object_type|format_version`.
- **Envelope:** `"DVLT"(4) | format_version u8 | object_type u8 | nonce(24) | ciphertext+tag`.
- **Recovery key encoding:** Crockford base32 plus a 4-character checksum, shown in groups of four (`K7QF-2M9X-…`). The parser is lenient: it reports where a character outside the alphabet is, and the checksum catches any other typo.
- **Key handling:** keys are held as sodium `SecureKey` and disposed on lock. Dart cannot zero heap memory, so the risk is reduced (index dropped on lock, secrets decrypted lazily) and documented rather than hidden.

---

## 3. Definition of done (every PR)
1. `flutter analyze --no-fatal-infos` is clean, and `flutter test` plus `dart test` in every package are green in CI.
2. New logic has unit tests. Crypto and format code also has **negative** tests (tampering, AAD swap, wrong key).
3. UI tasks add or update goldens, checked visually against the frame in `design/DevVault.fig`. Sizes: mobile 390×844 @2x, desktop 1440×900.
4. No secret appears in logs, exceptions, toasts, `toString()` or crash output. Tests grep for fixture secrets.
5. SPEC and ADRs are updated whenever the format or a crypto decision changes.
6. Branch name is `<milestone>/<nn>-<slug>` and the PR title is `M0-02 · …`. The board card status follows the contract in `.taskboard/README.md`.

---

## 4. Milestones and sub-tasks
Format: **ID · title** (estimate). **D:** dependencies. **AC:** acceptance criteria.

### M0 · Scaffold: Flutter + bc_ui, workspace, CI
- **M0-01 · Git + GitHub** (0.5d).
  - `git init -b main` and a `.gitignore`.
  - Private repo `kmrifat/devvault` with protected `main` (PR plus green checks).
  - Link the repo in Claude WM.
  - AC: the first commit contains the existing `CLAUDE.md`, `.taskboard/` (its own `.gitignore` respected) and `design/`, unchanged.
- **M0-02 · Flutter app + workspace** (1d). D: M0-01.
  - `flutter create --org com.binarycastle --project-name devvault --platforms macos,windows,linux,ios,android .`
  - `sdk: ^3.13.4`, `workspace:` listing the three package skeletons, each with one smoke test.
  - AC: `flutter pub get` resolves; `flutter run -d macos` works; `dart test` passes in each package; CLAUDE.md is untouched.
- **M0-03 · Platform enablement** (1d). D: M0-02.
  - macOS 11+: sandbox, `files.user-selected.read-write`, `network.client`, keychain access group.
  - iOS 15+: `NSFaceIDUsageDescription`.
  - Android minSdk 24: `FlutterFragmentActivity`, `allowBackup=false`, data-extraction rules exclude everything.
  - Windows/Linux runners: title "DevVault", 1280×800.
  - AC: an empty app builds on all 5 platforms.
- **M0-04 · Theme + fonts** (0.5d). D: M0-02.
  - `AppTheme.dark()/light()` from `BCTheme` with accent `#0485F7`, plus the dark hairline `fieldShadow` (gogarage pattern). `ThemeMode.system`.
  - Inter and JetBrains Mono registered; `AppText.mono`.
  - AC: goldens render Inter; the dark field ring is visible.
- **M0-05 · Router + adaptive shells** (1.5d). D: M0-04.
  - Routes: `/unlock`, `/create`, `/create/recovery-kit`, `/recover`, `/vault` (query `item, app, platform, env, tag, q`), `/vault/item/:id`, `/expiry`, `/settings`, `/settings/sync`, `/settings/security`, `/pair`.
  - Desktop three-pane shell placeholder and mobile bottom-nav shell, selected in `layout.dart`.
  - AC: tests reach every route in both layouts and assert every page is a `MaterialPage`.
- **M0-06 · Shared UI kit** (1d). D: M0-04.
  - `shared/ui.dart` barrel.
  - `TypeIconTile`, `MonoText` (middle ellipsis), `SecretRow` (mask, reveal, copy), `ProvenanceLabel` ("From certificate" / "Set by you" / "Expiry unknown"), `ExpiryCard` stub, `ConfirmDialog`.
  - AC: widget tests plus goldens for every type tile, in dark and light.
- **M0-07 · main + app shell** (0.5d). D: M0-05.
  - `main()` initialises the window (desktop), settings and device id before the first frame.
  - `providers.dart` stubs: clock, deviceId, settingsStore, crypto.
  - Builder: `BCToastProvider` wrapping a `LockGate` placeholder.
  - AC: boots to `/unlock` on every platform; tests can override every service.
- **M0-08 · Test helpers + golden harness** (1d). D: M0-06, M0-07.
  - `test_overrides.dart` and `pumpBC()`.
  - `test/screenshots/harness.dart` copied from invoice-app, with mobile and desktop presets.
  - AC: goldens for both shells are generated deterministically.
- **M0-09 · CI** (1d). D: M0-02, M0-08.
  - `checks.yml` (ubuntu): pub get, libsodium-dev, analyze, flutter test, dart test packages.
  - `core-matrix.yml`: vault_core on macOS, Windows and Ubuntu.
  - `roundtrip.yml`: stub.
  - AC: green on the first PR, including a libsodium smoke test on all three hosts.
- **M0-10 · Docs** (0.5d). D: M0-05.
  - README (build steps, Linux deps).
  - A project section in `CLAUDE.md` **below** the WM block: conventions, the facts-only rule, security rules, and the frame → file map.
  - ADR-0001.
  - AC: a fresh clone can follow the README to green tests.

### P0 · Vault core: crypto, format spec, test vectors
**Gate:** round-trip tests pass on all 5 platforms, and a password change rewrites only `vault.json`.
- **P0-01 · SPEC.md v1** (1.5d).
  - Layout; vault.json schema; envelope; canonical AAD; item/app JSON; HLC encoding; recovery-key encoding; versioning (refuse a higher major version, keep unknown fields); 25 MiB attachment limit; a conformance section for the Go CLI.
  - ADR-0002 and ADR-0003.
- **P0-02 · VaultCrypto on sodium 4** (1d).
  - Interface: random, AEAD, pwhash, hkdf, keyed hash, sha256.
  - `sodium` 4 builds libsodium with native-asset hooks, so the same code runs in `dart test` and in the app (ADR-0002); no loader or sodium_libs needed.
  - A deterministic RNG for vectors only, which cannot be used in release builds.
  - Keys as `SecureKey`.
- **P0-03 · Argon2id + KdfParams** (1d).
  - Defaults ops=3, mem=64 MiB, p=1.
  - Header bounds (mem 8 MiB–1 GiB, ops 1–10) block a memory DoS from a tampered header.
  - Runs in an isolate.
  - AC: Argon2id matches Go x/crypto's known answers (libsodium is single-lane, so RFC 9106's 4-lane vector can't run on it); the UI isolate isn't blocked; under 1.5 s on a mid-range Android phone.
- **P0-04 · AEAD envelope + AAD** (1d). AC: flipping a bit, changing a header byte, or swapping object_id, object_type, vault_id or version **each** fail.
- **P0-05 · VK + password wrap + vault.json codec** (1d). Canonical (sorted) JSON that keeps unknown fields. AC: round-trip; a wrong password raises a typed `WrongPassword`.
- **P0-06 · Recovery key** (1d). AC: RFC 5869 HKDF vectors pass; a one-character typo is detected, and located when the character isn't in the alphabet; the recovery key alone unwraps the VK.
- **P0-07 · Hybrid logical clock** (0.5d). `{wallMs, counter, deviceId}` with sortable string encoding. AC: property tests for monotonicity, total order and receive ≥ both inputs.
- **P0-08 · Item/App model + schema v1** (1.5d).
  - Types: `apple_auth_key`, `apple_certificate`, `provisioning_profile`, `android_keystore`, `firebase_config`, `gcp_service_account`, `oauth_client`, `generic_file`, `generic_secret`, `app`.
  - A secret-field registry; invariant `expires_at ⇒ expires_source ∈ {file, user}`; a reserved `conflict` slot.
- **P0-09 · Local file store** (1d). Atomic write (temp file, fsync, rename), write-once blobs, an injectable write log. AC: a write killed halfway never leaves a partial file (including on Windows).
- **P0-10 · Vault facade** (1.5d). `create`, `unlock`, `unlockWithRecovery`, `lock`, `putItem` (bumps HLC rev), `addAttachment` (sha256, random-UUID blob), `readAttachment` (verifies sha256), and `deleteItem` (writes a tombstone).
- **P0-11 · In-memory index** (1d).
  - Indexes by id, the App→Platform→Env tree, tags and expiry order.
  - Search tokens come from **non-secret** fields only.
  - A quarantine list for objects that won't decrypt.
  - AC: 1,000 items unlock in under 1 s on desktop; a test shows secrets never match a search.
- **P0-12 · Password change + recovery reset** (0.5d). AC: the write log shows exactly one write, to `vault.json`.
- **P0-13 · VK rotation** (1.5d).
  - Re-encrypt items and tombstones; blobs go to new UUIDs.
  - vault.json is written last.
  - A resumable journal.
  - AC: a crash at any step either resumes or leaves the vault unlocking with the old VK.
- **P0-14 · Test vectors + Go verifier** (1.5d). `tool/gen_vectors.dart` plus a `mini-vault/` fixture; `tools/vectorcheck` in Go (x/crypto). AC: Go and Dart agree byte for byte, and this runs in CI.
- **P0-15 · 5-platform round-trip** (1.5d). An `integration_test` run on macOS, iOS sim, Windows, Linux (xvfb) and Android emulator, with an Argon2 benchmark per platform and a vault created on macOS opened on Windows. **This is the gate.**

### P1a · Desktop: unlock, vault three-pane, items, lock
- **P1-01 · Vault session + lock-aware routing** (1d). States: noVault, locked, unlocking, unlocked. Redirects send noVault to `/create` and locked to `/unlock`, and a deep link resumes after unlock.
- **P1-02 · D01 Create password** (1d). Two `BCPasswordInput`s, at least 4 characters (shorter than 12 is allowed with a warning), a strength hint, Argon2 progress. The password is not kept after use.
- **P1-03 · D02 Recovery kit** (1d). Grouped key in mono; copy via the clipboard guard and Save .txt. The user must confirm before continuing, and the key is shown only once.
- **P1-04 · D00 Unlock** (0.5d). Inline error, backoff after 5 failures, a recovery link.
- **P1-05 · Recovery unlock + reset** (0.5d). AC: the recovery key alone can set a new password (end-to-end widget test).
- **P1-25 · Start over** (0.5d). Added after the first signed build: with the master password and the recovery key both lost, nothing can open the vault, so the recovery screen offers *Start over…*. It erases this device's vault and what the device kept for it (sync settings and storage keys, the biometric key, pending reminders and their ledger, paired AI agents) once the user types ERASE, and goes to create. The bucket is left alone: its copy sits under the old vault id, so a new vault can use the same bucket and another device that still unlocks the old one keeps working. AC: widget tests on desktop and phone check each of those is gone; goldens `N00-start-over`, `B1-start-over`.
- **P1-06 · D03 Sidebar** (1d). `BCNavDrawer`: All, Expiring, Expired, Conflicts, the App→Platform→Env tree with counts, Tags, and Quarantine (only if non-empty).
- **P1-07 · D03 Item list** (1d). `BCListGroup` rows with `TypeIconTile`; the expiry chip appears only when an expiry exists; sort; arrow-key navigation; `BCEmptyState`; smooth scrolling with 1k rows.
- **P1-08 · D03 Detail pane** (1.5d).
  - Expiry `BCCard` with a `ProvenanceLabel`, or no card when there is no expiry.
  - Fields with `SecretRow` / `MonoText`; attachment actions; notes; meta.
  - AC: matches the D03 golden; every fact shown traces to a field or file.
- **P1-09 · Item create/edit/delete** (1.5d). A form driven by the type registry. User-set expiry gives `expires_source=user` and "Set by you". Delete asks for confirmation and writes a tombstone.
- **P1-10 · Apps management** (0.5d). CRUD for apps (name, bundle_ids, package_names, icon); assign items; renaming updates the tree.
- **P1-20 · Search** (0.5d). `BCSearchField`, ⌘F, and a ⌘K quick-open; it combines with sidebar filters. AC: secrets are not searchable; results within 16 ms for 1k items.
- **P1-21 · Clipboard guard** (0.5d). Clears after 30 s (configurable) **only if the clipboard is unchanged**; also on lock and quit. A "clears in 30s" toast.
- **P1-22 · Auto-lock** (1d). Idle timer (default 5 min), plus sleep/screen lock and ⌘L. Locking disposes keys, drops the index and clears the clipboard. AC: nothing from the vault can be reached through providers after lock.
- **P1-23 · Settings (general/security)** (1d). Theme, auto-lock, clipboard timeout, change password (verifies that only vault.json is written), show vault id, reveal folder.

### P1b · Parsers, import (D04) and byte-exact export
- **P1-11 · Parser framework** (1d). `ParseResult{type, facts[source=file], secretsNeeded, expiresAt?, warnings}`. Detection uses extension, filename and magic bytes; unknown input or any exception becomes `generic_file`; runs in an isolate. AC: fuzzing never throws.
- **P1-12 · .p8** (0.5d). PKCS#8 EC P-256; Key ID only from the `AuthKey_XXXXXXXXXX.p8` filename; no expiry.
- **P1-13 · X.509 / .cer** (1d). DER/PEM; CN, OU (team), serial, validity dates, SHA-1/SHA-256; Apple cert type from the CN prefix and Apple OIDs. AC: fingerprints equal `openssl x509 -fingerprint`.
- **P1-14 · PKCS#12** (2d). MAC check; PBES2/AES plus legacy RC2-40/3DES cert bags; the leaf goes to X.509. A wrong password gives `needsPassword`. Fixtures: openssl default and `-legacy`.
- **P1-15 · .mobileprovision** (1d). CMS → plist. Name, UUID, team, bundle id, ExpirationDate. Type comes from ProvisionsAllDevices, ProvisionedDevices and get-task-allow. Developer certificate SHA-1s are read. **The signature is not verified, and the UI never claims it is.**
- **P1-16 · Android keystores** (2d).
  - JKS (`FEEDFEED`) and JCEKS (`CECECECE`): aliases, cert chains, store-password integrity check, key-password check.
  - PKCS12 keystores go to P1-14.
  - AC: fingerprints equal `keytool -list -v`; store and key password errors are reported separately; certs are listed even without a password.
- **P1-17 · Firebase / GCP / OAuth** (1d). `google-services.json` (multi-client: the user picks one), `GoogleService-Info.plist`, service-account JSON (`private_key` is secret), `client_secret_*.json`.
- **P1-18 · D04 Import dialog** (2d).
  - Entry points: drop onto the window, ⌘I or the toolbar.
  - Parsed facts are read-only and marked "From file".
  - Required user fields (e.g. Team ID `[A-Z0-9]{10}`), purpose `BCToggleButtonGroup`, password prompts, App/Platform/Env `BCSelect`.
  - A duplicate sha256 offers Open existing, Replace or Import anyway.
  - AC: matches the D04 golden; every fixture imports; failures import as Generic File with no invented fields.
- **P1-19 · Export** (1d). Save-as with the original filename, plus optional drag-out. The sha256 is checked before writing. AC: exported bytes match the imported sha256 for every fixture, including under the macOS sandbox.

### P1c · macOS dogfood gate (2 weeks)
- **P1-24 · Signed + notarized macOS build** (1d + 14 days). Dogfood checklist: create, import every type, export, search, auto-lock, clipboard. Bugs are triaged as they come.

### P2 · Sync over S3 (R2 default), conflicts, Windows/Linux
- **P2-01 · StorageBackend + fakes** (1d).
  - Interface: `list/get/put(ifMatch|ifNoneMatchAny)/delete`, with typed errors.
  - `MemoryBackend` (fault injection) and `LocalDirBackend`.
  - A shared conformance suite every backend must pass.
- **P2-02 · SigV4 signer** (1d). Path-style and virtual-host addressing; region `auto` for R2. AC: the AWS SigV4 test suite passes.
- **P2-03 · S3Backend** (1.5d).
  - ListObjectsV2 with paging; conditional PUT/DELETE.
  - Error mapping: 412 and 409 retried; 403/404; 429/5xx with backoff.
  - Request log without bodies or credentials.
  - AC: the conformance suite passes against MinIO in CI.
- **P2-04 · Capability probe** (1d). If-None-Match and If-Match probes; a write-then-verify fallback with a visible warning. `docs/s3-compat.md` covers AWS S3, R2, B2 and MinIO.
- **P2-05 · Device sync state** (0.5d). `.sync/state.json` (etag, rev, dirty set) and encrypted base snapshots for 3-way merge.
- **P2-06 · Merge engine** (2d).
  - Field-level 3-way merge. When both sides change the same field, the item is flagged as a conflict and both values are kept. An edit beats a delete. Attachments are unioned.
  - ADR-0004.
  - AC: a 3-device random-edit property test where **no secret is ever dropped**.
- **P2-07 · Sync engine** (2d). Pull, then push (blobs, then items with If-Match, then tombstones); a 412 triggers pull, merge and retry, at most 5 times; vault.json is written with a conditional write. AC: two devices converge; a password change shows a single PUT, of `vault.json`.
- **P2-08 · Triggers + status** (1d). Sync on unlock, 2 s after an edit, every 60 s while focused, and ⌘R. A status line shows synced, syncing, offline or error.
- **P2-09 · D07 Sync settings** (1.5d). Provider `BCRadioGroup` with **R2 preselected**; endpoint, region, bucket, prefix, keys and path-style; test connection runs the probe; credentials go to the OS keychain under `s3:<vault_id>`, never into the vault. AC: matches the D07 golden; a grep test finds no credentials in any vault file.
- **P2-10 · Join an existing vault** (1d). On D01, "I have a vault in S3": pick a `vault.json`, unlock, then a full pull.
- **P2-11 · D05 Conflict dialog** (1.5d). Conflict badge, sidebar section and banner. Fields side by side, a `BCRadio` per field, and "Keep both". Nothing is resolved without an explicit choice.
- **P2-12 · Blob GC** (0.5d). A blob is deleted only if nothing references it (items, conflicts, recent tombstones) and it is more than 30 days old. Runs once a day; supports a dry run.
- **P2-13 · Windows + Linux bring-up** (2d). Credential Manager on Windows and libsecret on Linux, with a degraded mode when no keyring is available; Ctrl shortcuts; packaging (MSIX/zip, AppImage/tarball).
- **P2-14 · P2 gate** (1d). An acceptance run against MinIO and R2, written up in `docs/acceptance/p2.md`:
- **P2-15 · Adopt a rotated key** (1d). After a rotation on another device (P4-08), sync stops; the master password must open the bucket's new `vault.json` (SPEC §4.4). Unsynced local edits are rescued with the old key, merged on top of the bucket's vault and pushed; the new copy is built aside and swapped in only when complete.
  - the S3 request log for a password change;
  - objects unreadable without the VK;
  - AAD swap test (copy `items/a.enc` over `b.enc`);
  - concurrent offline edits.

### P3 · Mobile iOS + Android
- **P3-01 · B2 Vault list** (1.5d). `BCSliverAppHeader`, `BCSearchField`, type-group `BCTabs`, grouped `BCListGroup`, floating `BCBottomNav`, pull to refresh.
- **P3-02 · B3 Detail + share export** (1d). The decrypted temp file goes to `share_plus` and is deleted afterwards; the cache is wiped at launch; "Save to Files".
- **P3-03 · B4 Import sheet + Open in** (1.5d). Pick a file or paste a secret, using the same parse pipeline. iOS document types/UTIs and Android VIEW/SEND intents; a file is held until unlock.
- **P3-04 · Biometric-bound VK** (2d). Keychain `SecAccessControl .biometryCurrentSet` / Keystore `setUserAuthenticationRequired` (BIOMETRIC_STRONG). The key is invalidated when enrolment changes and removed on password change or rotation. Also covers macOS Touch ID.
- **P3-05 · B1 Face ID unlock** (0.5d). Automatic prompt, password fallback.
- **P3-06 · Mobile privacy** (1d). Lock in the background; blur in the iOS app switcher and `FLAG_SECURE` on Android; sensitive clipboard (iOS `localOnly` + expiration, Android `EXTRA_IS_SENSITIVE`).
- **P3-07 · Mobile sync** (1d). On unlock, resume, edit and pull. **No background sync.** D07 reflowed for mobile.
- **P3-08 · P3 gate** (1d). TestFlight and Play internal testing; device matrix (iOS 15 and latest, Android API 24 and latest); same password on all 5 platforms. Written up in `docs/acceptance/p3.md`.

### P4 · Polish: expiry + notifications, recovery PDF, QR pairing, v1 release
- **P4-01 · Expiry rules** (0.5d). Pure function with a 30-day window; uses only `expires_at`; status carries the source. Tested across time zones and DST.
- **P4-02 · D06 Expiry dashboard** (1d). Groups: Expired, within 30 days, Later, and No expiry (count only). Desktop D06 plus the mobile Expiry tab.
- **P4-03 · Notifications (≤2 per item)** (1.5d). Two notifications: on entering the window and on the expiry day, both at 09:00 local. Deterministic ids and a delivered ledger. Rescheduling is debounced. AC: provably at most 2 per item, across restarts and edits.
- **P4-04 · Import replacement** (1d). Keeps the item id and tags, swaps the file, sets the new expiry and resets the ledger, so the warning state clears.
- **P4-05 · Recovery kit PDF/print** (1d). Requires re-authentication; nothing is cached except the file the user saves.
- **P4-06 · QR pairing** (2d). The QR holds the S3 config plus credentials encrypted under Argon2id(an 8-character code shown next to it), and expires after 10 minutes. **The VK is never in the QR**; the master password is still required.
- **P4-07 · More parsers** (1.5d). PEM bundles, OpenSSH private keys (fingerprint from `ssh-keygen -lf`), APNs `.pem`.
- **P4-08 · Rotation UI + a11y + icon** (1d). Rotate the vault key from Settings → Security; accessibility pass; app icon.
- **P4-09 · v1 acceptance + release** (1.5d). `docs/acceptance/v1.md` maps every v1 criterion to a test; signed builds for all 5 platforms.

### P5 · AI agent bridge: MCP server + in-app approval (macOS first)
Claude Code (or any MCP client) asks DevVault for a credential through a stdio MCP helper (`devvault-mcp`, pure Dart, not sandboxed). The helper talks to the running app over a Unix socket in the app's container (0700 folder, one JSON object per line, paired token). **Only the app decrypts.** The master password is typed into DevVault only (unlock screen or Touch ID), never into the agent. Metadata is readable without asking. Every secret value needs an in-app approval: *Allow once*, *Allow 15 min* (client + item) or *Deny*. Requests time out after 120 s, and grants clear on lock. The setting "Allow AI agents" is off by default, and the socket doesn't exist while it's off. If the app isn't running, the helper launches it (`open -b`). If the vault is locked, the app comes to the front on unlock with a banner naming the request.

MCP tools:
- **No approval:** `vault_status`, `list_items`, `get_item`. These return metadata exactly as stored, and `expires_at` always carries its source.
- **Approval required:** `get_secret` (the value goes to the model, and the sheet warns about it), `write_secret_file` (raw or dotenv; the helper writes with 0600 permissions; Claude only sees the path and byte count) and `run_with_secrets` (env injection; values are redacted from output). `reason` is required on all three and is shown verbatim on the sheet.

**Gate:** Claude Code runs against a Release-signed macOS build. Listing works while the vault is unlocked. `get_secret` unlocks and asks for approval in the app, and *Deny* returns `denied`. `write_secret_file` produces a 0600 file, and the value doesn't appear in the Claude transcript. No secret appears in any log or error.

- **P5-01 · Spike + ADR** (1d). Check that a Release-signed, sandboxed build can bind an AF_UNIX socket in its container (path under 104 bytes, e.g. `~/Library/Containers/<bundle>/Data/tmp/dv.sock`) and that an outside process can connect to it. Pick the MCP library (`dart_mcp` or hand-rolled JSON-RPC). Check whether a non-sandboxed helper can ship in `Contents/Helpers` under Developer ID. AC: `docs/adr/0006-agent-bridge.md`, with a fallback (loopback + token + `network.server`) if the socket is blocked. **Result:** the socket works; see ADR-0006.
- **P5-02 · Bridge protocol + `packages/agent_bridge`** (1.5d). Pure Dart. `docs/agent/PROTOCOL.md` covers framing, versioning, methods (`hello`, `pair`, `status`, `list`, `get`, `request_secret`) and error codes (`locked`, `denied`, `timeout`, `not_paired`, `not_found`, `disabled`). Value-bearing types redact in `toString()`, like `ItemField`. AC: `dart test` covers codec round trips and checks that no value appears in `toString` or in errors.
- **P5-03 · App bridge server** (2d). `lib/services/agent_bridge_server.dart`, with the provider in `lib/data/providers.dart`, started from `main()` on macOS only when the setting is on. Reads `vaultSessionProvider` / `VaultIndex` and uses the non-secret index search. When the vault is locked, it brings the window forward and queues the request. AC: tests with `test/test_overrides.dart` cover a paired vs. unpaired client, a locked vault and a disabled setting.
- **P5-04 · Pairing + tokens** (1d). On first connect the app asks "Allow *client* to connect?". It issues a random 32-byte token and stores only its hash (secure storage); the helper keeps the token at `~/.config/devvault/agent-token` (0600). Tokens can be revoked. AC: a revoked token gets `not_paired`, and a re-pair works.
- **P5-05 · D08 Approval sheet + grants** (2d). Design it in `design/DevVault.fig` first, then build it on `desktop_ui.dart`. The sheet shows the client, reason, item path (app › platform › env › title), the requested fields, the delivery mode and the plaintext warning. Requests time out, grants clear on lock, and an open request counts as AutoLock activity. AC: goldens `D08-approve-plaintext`, `D08-approve-file`, `D08-locked-banner`.
- **P5-06 · D09 Settings → AI agents** (1d). Enable toggle (off), metadata-without-asking toggle (on), default grant length, paired clients with revoke, "Copy setup command", and recent activity (time, client, item title, mode, outcome; never values; in memory, capped at 200). AC: golden `D09-settings-agents`.
- **P5-07 · `packages/devvault_mcp` stdio server** (2d). `bin/devvault_mcp.dart`: `vault_status`, `list_items`, `get_item`, `get_secret`, launching the app, and a pairing flow that tells the agent "approve in DevVault". Logs go to stderr and carry method names only. AC: `dart test` drives it over stdio against a fake bridge.
- **P5-08 · Non-exposing delivery** (1.5d). `write_secret_file`: absolute path, 0600, refuses to overwrite unless `overwrite:true`, dotenv merge keeps the other keys. `run_with_secrets`: env injection, output redaction, timeout. AC: no value appears in any tool result, including values split across output chunks.
- **P5-09 · Packaging + docs** (1d). `dart compile exe` runs in the macOS build, and the binary is embedded and signed at `Contents/Helpers/devvault-mcp`. `docs/agent/USING.md` covers `claude mcp add devvault -- /Applications/DevVault.app/Contents/Helpers/devvault-mcp`, the recommended Claude Code permissions (keep `get_secret` on "ask"), and what reaches the model in each mode.
- **P5-10 · E2E + threat model** (1d). An integration test runs pair → list → approve → deny → lock against a test vault. `docs/agent/THREATS.md` covers another local process connecting, prompt-injected requests, transcript exposure and stale tokens. Security review before the last PR.
- **P5-11 · Windows + Linux** (later). Named pipe on Windows; `$XDG_RUNTIME_DIR` socket on Linux.
- **P5-13 · Sidebar context menus + drag to rearrange** (1d). Right-click any tree row for New item… there (an organization with one app adds to that app), New app… / Rename organization… on organizations, and Edit / Remove from organization / Delete on apps. Drag an item from the table onto an app, platform or environment to move it; drag an app onto an organization or Personal to move it in. Toasts offer Undo. No format change: clearing a place goes through the record's JSON in the app. AC: widget tests for each menu and drop, and `DesktopContextMenu` on all three kits.
- **P5-14 · Organization records** (1d). Organizations become synced records (`organizations/<id>.enc`, object type `0x07`, tombstone kind `organization`) so one can exist with no apps. Apps still join by name through `organization`; a name from records and apps is one organization, and two records with the same name are one too. `VaultIndex.orgGroups` lists every organization, empty ones included; the session renames or deletes one as a single operation over its records and apps. Format change: SPEC §6.7, mini-vault vectors and the Go verifier. AC: record, merge, sync, rotation and index tests; session tests for rename and delete; vectors reproduce and `tools/vectorcheck` passes.
- **P5-15 · Explorer sidebar** (1.5d). The Apps tree becomes a file-explorer-style Organization › App › Item tree: every app shows (empty ones too), items are leaves with their platform and environment shown as symbols, and platform and environment move to pop-ups above the table. Every row has a context menu (items: Edit, Move to app…, Delete, on table rows too; apps: Move to organization…; New organization… and Delete organization… on P5-14's records, so organizations can be empty), and items drag from the tree or the table onto an app, No app or another item. AC: widget tests for the tree, menus, move sheets and drops; N03 goldens updated.

- **P5-16 · Secure notes + organization notes** (2d). An item type `secure_note` whose body is its `notes` (SPEC §6.5) and Markdown notes on organization records (SPEC §6.7), additive. The body is edited in an in-house WYSIWYG editor (`lib/shared/widgets/note_editor/`): `# ` turns a line into a heading and disappears, and so on for lists, quotes, code and rules; inline marks show faintly only while editing; Markdown mode shows the source; anything unmodelled is kept verbatim. No new dependency: the ready-made editors bring an HTTP client or url_launcher. New secure note… in the explorer's menus and File › New Secure Note (⇧⌘N); Edit organization… edits an organization's name and notes, shown over its items. AC: round-trip and editor widget tests, screen tests on desktop and phone, N03-secure-note, N03e-secure-note-editor, N03-organization-notes, I5-secure-note goldens; vectors and `tools/vectorcheck`.

### P6 · Updates: opt-in check, signed in-place updates, package managers
Desktop users learn about a new version and can install it without leaving the app, and nothing installs unless it is signed by a key only the release pipeline holds (ADR-0007). Phones keep updating through their stores. **Off until the user says yes:** after the first unlock a one-time banner asks "Check GitHub for new versions of DevVault once a day?"; until *Check daily*, the app makes no update request at all. A check is one `GET api.github.com/repos/kmrifat/devvault/releases/latest` with `User-Agent: DevVault` and nothing else. Drafts and pre-releases are never offered, so publishing the draft is what ships an update. Facts only: the version and date as GitHub returns them, "Last checked" only after a check that succeeded, never "up to date" after a failure.

| File | Update path |
|---|---|
| macOS `.dmg` | Sparkle 2: EdDSA-signed appcast + same Developer ID team |
| Windows `.msix` | App Installer (`DevVault.appinstaller`), started from the app; the OS checks signature and publisher |
| Windows `.zip`, Linux `.tar.gz` | Notify-only banner → release page; the user checks `SHA256SUMS` / `.asc` |
| Linux `.AppImage` | Embedded update information + `.zsync` for AppImageUpdate-style tools; notify-only in the app |

**Gate:** on each desktop OS, a Release-signed build of version N with the setting on finds N+1 from a published test release and updates (macOS, MSIX) or shows the banner (zip, tarball, AppImage). With the setting unset or off, a network capture shows no request to GitHub. A feed signed with the wrong key is refused.

- **P6-01 · ADR** (0.5d). Threat model of the update channel, the opt-in rule, one updater per install format, where the feed files live. AC: `docs/adr/0007-updates.md`. **Result:** accepted; see ADR-0007.
- **P6-02 · Update check + setting** (1.5d). `lib/services/updates.dart`: `ReleaseSource` and `GitHubReleaseSource` (the app's only HTTP client outside `vault_s3`), the `UpdateInstaller` interface; `UpdatesNotifier` in `lib/data/updates.dart`, providers in `lib/data/providers.dart`. `AppSettings.updateChecks` is unset / on / off, local to the device, never synced. Launch check when the last success is over 24 h old; *Check now* and "Last checked" in *Settings → General*; the one-time banner; the update banner with *View release*. The tag must match `^v\d+\.\d+\.\d+$`, the release URL is built by the app, the notes stay on the release page. The strip under the toolbar and the Settings rows are drawn in code first, like N07d. AC: tests with a fake client cover no request while unset or off, a malformed tag, an older or equal tag, a failed check's wording and the built URL; goldens `N03-update-ask`, `N03-update-available` and `N07c-settings-general`.
- **P6-03 · AppImage update information** (0.5d). `linux_appimage.sh` passes `--updateinformation "gh-releases-zsync|kmrifat|devvault|latest|devvault-linux-x64.AppImage.zsync"`; `release.yml` installs `zsync` and uploads the `.zsync`. Embedding a GPG signature (`--sign`) waits for the Linux key (ADR-0007 §5). AC: the update info reads back from the built AppImage's `.upd_info` section in the workflow, and the `.zsync` exists.
- **P6-04 · macOS: Sparkle 2** (2d). Sparkle in the **sandboxed** Release build (`SUEnableInstallerLauncherService`, mach-lookup exceptions for `-spks` / `-spki`) behind a `devvault/updater` method channel, the `UpdateInstaller` for *Update…*. Sparkle never checks on its own (`SUEnableAutomaticChecks = NO`); the P6-02 check finds the release. `macos_sign_notarize.sh` signs Sparkle's nested code inside-out. `release.yml` runs `tool/release/macos_appcast.sh` (`sign_update` with the new secret `SPARKLE_ED_PRIVATE_KEY`) and attaches `appcast.xml`. AC: a signed build N updates itself to N+1 from a local appcast; a wrong `edSignature` is refused; no request while the setting is off. **Result:** both pass on a sandboxed Release build (ADR-0007 §3); Sparkle 2.9.6, the newest on CocoaPods.
- **P6-05 · Windows: App Installer** (1.5d). `tool/release/windows_appinstaller.ps1` writes `DevVault.appinstaller` from the MSIX's manifest, with **no** automatic checks; `release.yml` attaches it. The `devvault/updater` channel in `windows/runner` calls `AddPackageByAppInstallerFileAsync(…, ForceTargetAppShutdown)` after `RegisterApplicationRestart`; the zip (not packaged) falls back to the P6-02 banner. `docs/release.md › Windows` says a renewed certificate must keep its subject. AC: in `desktop-checks.yml`, an MSIX at 0.1.0 updates itself to 0.1.1 from a local feed. Whether App Installer follows GitHub's `releases/latest/download` redirect is checked on the first published release; the fallback is GitHub Pages (ADR-0007 §6).
- **P6-06 · Homebrew + winget** (1d). `.github/workflows/publish.yml` on `release: published`: the cask (`tool/release/homebrew_cask.sh`; `auto_updates true` when the release has an appcast; no `zap`, the container holds the vaults) pushed to `kmrifat/homebrew-tap` with `HOMEBREW_TAP_TOKEN`, and `wingetcreate update BinaryCastle.DevVault` (pinned, SHA-256 checked) with `WINGET_TOKEN`. Each job skips with a notice until its secret exists; the tap repo and winget's first version are created by hand (docs/release.md › Package managers). AC: `test/tool/homebrew_cask_test.dart`; after the first published release, `brew install --cask kmrifat/tap/devvault` and `winget install BinaryCastle.DevVault` install it.
- **P6-07 · Docs + gate** (1d). README *Security model* covers the update channel (keys, what each OS verifies) and *Check for updates* says what it sends to whom; CHANGELOG entry; `docs/release.md` adds the feed files to the pre-Publish checklist and the Sparkle key (offline copy, rotation). Run the gate above and write it up in `docs/acceptance/p6.md`. **Result:** written up; rows needing the signing keys, the tap and a published release are pending.
- **P6-08 · Flathub** (later). Flatpak manifest building from source (libsodium, Flutter in flatpak-builder), keyring through the Secret portal, submitted to Flathub.

### P7 · Feedback round: sidebar, menus, readability
What developers trying 1.0.1 reported: "Apps" heads a list that starts with organizations, it's hard to find where to create anything, the context menu is so transparent it can barely be read, icons are small and hard to find, and password dots are too small. A walk through every desktop screen added a dozen smaller fixes. Designed first on the **Proposal · Sidebar & menus** page of `design/DevVault.fig` (frames P1–P9, owner-approved 2026-10-12). Owner decisions: context and pull-down menus become the real macOS menu (NSMenu); Settings stays in the main window with its own toolbar; an app's colour can be picked in the app editor.

**Gate:** on macOS, a new user can find New app, New organization and New item without right-clicking; the sidebar reads Organization › App › Item; context menus are the system's; nothing clickable is under 24 × 24 pt; goldens for every frame touched are updated on all three kits.

- **P7-01 · Native macOS menus** (1.5d). `DesktopContextMenu` and `DesktopPullDownButton` on macOS show an `NSMenu` through a `devvault/menu` method channel: separators for `startsGroup`, an SF Symbol beside each command, and the pick returned by index. (Destructive commands aren't red: AppKit keeps an attributed title's colour on the highlighted row, and macOS's own menus don't colour them; the trash symbol marks them.) Opening from the keyboard (Shift-F10, menu key) pops it at the row. Semantics actions stay. Windows and Linux keep their kit's menus. The drawn macOS style left for pop-ups and combo boxes goes near-opaque (P4). AC: widget tests with a fake channel (actions, separators, destructive, keyboard open); a manual check on a Release build.
- **P7-02 · Readability** (1.5d). Frames P5–P7. `DesktopMetrics` gains the size rules: toolbar glyphs 18 pt, sidebar rows 28 pt with 16 pt icons, 18 pt app badges and 12 pt chevrons, inline actions 16 pt in 24 × 24 pt buttons, clickable glyphs never in the tertiary colour. The toolbar's Import and New become labelled buttons; New drops Item…, Secure note…, App…, Organization…. Secure fields use `●`; stored secrets show `SecretMask` (8 drawn dots). Sidebar item rows lose the platform symbol and spell the environment only where two items in an app share a name; table rows show platform and environment as text tags. Inspector fields show a "From file" tag instead of the dot. A disabled default button uses the system's disabled look. (Fingerprints wrapping only at a colon was dropped: it needs invisible break characters in selectable text, which a copy would carry.) AC: widget tests for SecretMask (8 dots, never the value), the name-clash rule and the New menu; goldens updated.
- **P7-03 · Organizations as sidebar sections** (1.5d). Frame P2. Each organization is a section header (fold chevron and + on hover), apps sit at the first level, items one step in; apps without an organization go under "Personal", and with no organizations the header reads "Apps". Selecting, dropping an app on, and the keyboard (←/→ fold) keep working on headers. AC: explorer widget and keyboard tests updated; N03 goldens.
- **P7-04 · Create affordances** (1d). Frames P2, P3, P7-D. + on a hovered organization header (new app there) and app (new item there); a ⊕ New app button above the sidebar footer; an empty explorer that explains apps and organizations with New app… and New organization…; the empty inspector offers Import a file… ⌘I and New item… ⌘N. AC: widget tests for each entry point; goldens.
- **P7-05 · Consistency** (1d). Frames P8, P9-A. Platform and environment display names from `VaultLabels` in the editor and import sheet; the unlock screen shows the vault ID's first 8 characters with the full ID in a tooltip; the app header over the list gets the URL its own line; the item editor's field table has one row height, the "From file" tag in the value cell and a labelled Remove column; the import sheet's controls share one width; Settings › Security shows the vault as label/value rows; Settings has its own toolbar (sync status and Lock), and `docs/design/desktop.md` drops the separate-window plan. AC: goldens for each frame.
- **P7-06 · App colour** (1d). Frame P9-C. An optional `color` on app records (one of the badge palette's names), set in the app editor ("Auto" until picked). Format change: SPEC §6, mini-vault vectors and the Go verifier; older readers keep it as an unknown field. AC: record round trip, merge and vector tests; `tools/vectorcheck` passes; app editor golden.
- **P7-07 · Docs + gate** (0.5d). `docs/design/desktop.md` sidebar and size rules, exported frames under `docs/design/desktop/`, CHANGELOG. Run the gate above. **Result:** `docs/acceptance/p7.md`; all rows pass except seeing the native menu on a running build with an unlocked vault (pending).

### P8 · Team vaults: share a vault with other people, no server
A team vault is a separate vault that several people open, each with their own keys, in a bucket the team owns (ADR-0008, SPEC §11). To share an item, put it in a team vault. Each person has an identity (one seed, kept as an item in their personal vault), the vault key is sealed to each member, and owners sign the member list. Personal vaults don't change.

**Two repositories** (ADR-0008 §12). Each sub-task below says where it lands: **[public]** is `kmrifat/devvault`, **[private]** is `binary-castle/devvault-team`, the package `devvault_team` that only official builds contain. Private sub-tasks have their branch, PR, tests and goldens in the private repository. Prices and payment are not part of this milestone.

**Order:** P8-01 is reviewed first. P8-02…P8-06 are core only and stack on it. P8-17 and P8-18 come before the first private screen.

**Gate:** two people on two machines (macOS and one other OS) with separate S3 keys share a vault in one R2 bucket. Both see each other's edits. Removing one rotates the key: their app says they were removed, and nothing written afterwards opens with what they have. Swapping the bucket's `vault.json` for an older one, or for one signed by somebody else, is refused and reported in plain words. DevVault 1.3.1 refuses the team vault and still opens the personal one. A build from the public repository alone does too, next to an identity and team vaults left by an official build, and changes none of them. Written up in `docs/acceptance/p8.md`.

- **P8-01 · Design** **[public]** (2d). ADR-0008, SPEC §11, this section. AC: the owner has reviewed it and answered its open questions. **Result:** accepted 2026-12-12.

Core, **[public]** (`packages/vault_core`), each with negative tests, vectors in `docs/format/vectors/team.json` and Go checks in `tools/vectorcheck`:
- **P8-02 · Identity keys** (1.5d). D: P8-01. SPEC §11.3–§11.5. `IdentityKeys` (Ed25519 and X25519 from one seed, in `SecureKey`s), the stored form, fingerprints, the join request. AC: the seed and secret keys never appear in `toString()` or errors; a join request with a changed name, key or signature is refused; Go derives the same keys.
- **P8-03 · Member wraps** (1d). D: P8-02. SPEC §11.7. Seal and open the VK for a member. AC: a wrap for another vault, another member, another key or another `vk_id` is refused, all with the same error; a low-order public key is refused.
- **P8-04 · Signed member list** (2d). D: P8-02. SPEC §11.6, §11.8. The list, its names, signing, the walk from a pin, which lists to keep, the invitation. AC: rolled back, forked, unsigned, signed by a non-owner or by a removed owner: each refused with its own error; a device that missed several changes of owner still verifies.
- **P8-05 · Team `vault.json`** (1.5d). D: P8-03, P8-04. SPEC §11.6, §11.9. Read and write the file; create a vault, add a member, change a role. Version 1 headers must be `personal`. AC: every existing vector is unchanged; personal and team headers refuse each other; unknown fields survive.
- **P8-06 · Team rotation** (2d). D: P8-05. SPEC §11.10. Remove members and rotate the VK in the local store, with the journal and the commit step handed to the caller. Re-encryption is shared with the personal rotation. AC: a crash at every write resumes or leaves the old vault; the removed identity can't open the new vault; personal rotation writes the same files as before; `mini-team-vault/` opens in Go.
- **P8-07 · Team sync** (3d). D: P8-06. `Vault` and `SyncEngine` on a team vault: verify the list on every pull, conditional `vault.json` only, member changes retried after a lost race, adopting a new key without a password, finishing a rotation whose device disappeared (SPEC §11.9, §11.10). AC: three-device tests on `MemoryBackend`, including two owners at once, an edit racing a rotation, and a rotating device that never returns; no secret is lost; an object planted under the old VK is never opened. **Result:** done, with 30 random three-device runs.

App. P8-08 to P8-10 and P8-17 are public although a person with one vault sees nothing new: they sit in the session, the shells and the agent bridge, which are public, and P8-09 protects personal vaults.
- **P8-08 · Several vaults at once** **[public]** (4d). D: P8-07. Today `findVault` opens the first folder in `vaults/` and the session is one vault. A registry of open vaults: the personal one, which unlocks first, and team vaults from `team-vaults/`, opened with its identity. Per-vault sync, storage settings, filters, expiry reminders and quarantine; everything locks together. Each open vault says whether it can be edited and why not; the existing list, detail and editor screens respect that, so the private package needs no copies of them. Start over names the team vaults it affects. AC: with no team vault, every existing test and golden passes unchanged. **Result:** the session holds every open vault, one in front; per-vault sync and storage came with P8-09.
- **P8-09 · Identity in the personal vault** **[public]** (1.5d). D: P8-02, P8-08. Create it on first use; keep `team_identity` and `team_vault` items out of lists, search, exports and the agent bridge; merge `team_vault` by version. Public because **every** build has to do it: somebody who uses an official build at work and a public one at home syncs the same personal vault, and a build that doesn't know these items would list the identity, offer it to agents and let it be deleted. AC: a second device opens the team vaults after syncing the personal vault; agents can't see either item. **Result:** done; the service that opens and syncs team vaults is here too, off in the public app.
- **P8-10 · Vault switcher** **[public]** (2d). D: P8-08. Choose a vault in the desktop sidebar and on phones; always show which vault is open. Agent requests name the vault. AC: goldens on all kits. **Result:** desktop only (frame T01); phones have no team vaults.
- **P8-11 · Create a team vault** **[private]** (1.5d). D: P8-09, P8-10. Name and storage; refuses storage without conditional writes; offers a printed owner; reminds while there is only one owner. **Result:** frames T02, T03. The printed page also has the invitation: without it a new device can't tell the real vault from a forged one.
- **P8-12 · Join request and invitation** **[private]** (2d). D: P8-09. Show, scan and paste both; compare fingerprints, each way, before anything is added or opened; storage settings through pairing, with the advice to make a key per member. AC: no path adds a member or opens a vault without the confirmation. **Result:** frames T04, T06, T07. As texts to copy; no QR, since computers have nothing to scan with.
- **P8-13 · Members** **[private]** (2.5d). D: P8-07, P8-12. The list with roles and fingerprints; add, change role, remove. Says what `viewer` doesn't guarantee, and that one owner is a risk. "Removed" appears only once the bucket has the new list. AC: widget tests for a lost race, offline, the last owner, and being removed. **Result:** frames T05, T08.
- **P8-14 · Move or copy an item into a team vault** (2d). **[public]** the operation on two open vaults, with its tests; **[private]** the menu command and sheet. D: P8-10, P8-17. Item, files and app; new ids in the other vault. Copy is the default. Move says that the personal vault's older synced copies may remain. Moving out of a team vault says that members may have copies. AC: a failure part way never leaves the item in neither vault. **Result:** frame T10.
- **P8-15 · "Replace these credentials" after a removal** (1.5d). **[private]** D: P8-13. Lists every item in the vault at the time of the removal, with what SPEC §11.10 requires the app to say. Ticking one off is the user's statement, not a check. AC: no wording suggests that removal un-shared anything. **Result:** frame T09; on this device only, sealed with the personal vault's key.

The split:
- **P8-17 · Plug-in point** (1.5d). **[public]** D: P8-08. `TeamFeatures`, an interface in `lib/`, and `teamFeaturesProvider` in `lib/data/providers.dart`, whose default offers nothing. It can add commands to the vault switcher, the Vault menu and an item's context menu, buttons beside what stopped a vault, a strip under the toolbar, and a rule for which team vaults can be edited (`EditPolicy`). Its screens are sheets, so it needs no routes, and no Settings pane: macOS's Settings window runs apart from the vault and is about the personal one. `main()` becomes a thin call to a startup function that takes extra overrides, so the private entry point reuses it, the macOS Settings window's second engine included. What it passes out are requests: adding a member through it takes the fingerprint the user confirmed. AC: with the default, every existing test and golden passes unchanged; a fake `TeamFeatures` in the tests shows up in each slot on desktop and phone; no public file imports or names `devvault_team` outside `.gitignore`, `tool/release/` and the release workflow. **Result:** done.
- **P8-18 · Official build** (2d). **[public]** the pipeline, **[private]** its own CI. D: P8-17. `tool/release/with_team.sh` checks out `binary-castle/devvault-team` into the git-ignored `packages/devvault_team/` at the commit named in `tool/release/team_ref` (so a tag always builds the same thing), writes the git-ignored `pubspec_overrides.yaml` with the public workspace list plus that package, and runs `flutter pub get --enforce-lockfile`. `release.yml` gets a read-only deploy key as a secret and passes `-t packages/devvault_team/lib/main.dart` to every desktop `flutter build`; iOS and Android stay the public app (ADR-0008, answer 9). Without the secret (forks, pull requests) it builds the public app, as it does now. On a version tag a missing secret **fails** the job: a release without the team features would take them away from everybody who updates. The private repository's CI checks out this one and runs analyze, tests and goldens against `main`, on its own changes and daily. `docs/release.md` covers the key, the pin and the order of a release across two repositories. AC: CI here passes with no access to the private repository; a script finds no `devvault_team` in the public build and finds it in the official one, on each desktop OS; `--enforce-lockfile` fails when the private package adds a dependency; a tag build without the key fails; the release log prints no private source. **Result:** `release.yml` adds the package once `tool/release/team_ref` names a commit; it says `none` until the owner decides to ship. Official and public macOS builds checked; Windows and Linux not built.

The licence, all in the private repository. Nothing in SPEC §11 or `vault_core` knows about licences:
- **P8-19 · Licence file** (2d). **[private]** D: P8-18. Its format, written down in that repository: a version, a licence id, the name it was sold to, the number of seats, when it was issued and until when updates are included, with an Ed25519 signature over the exact bytes and its own signing label, so that no other signature of ours passes for one. Checked offline against the public keys in the build (more than one, so a key can be replaced). A licence covers **every version released before its updates end, for ever**: the build carries its own release date, and the device's clock isn't asked. Seats are compared with the members in the signed list. The signing key and the generator stay outside both repositories. AC: a changed, truncated or re-signed file is refused; an older build still works after the updates end; no build or repository contains the signing key; a licence never appears in a log. **Result:** done, without a production key: `productionLicenceKeys` is empty, so no licence is valid in any build yet.
- **P8-20 · Trial and read-only** (2d). **[private]**, on the edit state from P8-08. D: P8-13, P8-19. A trial starts when the user starts it, on that device, and the app shows its end date. When neither a trial nor a licence covers a team vault, it becomes **read-only**: sync still pulls, and reading, copying, exporting and agent reads work as before. Adding people and changing items stop. Removing a member and rotating the key keep working (ADR-0008, answer 8). Every member counts as a seat, viewers too (a default, ADR-0008). With more members than seats, adding is refused and nothing else changes. The app never deletes, hides or locks anything over a licence, and says what to do about it. AC: tests for each state, for going back and forth between them, for edits that hadn't synced when the trial ended (they are kept and pushed), and for a device that is offline; a personal vault is never affected. **Result:** done (frame T11). A trial is 30 days, a default.

- **P8-16 · Gate + security review** (2d). **[both]** D: all. The gate above, an independent review of SPEC §11, the core and the private screens that add and remove people, README *Security model* and what the official build contains that this repository doesn't, CHANGELOG. **Result:** `docs/acceptance/p8.md`: the walk passes on macOS, also against a real S3 server. The gate itself, and an independent review, are still open.

**Later:** iCloud backend, Go CLI (grows out of `tools/vectorcheck`).

**Critical path:** M0-02 → P0-02…P0-05 → P0-10 → P0-11 → P1-01 → P1-08 → P1-18 → P2-07 → P2-14 → P3-07 → P4-09.

---

## 5. Risks
| Risk | Mitigation |
|---|---|
| JKS/JCEKS parsing in Dart (no library, proprietary KeyProtector) | Test-first against keytool fixtures. Certs in JKS are plaintext, so fingerprints and expiry work without a password. JCEKS key-password check is optional. |
| libsodium on 5 platforms (sodium 4 compiles it with build hooks: needs a C toolchain incl. Android NDK; Argon2id in isolates) | P0-02 and P0-15 early; `VaultCrypto` interface keeps call sites independent of the library; vault_core CI on macOS, Windows and Linux. |
| Argon2 p=1 vs. planned p=4 | ADR-0003. Params live in vault.json so they can be raised later; matches Go `argon2.IDKey(threads=1)`. |
| macOS sandbox + keychain (`-34018` unsigned, drag-out) | Entitlements in M0-03; dogfood signed builds only; Save-as is the guaranteed export path. |
| S3 conditional-write variance (AWS 409, B2/MinIO support) | Capability probe, write-then-verify fallback with a warning, MinIO conformance in CI, field merge as a second line of defence. |
| Dart can't zero memory | `SecureKey` for VK/KEKs; drop the index on lock; decrypt secrets lazily on reveal; documented in SPEC/README. |
| Linux without a Secret Service; Windows Credential Manager limits | Detect and degrade (ask every session); stored items are small. |
| Biometrics (local_auth is only a UI prompt) | Bind the VK through keychain/keystore access control; invalidate on enrolment change. |
| Desktop notifications maturity | A pure notification plan plus a ledger make the ≤2 rule testable without the OS. |
| PKCS#12 variants (legacy RC2, empty vs. null password) | Multiple fixtures; try both; fall back to Generic File plus the stored password. |
| Official builds differ from the public source | The private package adds screens only: crypto, format and sync are public and tested here; its dependencies show in the public lockfile; its commit is pinned per release; the README says so (P8-16, P8-18). |
| Taskboard integrity | Append-only rows, fresh UUIDs, atomic rename, keep `tombstones`. |
