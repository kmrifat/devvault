# Releasing DevVault (P4-09)

`.github/workflows/release.yml` builds the three desktop apps on a
version tag, signs each one whose secrets are set, writes `SHA256SUMS`
and attaches everything to a **draft** GitHub Release. Nothing is
published until someone checks the draft against
[`docs/acceptance/v1.md`](acceptance/v1.md) and presses Publish.

The phones go to their stores from the same tag (P3-08): iOS to
TestFlight, Android to Play's internal testing track. Their builds aren't
attached to the GitHub Release.

## Cutting a release

1. Bump `version:` in `pubspec.yaml` (e.g. `1.0.0+1`) in a PR and merge it.
2. Tag the merge commit and push the tag:
   ```bash
   git tag -s v1.0.0 -m "DevVault 1.0.0"
   git push origin v1.0.0
   ```
3. Wait for **Release** to finish and open the draft release. Unsigned
   files are never attached: the draft's notes list any that were left
   out, so check that list is what you expect (for 1.0.0: Windows, which
   has no certificate yet). Run through `docs/acceptance/v1.md`, paste the
   version's section of `CHANGELOG.md` into the notes. Check the update
   feeds (ADR-0007): `appcast.xml` and `DevVault.appinstaller` name this
   version, and `devvault-linux-x64.AppImage.zsync` is there. Publishing
   is what ships the update to every installed copy that checks, so
   publish last.
4. **Publish** runs by itself: the Homebrew cask and the winget pull
   request (§ Package managers).
5. Set the release date in `CHANGELOG.md` in a follow-up PR.

The workflow can also be run by hand (**Actions › Release › Run
workflow**); without a tag it uploads the files as run artifacts only.
It also runs on pull requests that change it, `tool/release/` or
`pubspec.yaml`, which exercises the unsigned path.

Each tag gives these desktop files:

| Platform | Files |
|---|---|
| macOS | `DevVault-macos.dmg` (notarized), `appcast.xml` (when `SPARKLE_ED_PRIVATE_KEY` is set) |
| Windows | `devvault-windows-x64.zip` (signed exe and DLLs), `devvault-windows-x64.msix`, `DevVault.appinstaller` (signed builds) |
| Linux | `devvault-linux-x64.tar.gz`, `devvault-linux-x64.AppImage`, each with a `.asc` signature, and `devvault-linux-x64.AppImage.zsync` |

### The macOS disk image

`DevVault-macos.dmg` opens on a window with the app, an Applications link
and an arrow between them, so installing is a drag.
`tool/release/macos_dmg.sh` builds it for both the signed and unsigned
paths with [dmgbuild](https://github.com/dmgbuild/dmgbuild) (pinned, in
its own virtualenv), which writes the window layout without scripting
Finder. The layout is `tool/release/dmg_settings.py`; the background is
`assets/dmg/background.png` and `@2x`, rendered by
`test/tool/dmg_background_test.dart` (`DEVVAULT_RENDER_DMG=1`). Move an
icon in one and move it in the other. Keep the background's content in
its top 330 points: Finder's path and status bars, when someone has them
on for every window, cover the bottom whatever the settings say.

## The team package (P8-18)

Official desktop builds contain the private package `devvault_team`
(`binary-castle/devvault-team`): the team screens and the licence check
([ADR-0008](adr/0008-team-sharing.md) §12). A build from this repository
alone is the complete personal app. Phones are the public app too, for now.

- **Whether, and which version:** `tool/release/team_ref` names the commit, or
  says `none`: then releases are the public app, as before P8. Change it in a
  PR, so a tag always builds the same thing. Before the first release with
  it: the licence key is in the package (its `docs/licence.md`; until then no
  licence is valid and every trial ends read-only), the README and package
  listings say what official builds contain, and the secret below is set.
- **How:** **Release** checks the package out into `packages/devvault_team/`,
  and `tool/release/with_team.sh` adds it to the workspace through
  `pubspec_overrides.yaml`. Both are git-ignored, and `pubspec.yaml` and
  `pubspec.lock` don't change. A new dependency of the package has to be
  added here first, or the build fails. `tool/release/check_team.sh` then
  looks inside the build.
- **Without the key**, pull requests and forks build the public app. Once
  `team_ref` names a commit, a version tag without the key **fails**: shipping
  a release without the team features would take them away from everybody who
  updates.
- **Release date:** the build carries the day of its commit, which is what a
  licence's update period is compared with.

| Secret | What |
|---|---|
| `DEVVAULT_TEAM_DEPLOY_KEY` | The private half of a **read-only** deploy key of `binary-castle/devvault-team` (its Settings › Deploy keys, *Allow write access* off): `ssh-keygen -t ed25519 -N '' -C devvault-release -f team_key`. Delete both files once they are pasted. |

**Order of a release with changes in both:** merge here; merge there, with its
CI green against this `main`; update `team_ref` here; then bump the version
and tag.

This repository's Actions logs are public, and a compile error prints the
line it is on. So only a commit that builds in the private CI goes into
`team_ref`.

To try an official build on your machine:

```bash
git clone git@github.com:binary-castle/devvault-team.git packages/devvault_team
tool/release/with_team.sh
flutter build macos --release -t packages/devvault_team/lib/main.dart
```

Delete `pubspec_overrides.yaml` to go back to the public app.

## The agent helper (P5-09)

The macOS build compiles `devvault-mcp` (`packages/devvault_mcp`) and embeds
it at `DevVault.app/Contents/Helpers/devvault-mcp` (Xcode phase *Embed
devvault-mcp*, `tool/build_mcp_helper.sh`).
- **Signing:** it is signed like the app, with the hardened runtime and
  `macos/Runner/Helper.entitlements`, and is not sandboxed (ADR-0006).
  `tool/release/macos_sign_notarize.sh` re-signs it with the Developer ID
  before the app.
- **Docs:** setup for users is in `docs/agent/USING.md`.

## Secrets

Set them under **Settings › Secrets and variables › Actions**. A platform
whose secrets are missing still builds, and its file is named
`…-unsigned`.

### macOS: Developer ID + notarization

| Secret | What |
|---|---|
| `MACOS_CERT_P12_BASE64` | A **Developer ID Application** certificate with its private key, exported from Keychain Access as `.p12`, then `base64 -i cert.p12 \| pbcopy`. |
| `MACOS_CERT_PASSWORD` | The password chosen when exporting it. |
| `MACOS_PROVISION_PROFILE_BASE64` | A **Developer ID** provisioning profile for `com.binarycastle.devvault`, then `base64 -i DevVault.provisionprofile \| pbcopy`. Made below. |
| `APPLE_TEAM_ID` | The 10-character Team ID (developer.apple.com › Membership). |
| `APPLE_ID` | The Apple ID that notarizes. |
| `APPLE_APP_PASSWORD` | An app-specific password for that Apple ID (appleid.apple.com › Sign-In and Security). |

`tool/release/macos_sign_notarize.sh` imports the certificate into a
throwaway keychain, signs every framework and dylib and then the app with
the hardened runtime and `macos/Runner/Release.entitlements` (sandbox,
network client, user-selected files), wraps it in a DMG, signs that,
notarizes it with `notarytool`, staples the ticket and checks it with
`spctl`. The keychain and the decoded certificate are deleted afterwards.

Touch ID keeps the vault key in the data protection keychain (SPEC §9.1),
which a Developer ID signature alone can't use. The script adds
`com.apple.application-identifier`, `com.apple.developer.team-identifier`
and `keychain-access-groups` (all `<team>.com.binarycastle.devvault`) to
the app's entitlements and embeds the profile as
`Contents/embedded.provisionprofile`, which is what lets those
entitlements run. They stay out of `Release.entitlements`: a build signed
ad hoc with them wouldn't launch. The script stops when the secret is
missing, names another app id, or isn't a Developer ID profile, and checks
the signed app carries the entitlements. Without them the app works, but
Settings shows Touch ID switched off, "isn't signed to keep a key".

To make the profile, at developer.apple.com › Certificates, IDs &
Profiles:

1. **Identifiers**: the App ID `com.binarycastle.devvault` (explicit, not
   a wildcard) exists for macOS. No capability needs ticking.
2. **Profiles** › + › **Developer ID** (under Distribution) › that App ID ›
   the Developer ID Application certificate in `MACOS_CERT_P12_BASE64` ›
   name it `DevVault Developer ID` › download.
3. Check it: `security cms -D -i DevVault.provisionprofile` shows
   `ProvisionsAllDevices` true and
   `<team>.com.binarycastle.devvault` as `com.apple.application-identifier`.

Make a new one when the certificate is replaced or the profile expires.

### macOS: in-place updates (Sparkle)

| Secret | What |
|---|---|
| `SPARKLE_ED_PRIVATE_KEY` | The private half of the update key, base64 (see below). Keep a copy offline: a lost key can only be replaced through Sparkle's key rotation, which needs an update signed by the same Developer ID team. |

Make the key once, on a trusted Mac, with the tools of the Sparkle
version in `macos/Podfile` (2.9.6):

```bash
./bin/generate_keys            # stores the key in the login keychain, prints the public key
./bin/generate_keys -x sparkle_private_key   # exports the private key to a file
```

Put the printed public key in `SPARKLE_PUBLIC_ED_KEY` in
`macos/Runner/Configs/AppInfo.xcconfig` (in a PR), paste the exported
file's contents into the secret, then delete the file and the keychain
item once the offline copy is safe. Until the public key is set, builds
can't update themselves and the app offers *View Release*.

With the secret set and a notarized DMG, **Release** runs
`tool/release/macos_appcast.sh`: it signs the DMG with `sign_update` and
writes `appcast.xml`, which goes on the release next to the DMG. The app
reads it from `releases/latest/download/appcast.xml`, so a draft is
invisible until it is published. Sparkle compares the **build number**
(`+N` in `pubspec.yaml`, `CFBundleVersion`): bump it for every release,
and tag `v<version>` to match `pubspec.yaml`, or the step fails.

Before publishing, check that `appcast.xml` names this version and that
the DMG's length matches the file on the release.

### Windows: Authenticode

| Secret | What |
|---|---|
| `WINDOWS_CERT_PFX_BASE64` | A code-signing certificate with its key as `.pfx`, base64 (`[Convert]::ToBase64String([IO.File]::ReadAllBytes('cert.pfx'))`). |
| `WINDOWS_CERT_PASSWORD` | Its password. |

`tool/release/windows_sign.ps1` signs `DevVault.exe` and every DLL with
SHA-256 and a DigiCert RFC 3161 timestamp, then verifies the exe. An OV
certificate builds SmartScreen reputation over time; an EV certificate
is trusted at once but usually lives on a hardware token, which a hosted
runner can't use.

`tool/release/windows_msix.ps1` then packages the signed build as an MSIX
with the `msix` package (`msix_config` in `pubspec.yaml`), signed with the
same certificate; the certificate's subject becomes the MSIX publisher.
Windows installs a signed MSIX only when it trusts that certificate.

With a signed MSIX, **Release** also writes `DevVault.appinstaller`
(`tool/release/windows_appinstaller.ps1`, ADR-0007 §4) and attaches it.
DevVault's *Update…* hands
`releases/latest/download/DevVault.appinstaller` to Windows, which
downloads the MSIX it names, checks its signature and publisher, closes
DevVault and installs it. DevVault asks Windows to start it again
afterwards; on the CI runner it was not restarted, so check this on a
desktop with the first published release. The MSIX version is pubspec's
`major.minor.patch.0`, so every release needs a new version, not just a
new build number. **Renew the certificate with the same subject**:
Windows refuses an update from another publisher, so a new subject
strands every installed copy.

After publishing the first release with an `.appinstaller`, check on a
Windows machine with the previous version that *Update…* works from
GitHub: App Installer has to follow the `releases/latest/download`
redirect (ADR-0007 §6).

### Linux: detached GPG signature

| Secret | What |
|---|---|
| `LINUX_GPG_PRIVATE_KEY` | An armored private key (`gpg --armor --export-secret-keys <id>`). Its public key is `docs/devvault-release-key.asc` (fingerprint `E2A2 476A 18AE A270 822E 39AB 62A5 E5C3 C708 ECB5`, made 2026-10-10, expires 2029-10-09), linked from the README. |
| `LINUX_GPG_PASSPHRASE` | Its passphrase. |

The tarball and the AppImage each get a `.asc` signature
(`devvault-linux-x64.tar.gz.asc`, `devvault-linux-x64.AppImage.asc`).
Users check them with `gpg --verify <file>.asc`, and every file with
`sha256sum -c SHA256SUMS`.

`tool/release/linux_appimage.sh` builds the AppImage from the release
bundle with `appimagetool`, which is pinned to 1.9.1 and checked against
its SHA-256. Like the tarball, it uses the host's GTK 3 and libsecret.

The AppImage embeds update information (ADR-0007 §5):
`gh-releases-zsync|kmrifat|devvault|latest|devvault-linux-x64.AppImage.zsync`.
AppImageUpdate, Gear Lever and AppImageLauncher read it, fetch the
latest **published** release's `.zsync` and download only the changed
blocks. The script reads the embedded string back from the AppImage's
`.upd_info` section and fails if it differs or there is no `.zsync`
(`zsyncmake`, from the `zsync` package). Publishing the draft is what
makes a new AppImage visible to those tools.

### iOS: TestFlight

| Secret | What |
|---|---|
| `APPLE_TEAM_ID` | The same Team ID as macOS. |
| `IOS_DIST_CERT_P12_BASE64` | An **Apple Distribution** certificate with its private key, exported as `.p12`, base64. |
| `IOS_DIST_CERT_PASSWORD` | The password chosen when exporting it. |
| `APP_STORE_CONNECT_KEY_ID` | An App Store Connect API key (Users and Access › Integrations › App Store Connect API), role **App Manager** or higher. |
| `APP_STORE_CONNECT_ISSUER_ID` | The issuer ID shown above the keys. |
| `APP_STORE_CONNECT_KEY_P8_BASE64` | The key's `AuthKey_<id>.p8`, base64. It can be downloaded only once. |

Before the first upload, create the app in App Store Connect with bundle
ID `com.binarycastle.devvault`, and register that bundle ID with Face ID
in Certificates, Identifiers & Profiles.

`tool/release/ios_testflight.sh` imports the certificate into a throwaway
keychain, archives with automatic signing (Xcode fetches or creates the
App Store profile through the API key) and exports with
`destination: upload`, which sends the build to App Store Connect. It
appears in TestFlight once Apple has processed it; add testers there.
Bump the build number (`+N` in `pubspec.yaml`) for every upload.

### Android: Play internal testing

| Secret | What |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | The **upload** keystore (`keytool -genkeypair -keystore upload.jks -alias upload -keyalg RSA -keysize 4096 -validity 10000`), base64. Keep a copy offline. |
| `ANDROID_KEYSTORE_PASSWORD` | The keystore password. |
| `ANDROID_KEY_ALIAS` | The key's alias (`upload` above). |
| `ANDROID_KEY_PASSWORD` | The key's password. |
| `PLAY_SERVICE_ACCOUNT_JSON` | A Google Cloud service account's JSON key, invited in Play Console › Users and permissions with **Release to testing tracks** for DevVault. |

Play can't create an app over the API: create DevVault in Play Console,
turn on Play App Signing, and upload the first bundle by hand (a signed
`devvault-android.aab` from a run of this workflow). After that, every tag
uploads to the internal testing track as a completed release.

`android/app/build.gradle.kts` signs release builds with the upload key
from `ANDROID_KEYSTORE_PATH` and the variables above, or from
`android/key.properties` on a developer's machine (`storeFile`,
`storePassword`, `keyAlias`, `keyPassword`; git-ignored). Without either it
keeps the debug key, and the workflow names the bundle `-unsigned`.

## Package managers (P6-06)

`.github/workflows/publish.yml` runs when a release is **published** (not
for drafts or pre-releases), and by hand with a tag. Each job skips with
a notice until its secret exists.

| Secret | What |
|---|---|
| `HOMEBREW_TAP_TOKEN` | A fine-grained token with *Contents: read and write* on `kmrifat/homebrew-tap` only. |
| `WINGET_TOKEN` | A classic token with `public_repo`, for the account that opens pull requests on `microsoft/winget-pkgs`. `wingetcreate` takes it on the command line; GitHub masks it in the log. |

**Homebrew.** Create the public repository `kmrifat/homebrew-tap` once.
The job downloads the release's DMG, writes `Casks/devvault.rb` with
`tool/release/homebrew_cask.sh` (with `auto_updates true` when the
release has an `appcast.xml`) and pushes it. Users install with
`brew install --cask kmrifat/tap/devvault`. The cask has no `zap`
stanza: the app's container holds the vaults. It can move to
`homebrew/cask` once DevVault meets its notability rules.

**winget.** `wingetcreate update` only updates a package that exists, so
the first version goes in by hand, on Windows, after its release is
published:

```powershell
wingetcreate new https://github.com/kmrifat/devvault/releases/download/v1.0.0/devvault-windows-x64.msix
```

Use the identifier `BinaryCastle.DevVault` and publisher `Binary
Castle`; winget also asks for the license, which has to match the
repository's `LICENSE` file (there is none yet). Then submit. Once Microsoft merges it, every
published release opens the update pull request by itself
(`wingetcreate` 1.12.13.0, pinned and checked against its SHA-256).
Users install with `winget install BinaryCastle.DevVault`.

