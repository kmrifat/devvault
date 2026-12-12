# DevVault vault format, version 1

Status: **v1, in development**. This document is the contract between the
DevVault app (`packages/vault_core`), the future Go CLI and any other client.
A change to anything here is a format change: it needs a SPEC update and new
test vectors (`docs/format/vectors/`) in the same PR.

The key words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

---

## 1. Goals and threat model

A vault holds developer credentials: typed records ("items") and the original
files they came from ("blobs"). A **personal** vault belongs to one user and
is what §1–§10 describe. A **team** vault is shared; §11 says what differs. The same layout is used on
local disk and in the user's S3-compatible bucket.

**Protects against:**
- the storage provider;
- a leaked bucket, or stolen S3 credentials;
- a stolen, locked device (with a device-bound unlock, §9.1, this rests on
  the platform's secure hardware and biometrics).

Without the master password or the recovery key, no item, field, file name or
file content can be read.

**Detects:**
- any modified ciphertext, header or associated data;
- an object moved into another object's slot (AAD binding);
- a wholesale replacement of the vault key, via the device-pinned key
  fingerprint (§4.4).

**Does not protect against:**
- Malware on an unlocked device. Dart cannot reliably zero memory, so
  clients limit exposure (auto-lock, clipboard clearing, dropping decrypted
  state on lock) rather than claim otherwise.
- **Metadata leaks:** the provider sees the number of objects, their sizes,
  when they change, and the vault id.
- Rollback of a single object to an older, still-valid version by someone
  with bucket write access. Sync detects it as a stale write (§7); it is not
  cryptographically prevented in v1.

---

## 2. Primitives

All primitives come from libsodium 1.0.20 or later. Clients MUST NOT
substitute their own implementations of these algorithms.

| Purpose | Primitive | libsodium API |
|---|---|---|
| Password KDF | Argon2id v1.3 | `crypto_pwhash` with `ALG_ARGON2ID13` |
| Recovery KDF | HKDF-SHA256 (RFC 5869) | `crypto_kdf_hkdf_sha256_extract` / `_expand` |
| Encryption | XChaCha20-Poly1305-IETF | `crypto_aead_xchacha20poly1305_ietf_*` |
| Key fingerprint | BLAKE2b-256, keyed | `crypto_generichash` |
| File integrity | SHA-256 | (any implementation) |
| Randomness | OS CSPRNG | `randombytes_buf` |

Sizes:
- keys are 32 bytes;
- nonces are 24 bytes, freshly random for every encryption;
- the AEAD tag is 16 bytes;
- the Argon2id salt is 16 bytes.

Random nonces are safe across devices: with 192 bits, collisions are not a
practical concern even though no server coordinates the devices. This is why
XChaCha20 is used rather than AES-GCM (96-bit nonces).

---

## 3. Layout

```
<vault_id>/
  vault.json                    plaintext header (§4)
  items/<object_id>.enc         encrypted item record (§6.1)
  apps/<object_id>.enc          encrypted app record (§6.2)
  organizations/<object_id>.enc encrypted organization record (§6.7)
  blobs/<object_id>.enc         encrypted file bytes, immutable (§6.3)
  tombstones/<object_id>.enc    encrypted deletion marker (§6.4)
```

- `vault_id` and every `object_id` are random **UUIDv4**, lowercase, in
  canonical 8-4-4-4-12 form. Object ids are never derived from content: a
  content hash would reveal that two items hold the same file.
- A tombstone's `object_id` is the id of the item, app or organization it
  deletes.
- **Blobs are immutable.** Replacing a file writes a new blob under a new id
  and points the item at it. Unreferenced blobs are garbage-collected after a
  grace period (P2). An item's attachments, the versions in its `conflict`
  and an app's `icon_blob_id` are references.
- Local storage mirrors this layout. Device-local state (sync bookkeeping,
  the pinned key fingerprint) lives **outside** the `<vault_id>/` tree and is
  never uploaded:
  - `<vault_id>.rotation`: the key-rotation journal (§9);
  - `<vault_id>.sync/state.json`: the etag and `rev` of every remote object
    as last synced, the keys changed locally since, and the storage's
    probed capabilities;
  - `<vault_id>.sync/base/<path>`: each object's ciphertext exactly as last
    synced, the common ancestor for a three-way merge. It is already
    encrypted and bound to its slot, so it needs no further protection.
  - other files a client keeps beside a vault and that hold something
    private are sealed with the VK: `nonce(24) || XChaCha20-Poly1305(bytes,
    AAD = "devvault/v1/local|" purpose "|" vault_id)`.

---

## 4. `vault.json`

UTF-8 JSON, the only plaintext object. It holds everything needed to derive
the vault key, and nothing about the contents.

```json
{
  "format": "devvault",
  "format_version": 1,
  "vault_type": "personal",
  "vault_id": "7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e",
  "created_at": "2026-10-07T09:00:00Z",
  "kdf": {
    "alg": "argon2id13",
    "ops_limit": 3,
    "mem_limit": 67108864,
    "salt": "<base64, 16 bytes>"
  },
  "wrapped_vk_password": "<base64 envelope>",
  "wrapped_vk_recovery": "<base64 envelope>",
  "vk_id": "<hex, 32 bytes>"
}
```

| Field | Rule |
|---|---|
| `format` | MUST be `"devvault"`. |
| `format_version` | Integer. `1` for a personal vault, `2` for a team vault (§11.6). Readers MUST refuse a version they don't know. |
| `vault_type` | MUST be `"personal"` when `format_version` is `1`. Readers MUST refuse anything else. (Clients up to 1.3.1 didn't check it, which is why team vaults have their own version.) |
| `kdf.alg` | MUST be `"argon2id13"`. |
| `kdf.ops_limit` | Integer, **1 ≤ ops ≤ 10**. Default 3. |
| `kdf.mem_limit` | Bytes, **8 MiB ≤ mem ≤ 1 GiB**. Default 64 MiB. |
| `kdf.salt` | Standard base64 with padding, exactly 16 bytes. |
| `wrapped_vk_*` | Standard base64 of an envelope (§5). Object type `vk_wrap_password` / `vk_wrap_recovery`; object id = `vault_id`. |
| `vk_id` | Fingerprint of the vault key (§4.4). |

- Readers MUST reject KDF parameters outside these bounds **before**
  running the KDF. This stops a tampered header from forcing a device to
  allocate gigabytes of memory.
- Parallelism is always 1, because libsodium's Argon2id has no parallelism
  setting (ADR-0003).
- Writers MUST preserve fields they don't understand when rewriting
  `vault.json`.

### 4.1 Vault key (VK)

32 random bytes, generated once when the vault is created. It encrypts every
item, app, organization, blob and tombstone. Changing the password does not
change the VK.

### 4.2 Password wrap

```
KEK_pw = Argon2id(password = UTF-8(NFC(master password)),
                  salt = kdf.salt, ops = kdf.ops_limit, mem = kdf.mem_limit,
                  out = 32 bytes)
wrapped_vk_password = envelope(type = vk_wrap_password, id = vault_id,
                               key = KEK_pw, plaintext = VK)
```

The password is normalised to Unicode NFC so the same password typed on
different platforms gives the same key. A password change picks a new salt
and new KDF parameters and rewraps the VK. **It rewrites only
`vault.json`.**

### 4.3 Recovery wrap

```
recovery_key = 32 random bytes, shown to the user once (§8)
PRK     = HKDF-SHA256-Extract(salt = UTF-8(vault_id), IKM = recovery_key)
KEK_rec = HKDF-SHA256-Expand(PRK, info = "devvault/v1/recovery-kek", L = 32)
wrapped_vk_recovery = envelope(type = vk_wrap_recovery, id = vault_id,
                               key = KEK_rec, plaintext = VK)
```

The recovery key has 256 bits of entropy, so no slow KDF is needed. Unlocking
with it MAY be followed by setting a new password (§4.2).

### 4.4 Key fingerprint and pinning

```
vk_id = hex(BLAKE2b-256(key = VK, message = UTF-8("devvault/v1/vk-id")))
```

After a successful unlock a client MUST check that `vk_id` matches the
unwrapped VK, and SHOULD remember `vk_id` per vault on the device.

**Why pinning matters:** someone with bucket write access could replace both
wrapped keys with wraps of a VK of their own under a password of their
choosing. They can't decrypt the existing items, but a device that accepted
the new key would encrypt **new** items to them.

**What clients do:**
- If a pinned `vk_id` changes, the client MUST NOT write anything with the new
  key until the user confirms the change.
- The confirmation SHOULD say that the vault key was rotated on another device,
  or that the bucket may have been tampered with.

A legitimate VK rotation (§9) changes `vk_id` too, so the user on every other
device is asked once.

**Adopting a new key** (a rotation done on another device):
- Sync stops as soon as the remote `vault.json` has the same `vault_id` and a
  different `vk_id`. Nothing local is written or pushed.
- The client asks for the master password and MUST unwrap the *remote*
  `vault.json` with it, checking `vk_id`. Only a genuine rotation passes:
  someone who replaced the wraps doesn't know the user's password.
- Records changed locally and not yet synced are opened with the old VK
  first. The client then builds the vault as the bucket has it, beside the
  local one, merges those records on top (§6.1, ADR-0004), pushes them, and
  only then replaces the local copy. A failure part way leaves the device
  as it was.
- Every blob id in those records (§9) that was in the bucket becomes its
  rotated id; a file that only existed on this device is uploaded as a new
  blob.
- A key kept for device-bound unlock (§9.1) is the old one, and is deleted.

---

## 5. Envelope

Every `.enc` object and every wrapped key uses the same binary envelope:

```
offset  size  field
0       4     magic            "DVLT" (0x44 0x56 0x4C 0x54)
4       1     format_version   0x01
5       1     object_type      see table
6       24    nonce            random
30      n+16  ciphertext       XChaCha20-Poly1305-IETF(plaintext) || tag
```

| `object_type` | Code | Name in AAD | Plaintext |
|---|---|---|---|
| item | `0x01` | `item` | item JSON (§6.1) |
| app | `0x02` | `app` | app JSON (§6.2) |
| blob | `0x03` | `blob` | raw file bytes |
| tombstone | `0x04` | `tombstone` | tombstone JSON (§6.4) |
| VK, password wrap | `0x05` | `vk_wrap_password` | 32-byte VK |
| VK, recovery wrap | `0x06` | `vk_wrap_recovery` | 32-byte VK |
| organization | `0x07` | `organization` | organization JSON (§6.7) |
| member names | `0x08` | `member_names` | names JSON (§11.6), in a team `vault.json` only |

**Associated data**, UTF-8, no trailing newline:

```
AAD = vault_id "|" object_id "|" object_type_name "|" format_version
e.g. "7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e|0d1c…|item|1"
```

A reader MUST take `vault_id`, `object_id` and `object_type` from **where it
found the object**, not from the object itself:
- `vault_id` comes from the vault being opened;
- `object_id` comes from the file name;
- `object_type` comes from the folder.

The reader MUST then:
1. Check that the envelope's magic, version and type byte match, and reject
   it otherwise.
2. Decrypt with the AAD built from those values.

So an object copied into another slot, another type's folder or another vault
fails to decrypt.

Any failure (bad magic, unknown version or type, short input, or
authentication failure) is reported as one error. Clients MUST NOT reveal
which check failed in user-facing messages, and SHOULD quarantine the
object instead of crashing.

---

## 6. Records

Records are UTF-8 JSON objects. Common rules:

- `schema` is the record schema version, `1` in this spec. A reader that
  meets a higher `schema` MUST keep the record unchanged (read-only) rather
  than rewrite it with fields missing.
- Writers MUST preserve unknown fields when updating a record.
- Timestamps are RFC 3339 in UTC with a `Z`, e.g. `2026-10-07T09:00:00Z`.
  Fractional seconds are allowed.
- `rev` is a hybrid logical clock value (§7). `device_id` is the writing
  device's UUID.

### 6.1 Item

```json
{
  "schema": 1,
  "id": "0d1c5e7a-…",
  "type": "android_keystore",
  "title": "Upload keystore",
  "app_id": "a1b2…",
  "platform": "android",
  "environment": "production",
  "tags": ["release", "signing"],
  "fields": {
    "alias":          { "value": "upload", "source": "file" },
    "sha256":         { "value": "FA:C6:…", "source": "file" },
    "store_password": { "value": "…", "source": "user", "secret": true }
  },
  "attachments": [
    { "blob_id": "9e8d…", "filename": "kitchenly-upload.jks",
      "mime": "application/octet-stream", "size": 2614,
      "sha256": "3f9a0c7e…b81dc21e" }
  ],
  "expires_at": "2051-01-14T00:00:00Z",
  "expires_source": "file",
  "notes": "Upload key only.",
  "created_at": "2025-02-03T10:00:00Z",
  "updated_at": "2026-09-12T08:30:00Z",
  "rev": "001757665800000-00000-<device_id>",
  "device_id": "…",
  "conflict": null
}
```

| Field | Rule |
|---|---|
| `type` | One of the wire names in §6.5. An unknown type MUST be kept and shown as a generic item, not dropped. |
| `app_id`, `platform`, `environment` | Optional. `platform` and `environment` are free strings; clients suggest `ios`, `android`, `macos`, `web`, `server` and `production`, `staging`, `development`. |
| `fields` | Map of field key → `{value, source, secret?}`. `source` is `"file"` (parsed from an attachment) or `"user"` (typed in). `secret: true` marks values that are masked, never indexed for search and copied only through the clipboard guard. |
| `attachments[].sha256` | Lowercase hex SHA-256 of the **plaintext** file. Export MUST verify it. |
| `expires_at` / `expires_source` | Both present or both absent. `expires_source` is `"file"` or `"user"`, never anything else. **There is no inferred expiry.** |
| `notes` | Optional string: the user's note, as Markdown (CommonMark) text. Clients MAY render it (§6.6); plain text is valid Markdown, so notes written before clients rendered them stay valid and are stored unchanged. Not secret, but never indexed for search. For a `secure_note` (§6.5) it is the note's whole body. |
| `conflict` | `null`, or what a sync conflict kept until the user resolves it (ADR-0004): `{"versions": [<item record>…], "deletions": [{"rev", "device_id", "deleted_at"}…]}`. `versions` are the losing item records (each without its own `conflict`), sorted by `rev`, unique by `rev`; `deletions` are deletes that lost to an edit, sorted by `rev`. Conflicts accumulate across merges and are cleared only by an explicit choice. |

### 6.2 App

An app is anything the user keeps credentials for: a mobile, web or
desktop app, a backend service, a CLI or tool, a library. Items point at it
with `app_id`.

```json
{ "schema": 1, "id": "a1b2…", "name": "Billing API",
  "organization": "Acme Corp",
  "kind": "backend",
  "color": "teal",
  "bundle_ids": ["com.acme.billing"], "package_names": [],
  "identifiers": [
    { "kind": "domain", "value": "api.acme.com" },
    { "kind": "repository", "value": "github.com/acme/billing-api" }
  ],
  "notes": "Rotate the **Stripe** keys every 90 days.",
  "icon_blob_id": null,
  "created_at": "…", "updated_at": "…", "rev": "…", "device_id": "…" }
```

| Field | Rule |
|---|---|
| `name` | Required string. |
| `organization` | Optional string: who the app is for (an employer, a client), as the user typed it. Never defaulted or inferred. It names an organization (§6.7). |
| `kind` | Optional string, chosen by the user, never inferred: `mobile`, `web`, `desktop`, `backend`, `cli` (CLI or tool), `library`, `other`. A value a reader doesn't know MUST be kept and MAY be shown as it is. |
| `color` | Optional string, chosen by the user, never inferred: the colour of the app's badge, by name: `orange`, `blue`, `purple`, `teal`, `green`, `rose`. Each client draws a name in its own palette. Without it a client picks a colour from the app's `id`, the same on every device. A name a reader doesn't know MUST be kept; the reader then shows the colour it would without one. |
| `bundle_ids` | List of strings: Apple bundle IDs. Always written, `[]` when empty. |
| `package_names` | List of strings: Android package names. Always written, `[]` when empty. |
| `identifiers` | Optional list of `{"kind": string, "value": string}`: every other identifier. Kinds: `domain`, `url`, `repository`, `other`. An entry of a kind a reader doesn't know MUST be kept, in place, with any extra fields it has. |
| `notes` | Optional string: the user's note about the app, as Markdown (CommonMark) text, rendered like an item's `notes` (§6.6). Not secret, but never indexed for search. |
| `icon_blob_id` | Optional blob id. |

`organization`, `kind`, `color`, `identifiers` and `notes` were added
within schema 1: they are optional, so a record without them is valid and
means "not set", and readers that predate them keep them as unknown fields
(§6).
Readers MUST treat a missing field, `null`, `""` (for `notes`, also white
space only) and (for `identifiers`) `[]` the same.

**Identifiers.** Taken together, an app's identifiers are one list of
(kind, value) pairs, where `bundle_ids` holds the kind `bundle_id` and
`package_names` the kind `package_name`. A reader shows them in this
order: `bundle_ids`, then `package_names`, then `identifiers` in stored
order. All of them, and `organization`, are searchable metadata: none of
them is secret.

**Writer rules.** A writer normalizes every app record it writes. The same
rules applied by a reader give what the writer would store.

1. `organization`, `kind`, `color` and `notes` are trimmed (Unicode white
   space at both ends). If the result is empty, or the field is `null`, it is left
   out. Inside `notes`, nothing else changes: line breaks and Markdown are
   kept as typed.
2. Each identifier's `kind` and `value` are trimmed. An entry whose kind or
   value is then empty is dropped.
3. Bundle IDs and package names MUST be written in `bundle_ids` /
   `package_names`, never in `identifiers`, so that readers that predate
   `identifiers` still see them. An `identifiers` entry of kind `bundle_id`
   or `package_name` is moved to the end of its array (its extra fields,
   if any, are dropped).
4. Within a kind, a value that repeats one before it (after trimming;
   compared exactly, case-sensitively) is dropped. The first is kept, so
   order is otherwise preserved.
5. `identifiers` is left out when it ends up empty.

A record that uses none of the new fields therefore encodes exactly as it
did before they existed. `docs/format/vectors/vectors.json` (`app_records`)
holds records as a writer might have stored them, each with the exact
plaintext a conforming writer stores for it (`canonical`: compact, keys
sorted) and the identifier list a reader shows. A field of the wrong JSON
type (for example an `identifiers` entry without a string `value`) makes
the record unreadable, like any other malformed record (§10).

**Older clients.** A client that predates these fields reads `bundle_ids`
and `package_names` as before, and keeps `organization`, `kind`, `color`,
`identifiers` and `notes` unchanged when it rewrites the record (§6). It cannot merge
them field by field: when it merges a concurrent edit (ADR-0004), its local
copy of those fields wins as a whole.

**Merging.** `name`, `organization`, `kind`, `color`, `notes` and
`icon_blob_id` merge like item fields: the side that changed since the base wins, and on a clash the
local value stays (apps have no conflict slot). `bundle_ids`,
`package_names` and `identifiers` merge as sets per kind: everything either
side added, minus what either side removed since the base.

### 6.3 Blob

The plaintext is the original file, byte for byte. Its name and type live in
the referencing item's attachment entry, not in the blob. Maximum plaintext
size in v1 is **25 MiB**: blobs are sealed in one AEAD call.

### 6.4 Tombstone

```json
{ "schema": 1, "id": "0d1c…", "kind": "item",
  "deleted_at": "2026-10-07T09:00:00Z", "rev": "…", "device_id": "…" }
```

`kind` is `"item"`, `"app"` or `"organization"`. Writing a tombstone
removes the record file. Blobs are left for garbage collection.

### 6.5 Item types

| Wire name | File(s) | Expiry from |
|---|---|---|
| `apple_auth_key` | `.p8` | none (doesn't expire) |
| `apple_certificate` | `.p12`, `.cer` | certificate `notAfter` |
| `provisioning_profile` | `.mobileprovision` | plist `ExpirationDate` |
| `android_keystore` | `.jks`, `.keystore`, PKCS#12 | certificate `notAfter` |
| `firebase_config` | `google-services.json`, `GoogleService-Info.plist` | none |
| `gcp_service_account` | service-account `.json` | none in file; user may set one |
| `oauth_client` | `client_secret_*.json` | none |
| `ssh_key` | OpenSSH private key (`id_ed25519`, `id_rsa` …) | none (OpenSSH keys don't expire) |
| `generic_file` | anything | user only |
| `generic_secret` | none (typed in) | user only |
| `secure_note` | none (typed in) | user only |
| `team_identity` | none (made by the client) | none; not a credential, see §11.3 |
| `team_vault` | none (made by the client) | none; not a credential, see §11.8 |

**Secure notes.** A `secure_note` item is a standalone note: its body is
the item's `notes` (§6.1), Markdown text under the rules of §6.6. It has no
attachment and needs no fields (a writer MAY still store fields, which
are read like any item's). It belongs to an app through `app_id`, or to
none ("No app"), like any item. Its title is searchable like any title; its
body, being `notes`, never is.

`secure_note` was added within schema 1. A client that predates it keeps
such an item and shows it as a generic item (§6.1, `type`), and rewrites it
with its `type` and `notes` unchanged.

### 6.6 Notes

An item's `notes` (§6.1, the whole body of a `secure_note`, §6.5), an
app's `notes` (§6.2) and an organization's `notes` (§6.7) are Markdown text
(CommonMark). The stored string is what the user typed; the format doesn't
change it beyond the trimming §6.2 and §6.7 ask of apps and
organizations. A client MAY show notes as plain text or render them. A
client that renders them MUST NOT let a note reach outside the device or
run anything:

- **No remote fetches.** Images are never loaded, from the network or from
  disk: a client shows their alt text (or the URL) instead.
- **No HTML.** Raw HTML, inline or as a block, is shown as the text it is,
  never interpreted.
- **Links don't open on their own.** A link is shown with its URL, and is
  followed only after a separate, explicit action of the user (in DevVault:
  a confirmation, then the system's browser).

Notes are not secret, but they can hold anything the user typed: they are
never indexed for search, logged or sent to analytics.

### 6.7 Organization

An organization is who apps are for: an employer, a client. Apps belong to
one by name, through their `organization` (§6.2). An organization record
declares that an organization with that name exists, so it can exist with
no apps; it holds no list of its apps.

```json
{ "schema": 1, "id": "183b…", "name": "Globex",
  "notes": "Invoices go to **billing@globex.example**.",
  "created_at": "…", "updated_at": "…", "rev": "…", "device_id": "…" }
```

| Field | Rule |
|---|---|
| `name` | Required string, trimmed (Unicode white space at both ends) like an app's `organization`. Empty after trimming makes the record unreadable (§10). Compared exactly, case-sensitively. |
| `notes` | Optional string: the user's note about the organization, as Markdown (CommonMark) text, rendered like an item's `notes` (§6.6). Not secret, but never indexed for search. |

`notes` was added within schema 1, like an app's (§6.2). A writer trims it
(Unicode white space at both ends) and leaves it out when the result is
empty or the field is `null`; inside it, nothing else changes: line breaks
and Markdown are kept as typed. Readers MUST treat a missing `notes`,
`null`, `""` and white space only the same. A `notes` that is not a string
makes the record unreadable (§10). A client that predates it keeps it as an
unknown field (§6) when it rewrites the record, and its local copy wins as
a whole when it merges a concurrent edit.

Records with the same name (one organization, see below) each keep their
own `notes`: a client MUST NOT drop one record's note in favour of
another's.

**What an organization is.** The organizations of a vault are the names of
its organization records together with every app `organization`, each name
once. A name can exist through records alone (an organization with no
apps), through apps alone (written before organization records, or by an
older client), or both. Records with the same name (created on two devices
at once, or after a rename to a name that already had one) are one
organization.

**Operations.** Clients run each of these as one operation:
- **Rename:** rewrite every record with the old name to the new one (or
  create one when there was none) and every app whose `organization` is
  the old name.
- **Delete:** tombstone every record with the name (§6.4, `kind`
  `"organization"`) and clear `organization` on every app that names it.
  The apps and their items stay.

**Merging.** `name` and `notes` each merge like an app's fields (§6.2):
the side that changed since the base wins, and on a clash the local value
stays. A tombstone deletes the record, edited or not, `notes` included:
unlike an item, an organization record holds nothing secret and no file.

**Older clients.** A client that predates organization records ignores
`organizations/` objects. It still groups apps by their `organization`, but
doesn't show organizations without apps. A key rotation (§9) run by such a
client doesn't re-encrypt `organizations/` objects, and newer clients then
quarantine them (§5): after a rotation from an older client, organizations
without apps are lost. Organizations that have apps survive through the
apps.

---

## 7. Hybrid logical clock (`rev`)

```
rev = wall_ms (15 decimal digits, zero-padded)
      "-" counter (5 decimal digits, zero-padded)
      "-" device_id
e.g.  001759827600000-00000-2530b979-e992-4aaf-8aac-52a2ce7abaf4
```

- Plain string comparison of two revs gives their causal order. The device
  id breaks ties.
- On every local write:
  - `wall_ms = max(previous.wall_ms, now)`;
  - `counter` increments when `wall_ms` didn't advance, and resets to 0 when it did.
- On reading a remote rev:
  - the local clock moves to `max(local, remote)` and then ticks;
  - a remote `wall_ms` more than 24 hours ahead of the local clock is accepted
    but reported, because it points at a wrong clock.

Sync (P2) uses `rev` and S3 conditional writes to detect concurrent edits; see
ADR-0004 for the merge rules.

---

## 8. Recovery key encoding

The 32-byte recovery key is shown and typed as text:

```
checksum = first 20 bits of SHA-256(recovery_key)
text     = Crockford-base32(recovery_key || checksum bits), 56 characters
shown    = 14 groups of 4 joined by "-", e.g. K7QF-2M9X-RT4C-…
```

- **Alphabet:** Crockford base32, `0123456789ABCDEFGHJKMNPQRSTVWXYZ`.
- **Bit layout:** 256 key bits followed by 20 checksum bits, read most
  significant bit first. That's 276 bits; the 4 trailing pad bits are zero, so
  the whole is 280 bits, or 56 characters.
- **Parsing:**
  - case-insensitive;
  - `I` and `L` read as `1`, `O` reads as `0`;
  - spaces and `-` are ignored.
- A checksum mismatch is reported as "this recovery key has a typo" before any
  decryption is attempted.

---

## 9. Operations

| Operation | Objects written |
|---|---|
| Create vault | `vault.json` |
| Change password / reset after recovery | `vault.json` only |
| Add or edit an item | `items/<id>.enc`, plus a new blob when a file is added or replaced |
| Delete an item | `tombstones/<id>.enc`, and `items/<id>.enc` is removed |
| Add an organization | `organizations/<id>.enc` |
| Rename an organization | each `organizations/<id>.enc` with the old name, or a new one if there was none, and each `apps/<id>.enc` that names it |
| Delete an organization | `tombstones/<id>.enc` for each of its records, which are removed, and each `apps/<id>.enc` that names it, without `organization` |
| Replace the recovery key | `vault.json` only |
| Rotate the vault key | journal (device-local), every blob re-encrypted under a **derived new** id, every item, app, organization and tombstone re-encrypted in place, `vault.json` written **last**, then the journal and old blobs deleted |

**Rotation rules:**
- Rotation needs the master password. It creates a new VK **and a new
  recovery key**: after a suspected compromise the old recovery key must stop
  working.
- Before touching any object, the client writes a device-local journal next
  to (not inside) the `<vault_id>/` folder, holding the new VK and new
  recovery key:
  ```
  journal = nonce(24) || XChaCha20-Poly1305(new_vk || new_recovery_key,
            AAD = "devvault/v1/rotation-journal|" vault_id "|" old vk_id,
            key = old VK)
  ```
- **Blobs** are re-encrypted under derived ids:
  `new_id = UUIDv4 bits over BLAKE2b-256(key = new VK,
  "devvault/v1/rotated-blob|" old_id)`. A resumed rotation finds the blobs it
  already wrote.
- **Records:** each item, app, organization and tombstone is opened with
  the old VK (or skipped if the new VK already opens it), every blob id in
  it is replaced by the derived one, and the record is re-encrypted in
  place. The blob ids in a record are:
  - an item's `attachments[].blob_id`;
  - the `attachments[].blob_id` of each of its `conflict.versions[]`;
  - an app's `icon_blob_id`.
- **References an earlier client left behind.** DevVault up to 1.3.1 replaced
  only an item's own attachments. A conflict's versions and an app's icon
  kept the old id, while the blob moved. When a record names a blob that
  doesn't exist, a reader SHOULD look for it under the id derived from that
  one with the **current** VK. Garbage collection MUST count that blob as
  referenced, and the next rotation MUST derive the new id from where the
  blob is, not from the old reference.
- `docs/format/vectors/vectors.json` (`rotated_records`) holds records and
  the exact plaintext a rotation to the VK `vk_hex` makes of each.
- `vault.json` is written last: new KDF salt, both wraps for the new VK, a
  new `vk_id`. Then the journal and the old blobs are deleted.
- **Resuming:** a password unlock that finds a journal it can open finishes
  the rotation and offers the new recovery key to the user. A journal that
  the current VK can't open belongs to a rotation that already replaced
  `vault.json`, and is deleted.
- **Crash safety:**
  - a crash before the journal lands leaves the vault untouched;
  - a crash at any later point is finished on the next unlock.
- A recovery key can also be replaced on its own (`vault.json` only).

**Local writes:**
- A local write MUST be atomic: write a temporary file in the same folder,
  flush it to disk, then rename it over the target.
- A reader MUST never see a partly written object.

### 9.1 Device-bound unlock

A client MAY keep the raw VK on a device so that Face ID, Touch ID or a
fingerprint can open the vault without the master password. This is a
device-local convenience. It changes nothing in the vault or the bucket.

- The VK MUST be held only by the platform's hardware-backed key store, and
  only behind a biometric check that is invalidated when the enrolled
  biometrics change:
  - Apple: a Keychain item with `.biometryCurrentSet`, `ThisDeviceOnly`.
  - Android: a Keystore key with per-use `BIOMETRIC_STRONG` authentication
    and `setInvalidatedByBiometricEnrollment(true)`. The key wraps the VK.
- The stored VK MUST NOT be synced or backed up. Turning it on needs an
  unlocked vault.
- Before use, the client MUST check the VK against `vk_id` (§4.4). A
  mismatch means the key was rotated; the stored VK is deleted and the master
  password is asked for.
- The stored VK MUST be deleted when:
  - the password is changed or reset;
  - the VK is rotated;
  - the user turns the feature off.
- An interrupted rotation is not resumed by a device-bound unlock. Resuming
  needs the password.

---

## 10. Conformance

A conforming reader:

1. Parses `vault.json` and rejects unknown `format` / `format_version` and
   out-of-bounds KDF parameters.
2. Derives KEK_pw (or KEK_rec), opens the wrapped VK, and checks `vk_id`.
3. Opens every `items/`, `apps/`, `organizations/` and `tombstones/` object
   using AAD built from its location, and quarantines anything that fails.
4. Opens blobs on demand and verifies the attachment's `sha256`.
5. Keeps unknown fields and unknown types.
6. Reads an app's identifiers from `bundle_ids`, `package_names` and
   `identifiers` together, and normalizes app records as §6.2 says.

The test vectors in `docs/format/vectors/` (P0-14) cover every step above,
plus a complete `mini-vault/` that a conforming reader can unlock with the
password `correct horse battery staple`. Its `mini-vault.json` lists each
app record's fields (`app_records`), including an app with an
organization, a kind, identifiers and Markdown notes, each organization
record's name (`organizations`) and fields (`organization_records`):
Globex, which has no apps and has Markdown notes, and a `secure_note` item
in Billing API, whose Markdown body is its `notes`, with no attachment
(each item's `notes` is in `items`). Acme Corp has no record; it exists
through an app. `vectors.json` also has `organization_records`:
organization records as a writer might have stored them, with the bytes a
conforming writer stores when it rewrites them (§6.7).

---

## 11. Team vaults

A **team vault** is a vault that several people open, each with their own
keys. It has its own vault id and its own VK. Its layout (§3), envelope (§5),
records (§6), clock (§7) and merge rules (ADR-0004) are those of a personal
vault. What differs is `vault.json` and everything about keys. The reasons
are in ADR-0008.

**Status: in development**, not used by any released client yet.

### 11.1 Threat model

In addition to §1, a conforming client **detects and refuses**, without
trusting the storage:
- a member, role or public key that no owner of the vault signed for;
- a member list older than the newest one the device accepted, or a
  different list under the same version;
- a VK other than the one the signed list names;
- a join request or an invitation swapped on the way, when people compare
  the fingerprints (§11.4).

It **does not protect against**:
- a member reading, keeping or passing on anything in the vault, or the VK;
- a member with write access to the bucket changing or deleting records,
  whatever their role, or writing any `device_id`. Records aren't signed, so
  clients MUST NOT present a record's `device_id` as proof of who wrote it;
- a dishonest owner;
- what a removed member already copied;
- a removed **owner** signing a list for a device that hasn't yet seen the
  removal, or a **demoted** one for a device that hasn't seen that, if they can
  still write to the bucket;
- the storage serving an old state for ever. A device can't know that
  something newer exists.

**Metadata:** the storage also sees the number of members, their random ids,
roles and public keys, and when each list was signed. Names are encrypted
(§11.6).

### 11.2 Primitives

In addition to §2, all from libsodium:

| Purpose | Primitive | libsodium API |
|---|---|---|
| Signatures | Ed25519 | `crypto_sign_seed_keypair`, `crypto_sign_detached`, `crypto_sign_verify_detached` |
| Member key | X25519 | `crypto_scalarmult_base` |
| VK wrap for a member | Sealed box (X25519, XSalsa20-Poly1305) | `crypto_box_seal`, `crypto_box_seal_open` |

Sizes: public keys are 32 bytes, signatures 64, and a sealed box adds 48.

Every string that goes into a hash, a signature or a wrap starts with its own
label, `devvault/team/v1/…`, so bytes made for one purpose are never valid
for another. Below, `||` joins bytes, quoted text is UTF-8, and `\n` is the
single byte `0x0A`.

**JSON in this section** is UTF-8 without a byte order mark. Writers write it
compact with sorted keys, like records (§6). Readers MUST NOT depend on that:
wherever JSON is signed or hashed, it is **the bytes as carried**, and a
reader MUST NOT re-encode it to check it. If a name appears twice in an
object, the last one counts. Base64 is standard, with padding, and readers
MUST refuse the other alphabet; `base64url` is without padding. Integers are
written without a fraction or an exponent, and readers MUST refuse either.

### 11.3 Identity

A person's identity is one 32-byte random **identity seed**. Everything else
is derived:

```
PRK         = HKDF-SHA256-Extract(salt = "devvault/team/v1/identity", IKM = seed)
sign_seed   = HKDF-SHA256-Expand(PRK, info = "devvault/team/v1/identity-sign", L = 32)
box_secret  = HKDF-SHA256-Expand(PRK, info = "devvault/team/v1/identity-box",  L = 32)
sign_public = the Ed25519 public key of crypto_sign_seed_keypair(sign_seed)
box_public  = crypto_scalarmult_base(box_secret)
```

The seed, `sign_seed`, `box_secret` and the Ed25519 secret key MUST only be
stored end-to-end encrypted, and MUST NOT appear in logs, errors or exports
the user didn't ask for.

**Where it is stored.** In the person's personal vault, as an item (§6.1) of
type `team_identity` with one extra top-level field:

```json
{ "schema": 1, "id": "…", "type": "team_identity", "title": "Team identity",
  "identity": { "seed": "<base64, 32 bytes>" },
  "fields": {}, "attachments": [], "…": "…" }
```

- It is an item so that clients that predate it keep, sync, merge and rotate
  it (§6, §9). They show it as a generic item, with no fields.
- A client that knows the type MUST NOT list it with the user's
  credentials, offer it for editing, or give it to an agent or an export. It
  MUST warn before deleting it: an identity nobody has a copy of is gone.
- That goes for **every** item whose type starts with `team_`, known or not,
  in a personal or a team vault: it is something a client keeps for itself.
- `identity` never changes. A new identity is a new item.
- Two devices that were offline can each create one. Both are kept and both
  work. New join requests use the one with the lowest `created_at`, then the
  lowest `id`.
- The key of a printed owner (below) that is typed into a client becomes one
  more `team_identity` item. A client tries every identity it has when it
  opens a team vault; it is in the member list with one of them.
- An `identity` without a `seed` of exactly 32 bytes makes the item
  unreadable as an identity. The client reports it and MUST NOT replace it.

**Printed form.** A seed MAY be shown as text in the form of §8. An identity
kept only on paper can be a member like any other: a spare owner, in case
the others lose their devices.

### 11.4 Fingerprints

People compare these by voice or side by side, over a channel other than the
one that carried the text.

```
fingerprint(kind, bytes) = Crockford-base32(first 100 bits of
    SHA-256("devvault/team/v1/fingerprint|" kind "\n" || bytes))
shown as 5 groups of 4 joined by "-"

identity fingerprint   = fingerprint("identity", sign_public || box_public)
invitation fingerprint = fingerprint("invitation", payload)      (§11.5)
```

The alphabet and bit order are those of §8. There is no checksum: people
compare fingerprints, they don't type them. A client MUST show all 20
characters. Fewer would let an attacker search for a key that matches.

### 11.5 Join request and invitation

Two texts, each carried as a code or a QR. Neither holds a secret. Neither
proves anything until its fingerprint has been compared. Changing either
format needs a new version number in the prefix.

**Join request**, from the invitee to an owner:

```
devvault-join:1:<base64url(signature(64) || payload)>

payload   = {"box_public":"<base64, 32>","name":"Ana","sign_public":"<base64, 32>"}
signature = Ed25519(sign key, "devvault/team/v1/join-request\n" || payload)
```

The signature proves that the sender holds the signing key and ties the name
and the X25519 key to it. `name` is what the invitee typed (§11.6 has the
rules for names).

Reading:
1. Ignore white space at both ends. Refuse text without the prefix, over
   4096 characters, or that isn't base64url of more than 64 bytes.
2. Refuse a payload that isn't a JSON object, or whose keys aren't 32 bytes
   each, or whose `name` breaks the rules.
3. Verify the signature with the payload's own `sign_public`.

Every failure is the same error: "this isn't a join request". The client then
shows the name and the **identity fingerprint**, and the owner confirms that
it matches what the invitee's app shows. The fingerprint covers the keys, not
the name, so the owner also confirms the name. The client MUST NOT add
the member before that.

**Invitation**, from the owner back to the invitee, made from the list that
already has the invitee in it:

```
devvault-team:1:<base64url(payload)>

payload = {"list_hash":"<hex, 32 bytes>",
           "owners":["<base64 sign_public>", …],
           "vault_id":"…","version":7}
```

This is a pin (§11.8): the version and hash of the current list and the
signing key of each of its owners. Reading follows the same steps, up to
65536 characters: refuse a `vault_id` that isn't canonical (§3), a `version`
below 1, a `list_hash` that isn't 64 lowercase hex digits, and no owners, a
repeated owner or more than 256. Every failure is "this isn't an
invitation". The invitee's client shows the **invitation fingerprint**, and
the invitee confirms that it matches what the owner's app shows. The client
MUST NOT open the vault before that.

Why: the invitee's public keys aren't secret, so anybody who controls the
bucket can seal a VK of their own to them. Only the invitation says which
vault, and whose signature, is the right one.

**Storage settings** are not part of either text. They can travel in the
pairing payload (`pairing.md`), which carries S3 keys. A key per member,
limited to the vault's prefix, is better than sharing one (ADR-0008 §6).

### 11.6 `vault.json` of a team vault

```json
{
  "format": "devvault",
  "format_version": 2,
  "vault_type": "team",
  "vault_id": "7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e",
  "member_lists": [
    { "list": "<base64 of the list's bytes>", "signature": "<base64, 64 bytes>" }
  ],
  "wrapped_vk": {
    "<member id>": "<base64, sealed VK>"
  }
}
```

| Field | Rule |
|---|---|
| `format` | MUST be `"devvault"`. |
| `format_version` | MUST be `2`. Clients that know only version 1 refuse it. It is the version of this file. Envelopes keep their own version byte, `1`, also in their AAD (§5). |
| `vault_type` | MUST be `"team"`. Readers MUST refuse any other value, and MUST refuse a version 1 header whose type isn't `"personal"`. |
| `vault_id` | As in §3. MUST equal the id of the vault being opened and the `vault_id` in every list. |
| `member_lists` | 1 to 1024 signed lists, `version` strictly ascending, starting with version 1. The last is the **current** list. Earlier ones are there only for §11.8. |
| `wrapped_vk` | The VK for each member of the current list (§11.7). Not signed: §11.7 says why that is safe. |

There is no `kdf`, no password wrap and no recovery wrap. Readers MUST refuse
a file over 16 MiB before parsing it, and writers MUST check that before they
sign or write one. Top-level fields aren't signed, so anybody with the bucket
can add some: readers ignore those they don't know, and writers MUST **not**
carry them over. Later versions of this format put new fields in the list.

A device that has a vault as personal MUST refuse a team `vault.json` for
that id, and the other way round.

**The list**, before base64:

```json
{
  "members": [
    { "added_at": "2026-12-12T09:00:00Z",
      "box_public": "<base64, 32 bytes>",
      "id": "0d1c5e7a-2b3c-4d5e-8f60-718293a4b5c6",
      "role": "owner",
      "sign_public": "<base64, 32 bytes>" }
  ],
  "names": "<base64 envelope>",
  "previous": null,
  "schema": 1,
  "signed_at": "2026-12-12T09:00:00Z",
  "signed_by": "0d1c5e7a-2b3c-4d5e-8f60-718293a4b5c6",
  "vault_id": "7f3c2d9e-1b4a-4c8f-9e2d-5a6b7c8d9a1e",
  "version": 1,
  "vk_id": "<hex, 32 bytes>"
}
```

```
signature = Ed25519(owner's sign key, "devvault/team/v1/member-list\n" || list bytes)
list_hash = hex(SHA-256(list bytes))
```

| Field | Rule |
|---|---|
| `schema` | `1`. Readers MUST refuse a higher one: they can't tell what it asks of them. |
| `vault_id` | The vault. Stops a list from being used in another vault. |
| `version` | Integer, 1 ≤ version < 2^53. The first list is 1 and each new list is the current one plus 1. |
| `previous` | `list_hash` of the entry before this one in `member_lists` as this list was written, `null` in version 1. So the current signature vouches for the whole history. |
| `vk_id` | Fingerprint (§4.4) of the VK this list goes with. |
| `signed_by` | Id of the signing member. MUST be the owner, in the list before, whose key verifies the signature. In version 1, an owner in the list itself. |
| `signed_at` | When, by the signer's clock. Shown, never used to decide anything. |
| `members` | 1 to 256 entries. No two share an `id`, a `sign_public` or a `box_public`. At least one has the role `owner`. |
| `members[].id` | Random UUIDv4, made when the member is added. Someone added again gets a new one. |
| `members[].role` | `owner`, `editor` or `viewer`. A role a reader doesn't know MUST be kept, and treated as `viewer`. |
| `members[].added_at` | When, by the adding owner's clock. |
| `names` | Envelope (§5), type `member_names` (`0x08`), object id = `vault_id`, key = VK. |

Writers MUST preserve fields they don't understand, in the list and in each
member, when they write the next version. A list that breaks any rule here
makes the whole file unreadable: the reader keeps what it has and reports it.

**Roles.** Only `owner` is enforced by this format (§11.8). A client MUST NOT
let a `viewer` edit and MUST NOT push records for one, but others can't
detect a client that does. Interfaces MUST NOT describe `viewer` as a
guarantee.

**Names.** The plaintext of `names`:

```json
{ "members": { "<member id>": "Ana" }, "schema": 1, "vault": "Acme mobile" }
```

- `vault` is what its creator typed. Each member's name is the `name` of
  their join request, unchanged.
- A name is 1 to 100 code points, with no white space at either end and no
  control characters (U+0000–U+001F, U+007F–U+009F, U+2028, U+2029, U+FEFF,
  and the bidirectional controls U+202A–U+202E and U+2066–U+2069, which can
  make one name look like another) and no unpaired surrogates.
- Names are labels. A reader that can't open `names`, or finds a name
  missing or breaking the rules, shows the member's identity fingerprint
  instead. That is not a reason to refuse the list.

### 11.7 VK wrap for a member

```
context = "devvault/team/v1/vk-wrap|" vault_id "|" member_id "|"
wrapped = crypto_box_seal(context || VK, box_public)
```

With canonical ids the context is 99 bytes and the wrap 179.

Opening, with the reader's own keys and the **verified** current list:
1. Find the member whose `sign_public` and `box_public` are both the
   reader's. None: the reader isn't a member (§11.9).
2. `crypto_box_seal_open` the wrap under that member's id. Check that the
   plaintext is exactly 131 bytes and starts with the context built from the
   vault being opened and that id.
3. Check that `vk_id` (§4.4) of the last 32 bytes equals the list's `vk_id`.

A missing wrap, or a failure in step 2 or 3, is one error: "your key to this
vault can't be opened". It doesn't say which check failed. Another member's
client can repair it: whoever writes `vault.json` seals again for everyone.

A sealed box doesn't say who made it, and needs nothing but a public key to
make. So a VK MUST NOT be used before step 3, and the list MUST be verified
first. Given that, tampering with `wrapped_vk` can only deny access.

A member's public key comes from a join request. `crypto_box_seal` refuses
a `box_public` of low order (such as all zeros), and a writer MUST treat that
as a bad join request.

### 11.8 Verifying the member list

A device's **pin** for a team vault is three values from the newest list it
has accepted: `version`, `list_hash`, and `owners`, the `sign_public` of
every owner in it. The first pin comes from creating the vault, or from an
invitation (§11.5).

On every read of a team `vault.json`, before using any of it, two checks.

**1. Against the pin:**

```
trusted = pin.owners
for each entry in member_lists, ascending by version:
    if version < pin.version:   skip it
    if version == pin.version:  list_hash MUST equal pin.list_hash, else FORKED
    if version > pin.version:   the signature MUST verify under a key in trusted,
                                else UNTRUSTED
    trusted = owners of this list
the current list's version MUST be >= pin.version, else ROLLED BACK
```

**2. The whole history, from version 1:** each entry's `previous` MUST be the
`list_hash` of the entry before it (`null` for the first), and its signature
MUST verify under the key of the member `signed_by`, who MUST be an owner in
the entry before it (for the first, in itself). Anything else is UNTRUSTED.

Check 1 decides who is trusted. Check 2 is for the others: whoever writes the
next version publishes this history again, and without it somebody with the
bucket could alter an entry that this device no longer needs but an offline
one still does.

On success the pin becomes the current list's. On failure the client MUST
NOT change its pin, open a wrap, read or write records in the bucket, or
overwrite the bucket's `vault.json`. It keeps working with its local copy and
tells the user:

| Failure | What the client says |
|---|---|
| Malformed | The vault's member list can't be read. |
| UNTRUSTED | The member list was changed by someone who isn't an owner. |
| ROLLED BACK | The storage holds an older member list than this device has seen. |
| FORKED | The storage holds a different member list under the same version. |

It can't tell an attack from a mistake (such as a bucket restored from a
backup), and SHOULD say so. ROLLED BACK clears when a version arrives that
isn't older than the pin. FORKED clears when a higher version arrives that
the pinned owners vouch for, unless the differing list is one that is kept
(below). Then the way out is a new invitation, compared as in §11.5, which
replaces the pin.

**Which lists to keep.** A writer adding version N+1 after the current list C
keeps every earlier entry, and keeps C too if C is version 1 or if the set of
owners' `sign_public` in C differs from that in the entry before C. Otherwise
C is dropped. So `member_lists` holds version 1, the first list of every new
set of owners, and the current list, and the walk above works from any pin:
dropped lists had the same owners as the entry before them.

**Where the pin lives.** On the device, at `<vault_id>.pin.json`: next to the
`<vault_id>/` folder like the journal (§9), and never uploaded. It is not the
same thing as the local `vault.json`. The pin moves as soon as a list is
verified. The local `vault.json`, with the wrap that opens the local records,
MUST stay until the new VK has been opened and the local copy moved to it
(§11.10); a removed member's stays for good. The person's other devices need
a first pin too. For them the
personal vault has an item of type `team_vault`, under the same rules as
`team_identity` (§11.3), with the invitation payload's fields at top level:

```json
{ "type": "team_vault", "title": "Acme mobile",
  "team": { "list_hash": "…", "owners": ["…"], "vault_id": "…", "version": 7 } }
```

A client MUST update it when it accepts a list with a different set of
owners, and MAY do so at other times. When two versions of it merge, the
`team` with the higher `version` wins as a whole. S3 keys are never stored in
it.

### 11.9 Changing the member list

Only an owner can. Every change makes a new list with `version` + 1 and a new
`names`, seals the VK again for **every** member, and replaces `vault.json`
with **one conditional write** (`If-Match` the version it was read at;
`If-None-Match: *` when creating). A client MUST NOT write a team
`vault.json` unconditionally, and MUST refuse member changes on storage that
doesn't enforce these conditions. After the write succeeds, and not before,
the client takes the new list as its own and reports the change as done.

| Change | Also |
|---|---|
| Create | version 1, the creator is the only member and its owner |
| Add a member | after §11.5; they can read everything already in the vault |
| Change a role | not the last owner's; no rotation |
| Remove a member | rotates the VK (§11.10); not the last owner, and not yourself |
| Rename the vault | its name is in `names` |
| Seal again for everyone | to repair a damaged wrap |

**Leaving.** A client MUST NOT let an owner remove themselves: whoever rotates
the VK knows the new one. To leave, a member asks another owner to remove
them.

**Losing the race** (412): read and verify the new `vault.json`, then apply
the same change to its current list and try again. Give up and tell the user
when it no longer applies: the member is gone or already there, or the signer
is no longer an owner. Two lists MUST NOT be merged.

**Not a member any more.** When a verified list doesn't hold the reader's
keys, the client stops syncing, writes nothing to the bucket and says that
they were removed, when (`signed_at`) and by whom (`signed_by`, if the name
is known locally). It keeps the local copy, which still opens with the old
VK, until the user deletes it.

### 11.10 Rotation

§9's rotation, without a password and without a recovery key. An owner
rotates to remove a member, or on suspicion that the VK leaked.

1. **Sync**, so that no edits are waiting and the local `vault.json` is the
   one that is pinned.
2. **Prepare.** A new random VK and the whole new `vault.json`: the new list
   with the new `vk_id`, signed, `names` sealed under the new VK, and a wrap
   for each member who stays.
3. **Journal**, at `<vault_id>.rotation` like §9:
   ```
   journal = nonce(24) || XChaCha20-Poly1305(state(1) || new_vk || new vault.json bytes,
             AAD = "devvault/team/v1/rotation-journal|" vault_id "|" old vk_id,
             key = old VK)
   ```
   `state` is `0x00` (prepared).
4. **Commit.** Write the new `vault.json` to the bucket, conditionally. A
   vault that doesn't sync skips this.
   - Refused (412): delete the journal. Nothing has changed; start again from
     the new list.
   - No answer: it may or may not have arrived. Keep the journal, and read
     the bucket's `vault.json`, verified as always, before anything else. Its
     `vk_id` is the new one: it is committed. It is the file this was based
     on: write again, or give up and delete the journal. Anything else: treat
     it as refused.
5. **Re-encrypt locally.** Write the journal again with `state` `0x01`
   (committed), then re-encrypt blobs and records exactly as §9, including
   the derived blob ids. From here a client MUST NOT give the rotation up:
   some objects only open with the new VK.
6. Write the local `vault.json`, then delete the journal and the old blobs.
7. **Push** the records and blobs.

A crash before step 3 changes nothing. After it, the journal holds
everything needed to go on, without the owner's identity. A journal that
the current VK can't open belongs to a rotation that already finished
locally, and is deleted. A journal that opens, but whose `vault.json` doesn't
follow the local one or doesn't match the new VK:
- with `state` `0x00` it was overtaken, for example by another owner's
  change. Nothing has been re-encrypted, so it is deleted. If it did reach
  the bucket after all, the new VK is there, sealed to this owner too.
- with `state` `0x01` it is refused and **kept**: it may hold the only key to
  some of the local objects.

**The bucket while a rotation is being pushed** holds objects under both VKs:

- A reader MUST NOT open an object from the bucket with an old VK, apart from
  the one case below. A removed member knows that key and may still be able
  to write to the bucket.
- An object that doesn't open is left as it is and counted as unreadable
  (§5). It MUST NOT be treated as deleted.
  A client SHOULD go on syncing everything else, so that one planted object
  can't stop a vault.
- The rotating device takes **one** listing right after its commit. An object
  that changed since its last pull, still sealed under the old VK, was
  written by someone who had not seen the rotation. It opens it with the old
  VK, merges it (ADR-0004) and pushes it under the new one. After that one
  pass the old VK is destroyed. A removed member whose bucket key still works
  could write in that moment too, so it is better to revoke the key first.

**Adopting it** (every other member): verify the new list (§11.8), open the
wrap, and carry unsynced edits over as §4.4 describes. No password and no
confirmation are needed, since an owner's signature vouches for the new key;
the client SHOULD tell the user. Then, for every object in the bucket that
doesn't open under the new VK and whose etag is the one this device last
synced, it re-encrypts its own copy and pushes it with `If-Match`. So a
rotation is finished even if the device that started it never comes back.

**After a removal** the client MUST tell the owner, and MUST NOT imply
otherwise:
- the removed person may still have copies of every secret they could read;
- those credentials stay valid until they are replaced where they were
  issued;
- a bucket key they were given works until it is revoked at the provider.

### 11.11 Conformance

In addition to §10, a conforming reader of team vaults:

1. Refuses `format_version: 1` with a type other than `personal`, and
   `format_version: 2` with a type other than `team`.
2. Derives an identity's keys from its seed (§11.3) and shows fingerprints
   (§11.4).
3. Reads join requests and invitations, and refuses malformed ones (§11.5).
4. Verifies the chain of member lists from its pin before anything else
   (§11.8).
5. Opens its own wrap and checks `vk_id` (§11.7).
6. Opens `names` and every object with the VK (§5).

Test vectors are in `docs/format/vectors/team.json`:
- `identities`: seeds with their keys, printed form, fingerprint and a join
  request (steps 2 and 3).
- `member_wraps`: wraps that open and wraps that don't, with the key inside
  or `null` (step 5).
- `member_list`: one signed list with its hash, names and invitation (steps 3
  and 6).
- `member_list_chains`: what a reader with a given pin makes of a given
  `member_lists`: the current version, `untrusted`, `rolledBack`, `forked`
  or `malformed` (step 4).
- `vault_json`: a vault its creator made, and the same vault with a second
  member, as the exact text of `vault.json` (steps 1, 4 and 5).

`mini-team-vault/` is a complete team vault after a rotation that removed a
member, and `mini-team-vault.json` says what it holds: the seeds that open
it and the removed one that doesn't, an invitation from before the rotation,
the records, and the rotation's journal (steps 4 to 6, §11.10).
