# ADR-0008: Team vaults: sharing a whole vault, without a server

- Status: Proposed (2026-12-12, P8-01). Waiting for the owner's review
- Format: `docs/format/SPEC.md` §11

## Context

DevVault stays free for one person. Sharing credentials with other people
(a team, a company) becomes the paid part, so sharing has to exist first.
Nothing in the format depends on who has paid. §12 says which code is public
and which is private. The price and how people pay are decided elsewhere.

Today a vault belongs to one person. A random vault key (VK) encrypts every
object and is wrapped twice, by the master password and by the recovery
key. Sync goes through a bucket the user owns. There is no server of ours.

### What the code does today

Two facts shaped the design:

1. **A v1 client ignores `vault_type`.** `VaultHeader.parse` only checks
   that it is a string. A header with `vault_type: "team"`,
   `format_version: 1` and the personal fields would open as a personal
   vault. Without the personal fields it fails by accident ("kdf must be an
   object"), not because the client knows it can't read it.
   `format_version` is checked strictly: anything but 1 is refused with
   `UnsupportedFormatVersion`, and the join flow doesn't offer such a vault.
2. **The app holds one vault.** `findVault` (`lib/data/vault_session.dart`)
   takes the first `<uuid>/` folder under `vaults/` that has a `vault.json`;
   `vaultSessionProvider` is one session; joining throws "This device
   already has a vault". `findVault` doesn't look inside the file, so a team
   vault placed in `vaults/` could sort first, and an older app on the same
   device would then show a vault it can't open instead of the user's own.

## Decision

**The unit of sharing is a whole vault.** A team vault is its own vault with
its own VK, in a bucket the team owns, with the same objects and layout as
a personal vault. To share an item, put it in a team vault.

### 1. Old clients refuse team vaults

A team `vault.json` has `format_version: 2`. Envelopes and records don't
change, so the version byte inside an envelope stays 1. A `format_version: 1`
header must be `"personal"`, and readers now check that.

On disk, team vaults live in `team-vaults/`, not `vaults/`, because of fact
2 above.

### 2. A person has one identity, kept in their personal vault

An identity is one random 32-byte seed. An Ed25519 key pair (signing) and
an X25519 key pair (receiving the VK) are derived from it.

- The seed is stored as an **item** in the personal vault, of type
  `team_identity`. The person's other devices get it through the sync they
  already have, and the recovery kit of the personal vault recovers it.
- An item, not a new kind of object. A v1 client that rotates the personal
  vault's key re-encrypts the folders it knows and leaves the others
  behind. A lost identity means losing every team vault. Items survive: v1
  clients keep unknown item types and unknown fields, and sync, merge and
  rotate them.
- Unlocking the personal vault therefore opens the person's team vaults.
  There is no second password.
- A person who only wants a team vault still has a personal vault: it is
  where their identity lives.

### 3. The member list is signed, versioned and chained

`vault.json` carries the list of members. Each member has an id, a role and
two public keys. The list names the vault, its own version number and the
`vk_id` of the current VK, and is signed by an owner.

- **What is signed is the exact bytes**, carried as base64. A reader
  verifies the bytes it received and only then parses them. No client has
  to rebuild the same JSON to check a signature.
- **Each device pins** the version, the hash and the owners of the newest
  list it accepted. It refuses an older version, a different list under the
  same version, and a list that its pinned owners didn't authorise.
- **Each list names the hash of the one before it**, so the current signature
  covers the whole history. Otherwise somebody with the bucket could alter an
  old entry that up-to-date devices no longer look at, and the next owner
  would publish the damage for good.
- **Owners can change.** If Ana makes Ben an owner and Ben then removes Ana,
  a device that was offline throughout knows only Ana. So `vault.json` keeps
  the lists where the set of owners changed, and a reader walks them: each
  list must be signed by an owner of the one before.

### 4. The VK is sealed to each member, outside the signed list

`crypto_box_seal` to the member's X25519 key. The sealed text holds the
vault id and the member id along with the VK, so a wrap doesn't work for
another vault or member. The signed list holds `vk_id`, and a VK is
accepted only if it matches. `vk_id` is a keyed BLAKE2b-256 of the VK, so a
swapped wrap can stop a member from opening the vault, which anyone who can
write to the bucket can do anyway, but can't make them accept another key.

### 5. Names are encrypted

The vault's name and the members' display names are sealed under the VK,
inside the signed list.

### 6. Joining takes two checks, one each way

1. The invitee's app makes a **join request**: name and public keys, signed.
2. The inviter compares its fingerprint with the invitee over another
   channel (a call, in person), picks a role and adds them.
3. The inviter sends back an **invitation**: vault id, list version and
   hash, and the owners' signing keys. Nothing in it is secret. The invitee
   compares its fingerprint the same way, and it becomes their first pin.

Step 3 is needed. Without it, whoever controls the bucket could show the
invitee a vault of their own making, sealed correctly to the invitee's
public key, and collect what the invitee puts in.

The bucket settings and S3 keys travel separately, in the existing pairing
payload (`docs/format/pairing.md`). **That payload hands over the inviter's
own S3 keys**, and then nobody can be shut out of the bucket without
changing everyone's keys. The better practice, and what the app should
recommend, is an S3 key per member, limited to the vault's prefix:

- removing a member is then revoking one key;
- a viewer's key can be read-only, which makes that role real;
- the provider's access log can tell members apart.

### 7. Roles

| Role | May | Enforced by |
|---|---|---|
| `owner` | change members and roles, rotate the VK | **Cryptography.** Every device rejects a list no owner signed. |
| `editor` | read and write items | Nothing beyond holding the VK |
| `viewer` | read items | **Advisory.** The app hides editing. A viewer holds the same VK as everyone, so a changed client could write. Real only if their S3 key is read-only. |

No role hides anything: every member can read everything in the vault. Two
groups that need different secrets need two vaults.

### 8. Removing a member rotates the VK

Removal and rotation are one operation. The new list, signed, names the new
`vk_id` and is sealed for those who stay.

- The new `vault.json` goes to the bucket **first**, with a conditional
  write. That is the moment the removal takes effect. Re-encrypted objects
  follow. If the rotating device dies half way, the new VK is in the bucket,
  sealed to every remaining member, and any of them can finish.
- Until that write succeeds nothing has changed, and the app must not say
  that the person was removed.
- The app then says, in so many words, that the removed person may still
  have copies of every secret they could read, that their bucket key has to
  be revoked at the provider, and that the credentials themselves have to be
  replaced where they were issued. Removal protects what is added or changed
  **later**. It never un-shares anything.
- Nobody removes themselves: whoever rotates knows the new VK. An owner who
  leaves asks another owner.

### 9. Two owners at once

`vault.json` is one object, changed only with a conditional write
(`If-Match`). The owner who loses the race reads the winner's list, checks
it, applies their change to it again and signs the next version. A change
that no longer makes sense (the person is already gone, or the signer is no
longer an owner) is dropped and reported. Lists are never merged field by
field: a signature can't be merged.

Storage that doesn't enforce `If-Match` can't host a team vault's member
changes: two owners could silently undo each other, and one of those changes
could be a removal. The app's probe already detects this (`s3-compat.md`).

### 10. When a device is offline

| Device | What happens |
|---|---|
| Offline during somebody else's rotation | On its next sync it sees the new `vk_id` under a validly signed list, opens its new wrap and carries its unsynced edits over, as in SPEC §4.4. No password is asked for: the owner's signature proves what the password proves in a personal vault. |
| The one rotating, before `vault.json` is in the bucket | Nothing happened. The journal is kept, and it retries or gives up. |
| The one rotating, after that | It finishes from its journal when it is back. Meanwhile the others re-encrypt the objects that are left from their own copies. |
| Removed while offline | It sees a signed list without itself. It stops syncing, writes nothing, and says so. It still has its local copy: that can't be taken back. |

### 11. When an owner loses their device

- **The personal vault syncs, or another device has it:** nothing is lost.
  The identity comes back with the personal vault.
- **It doesn't, and there is another owner:** they remove the old identity
  and add the new one, with a rotation.
- **It doesn't, and they were the only owner:** members can still read and
  write, but nobody can ever change the members or rotate the VK again. The
  way out is a new team vault with the items copied over.

So the app should recommend a second owner until there is one. For someone
who truly is alone, the format needs nothing extra: an identity is a 32-byte
seed, exactly like a recovery key, so a **printed owner** (a second identity,
shown once in the §8 text form and stored on paper) is an ordinary owner in
the list.

### 12. What is open and what is private

Decided by the owner, 2026-12-12.

**Business model.** Free for one person. Team sharing is a one-time licence
per person that works for ever and includes updates for a period, which can
be renewed. No subscription and no hosted service.

| | Where | Licence |
|---|---|---|
| The personal app; `vault_core` with **all** team crypto; `cred_parsers`; `vault_s3`; the format spec, vectors and Go verifier | `kmrifat/devvault`, public | Apache-2.0 |
| The team screens and the licence check (package `devvault_team`) | `binary-castle/devvault-team`, private | Not open source |
| The licence signing key and the licence generator | In neither repository and no build. Only the public key that checks licences ships. | |

Official builds are the public app plus the private package. A build from the
public repository alone is the complete personal app, with no team screens.

**The rule for what goes where:** whatever decides who can read a vault is
public, and so is whatever a personal vault needs to stay intact. The private
package shows things and asks for things; `vault_core` does them and refuses
what is wrong.

**How the two are put together** (tried on a macOS release build with the
skeleton package, 2026-12-12):

- The release job checks the private repository out into
  `packages/devvault_team/`, which the public `.gitignore` names, and writes a
  `pubspec_overrides.yaml` whose `workspace:` list is the public one plus that
  folder. `pubspec.yaml` and `pubspec.lock` don't change.
- The private package depends on `devvault` and has the entry point.
  `flutter build … -t packages/devvault_team/lib/main.dart` starts the public
  app's own startup with one provider overridden. The public code never names
  the private package, so it builds and passes CI without it.
- `flutter pub get --enforce-lockfile` passes as long as the private package
  adds no third-party dependency, and fails as soon as it does. That is
  wanted: what official builds depend on stays visible in the public lockfile.
- A Flutter plugin that only the private package depends on is **not
  registered**. Plugins have to be dependencies of the public app.

**What this costs, plainly:**

- A determined person can patch an official binary and skip the licence
  check. Private code makes that harder, not impossible.
- Anyone may write their own team screens on the open crypto, and give them
  away. Apache-2.0 allows it.
- Official builds contain code the public can't read. "Open source" is true of
  the personal app, the format and the crypto, not of the official binary, and
  the README and package listings have to say so. The sensitive part, comparing
  fingerprints before anyone is added, has its screen in the private package.
  So the public API asks for that confirmation explicitly, and the security
  review (P8-16) covers both repositories.
- A licence is checked offline. Nobody can revoke one, notice one being
  passed around, or stop a trial from being started again on a clean device.

## Threat model

What each can do to a team vault. *Cannot* means a conforming device detects
or refuses it.

**The storage provider, or someone with write access to the bucket**
- Can see: the vault id, the number of members, their random ids, roles and
  public keys, when lists were signed, and what §1 already lists (object
  counts, sizes, times).
- Can delete or corrupt objects, keep serving an old state (a device can't
  know that something newer exists), and put back an older version of a
  single record (SPEC §1).
- Cannot read anything, add a member, change a role, replace the VK, or roll
  a device back to a member list older than the one it has accepted.

**A member who isn't an owner, with bad intent**
- Can read everything in the vault and pass it, or the VK itself, to anyone.
- Can write, change or delete any record, whatever their role, if their S3
  key allows it. They can write any `device_id` into it: records aren't
  signed, so **the app can't prove who changed what** and must not claim to.
- Cannot change members or roles, or rotate the VK. (One who used to be an
  owner: see below.)

**An owner with bad intent**
- Can do all of that, and add or remove anyone, the other owners included.
  There is no protection from an owner.

**A removed member**
- Keeps everything they copied, and the old VK. Can still open old versions
  of objects if the bucket keeps versions, or if their S3 key still works.
- Cannot open anything written after the rotation.
- With a bucket key that still works, can do what a bucket-write attacker
  can. Objects sealed under the old VK are refused, except what the rotating
  device finds in the one listing it takes right after its commit. Something
  planted in that moment would be taken for a colleague's late edit, so the
  bucket key is best revoked first.
- **If they were an owner**, removed or only demoted, can still sign a list that a device will accept
  if that device hasn't seen the change. Any device that has seen it
  refuses. This needs write access to the bucket too, which is one more
  reason to revoke the key.

## Where this differs from the planned direction

1. **Wraps sit beside the signed list, not in it.** Old lists have to be
   kept (§3 above), and they would carry sealed copies of old VKs with them.
   Nothing is lost, because the signed `vk_id` authenticates the VK.
2. **Display names are encrypted.** In plain text, a leaked bucket would
   name the people who hold a company's signing keys. Personal vaults leak
   no names today, and this keeps that true.
3. **Pins hold the set of owners, the version and the list's hash**, not one
   owner key. One pinned key would make the founder irremovable, or break
   every device when the founder leaves.
4. **One seed per identity** instead of two stored key pairs. It is one
   secret to store, and makes the printed owner possible.
5. **The invitee checks the team too** (the invitation). The direction only
   had the inviter checking the invitee.

## Alternatives rejected

- **Sharing single items or fields.** Each shared item needs its own key,
  its own member list and its own rotation, in a format where an item's
  files, app and organization are separate objects. Removing one person
  becomes as many rotations as there are items. It also makes "who can see
  this?" hard to answer, and that is the question the app must get right.
- **A server of ours.** It could enforce roles, revoke access at once and
  send invitations by e-mail. It would also hold metadata on every team, be
  a target, cost money to run and end "there is no DevVault server". Nothing
  here prevents adding one later as another storage backend.
- **One password for the whole team.** This works today: share the master
  password and the bucket. Nobody can be removed without telling everyone a
  new password, the password ends up in a chat, and no one can be kept from
  changing it. The whole point is replacing this.
- **Signing a re-encoded (canonicalised) header.** Every client would have to
  produce identical JSON for data it may not fully understand. Signing the
  bytes as carried avoids that class of bug.
- **A log of signed changes** (add, remove …) replayed to get the list. It
  gives a full audit trail, but every reader needs the replay logic, and it
  grows for ever. Can be added later beside the list.
- **Keeping the old VK, sealed under the new one,** so that objects missed
  by a rotation still open. A removed member knows the old VK, so this would
  let them plant objects that everybody accepts.

## Consequences

- The app has to hold several vaults at once (PLAN P8-08). That is the
  largest piece of work outside the core.
- Team members need this version or later. Older apps refuse a team vault;
  their personal vaults are untouched.
- A team vault needs storage with conditional writes: R2 and MinIO are
  verified, AWS S3 and Backblaze B2 haven't been probed yet.
- The member list is limited to 256 members.

## Open questions for the owner

1. **One owner: allowed?** Recommended: allow it, with a standing reminder
   until there is a second owner, and offer the printed owner at creation.
   The alternative is to require the printed owner or a second person before
   the first item can be added.
2. **Encrypted names: agreed?** (Difference 2.) The cost is that somebody
   who can't open the VK sees ids and fingerprints, not names.
3. **Is a viewer role worth shipping** if it is advisory unless the S3 key is
   read-only? Recommended: ship it, and say exactly that next to it.
4. **Storage without conditional writes:** refuse team vaults there, as
   designed, or allow them with a warning as personal sync does?
   Recommended: refuse.
5. **S3 keys:** should the app allow handing over the inviter's keys at all,
   or only explain how to make a key per member? Recommended: allow it with a
   warning, since a team of two on R2 will otherwise give up.
6. **The "replace these credentials" list after a removal:** only on the
   owner's device, or a shared checklist the whole team sees? Shared needs a
   small addition to the record format.
7. **Can the app say who changed an item?** Not provably with this design.
   Signing each record would allow it, at the cost of a signature per record
   and a larger format change. Recommended: not in P8, and show no names
   next to changes.
8. **When a trial or licence doesn't cover a team vault,** it becomes
   read-only and nobody loses their secrets. Should an owner still be able to
   **remove a member**? Recommended: yes, always. Otherwise a company whose
   trial ended can't shut out somebody who left, and the licence would be
   standing between a user and their security.
9. **Phones.** Apple and Google have their own rules about unlocking
   features in an app with something bought outside their stores. These have to
   be checked against their current text before any phone build carries the
   team features. Until then: the desktop only? Recommended: yes.
10. **Who holds the licence?** Per person means a seat for each member. One
    file for the team, kept encrypted in the team vault so that everybody gets
    it by sync, or one file per person? Recommended: one per team. And does a
    `viewer` need a seat?
