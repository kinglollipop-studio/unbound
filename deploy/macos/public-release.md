# Public macOS release

This route builds a ready-made, signed and notarized Mac download from the public source copy. It embeds stock OpenCode **2.7.0** and its license, the Mac tools helper and LaunchAgent, the compiled workspace resources, the LiveKitWebRTC license and third-party notices, the **Candy** color theme, and Sparkle **2.11.0** for signed automatic updates. The download expands to `Unbound for Mac.app`, not `Unbound.app`, so copying it into Applications does not replace an existing app. It includes the own-server Recap connection with no built-in server address: the app offers the neutral placeholder `https://recap.example.com/mcp`, requires the user to enter their own HTTPS server, and hides the Recap documentation link until `UNBOUND_PUBLIC_REPO_URL` is set. It does not include any notification relay.

Signing requires an explicit production bundle identifier; `org.example.*` and the `org.example.unbound` default are for `--stage-only` inspection. No maintainer team ID, signing account, repository address, keychain profile or filesystem path is built into the scripts; supply your own with arguments or the matching `UNBOUND_*` environment variables.

There is one public repository base, `UNBOUND_PUBLIC_REPO_URL`, configured in `apple/UnboundApp/project.yml` under `settings.base` (and exposed to the app as the `UnboundPublicRepoURL` Info.plist key). The app builds its repository links (Recap docs and issues) and its Sparkle update feed from that base. `package-public-mac.py` reads the same setting, validates that it is a plain HTTPS URL with no credentials, query or fragment (trailing slashes are normalized), and derives `SUFeedURL` as `<base>/releases/latest/download/appcast.xml`. It also writes the same base into the staged project setting and `UnboundPublicRepoURL` for the built app. `prepare`, `read_release` and final `package` validation fail with a clear message while the address is unset or empty; there is no separate feed URL or alternate URL knob.

## Requirements

- An Apple silicon or Intel Mac with macOS 27 or later, Xcode and the macOS 27 SDK, XcodeGen, and Python 3.11 or later. (The Intel build uses OpenCode's upstream `x86_64` baseline ZIP; the Linux hub can fetch and stage it, but a real Intel Mac build is not exercised by the checks here.)
- An Apple Developer Program team with a **Developer ID Application** certificate and a notarization credential saved as a `notarytool` keychain profile, for example:

```sh
xcrun notarytool store-credentials "$notary_profile" \
  --apple-id "$apple_id" --team-id "$team_id" --password "$app_specific_password"
```

- A Sparkle 2.11.0 release archive, `Sparkle-2.11.0.tar.xz`, SHA-256 `34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e`, from <https://github.com/sparkle-project/Sparkle/releases/tag/2.11.0>.
- A public HTTPS repository base URL set once as `UNBOUND_PUBLIC_REPO_URL` in `apple/UnboundApp/project.yml` under `settings.base`, for example `https://github.com/OWNER/REPO`, on a public repository that holds the release downloads. It must be a plain HTTPS URL with no credentials, query or fragment. The packager derives the appcast address as `<base>/releases/latest/download/appcast.xml` and refuses to prepare or package the app while the setting (or `--repo-url` / `UNBOUND_PUBLIC_REPO_URL`) is empty. `--repo-url` / `UNBOUND_PUBLIC_REPO_URL` may also supply the base when the project setting is empty, or repeat the project value; if any of the three are set and differ (after trailing-slash normalization), `prepare` fails so there is still one base address.

## Fetch stock OpenCode 2.7.0

Run the fetch script from the source root. It downloads the official release assets and tag LICENSE from `anomalyco/opencode`, verifies the release `SHA256SUMS` asset and every pinned SHA-256 before keeping a file, and writes them to one directory:

```sh
fetch_dir="$(mktemp -d "$HOME/unbound-opencode.XXXXXX")"
python3 -IB deploy/macos/fetch-opencode.py --output "$fetch_dir" --arch all
```

Pinned values for v2.7.0:

| File | SHA-256 |
| --- | --- |
| `opencode-darwin-arm64.zip` | `241b846a3008c6b5ca091f50d9cedcfcebd21b298d51e9b83c451bb2821a055c` |
| `opencode-darwin-x64-baseline.zip` | `9bcce90660ab5f1e95e255d6f4fb7c4eaabfbd521fedd701e72d24b6bfa5c2bd` |
| `OpenCode-LICENSE.txt` (MIT) | `625f0f619133f89bbbb2abe37369613dfa1885eba1e50d02170deb62bb42cb6b` |
| `SHA256SUMS` asset | `9041b95e3b0dd6064143e785a2fe2d286ff957748ddf85667cc4bc3c5588e8ef` |

The Linux x86-64 and arm64 assets in the same release have digests `da3079ad0a80fa2c4c751ac5a14e1d6f7877f2529cbc417a039fe563e7171c60` and `15ed34ebf68256a86b808ccbd99d32e9ab654186487c06d8199acb662edb498a` in that release's `SHA256SUMS`. The app's helper needs no source change for OpenCode 2.7.0: the client already lists `2.7.0` as a tested server/helper version, and the 2.7.0 binary's `serve --stdio` JSON line, `/api/info` authentication, and shutdown on stdin close were exercised on the Linux binary. The macOS binaries still need a real Mac run.

## Sparkle signing key

Generate the Ed25519 update key once in your build account's login Keychain using the `bin/generate_keys` tool inside Sparkle 2.11.0. Keep the private key in that Keychain and never copy it into the repository, app bundle, CI output or public site:

```sh
sparkle_bin="$HOME/Downloads/Sparkle-2.11.0/bin"
account="org.example.unbound.private"
"$sparkle_bin/generate_keys" --account "$account"
"$sparkle_bin/generate_keys" --account "$account" -p   # prints the public key
```

`prepare` reads the public key with `generate_keys --account "$account" -p` and writes it into `SUPublicEDKey`; `package` requires the same account lookup to match the app's embedded key. If you lose the private key, you must make a new key and ship a fresh download by hand, because existing apps will reject the new feed signature. Keep the repository base URL (`UNBOUND_PUBLIC_REPO_URL`) and the account name stable across releases. `--sparkle-public-key` may be passed to `prepare` for inspection or to check a specific key; `--stage-only` requires it.

## Build, notarize and package

Run from the source root. All commands expect `--stage` to be a fresh directory outside any Git checkout. Set `UNBOUND_PUBLIC_REPO_URL` in `apple/UnboundApp/project.yml` once (for example `https://github.com/OWNER/REPO`) so the app's in-app links and `SUFeedURL` share the same base; the example uses an environment variable for the team. Arguments work too.

```sh
# Set UNBOUND_PUBLIC_REPO_URL in apple/UnboundApp/project.yml settings.base first, or pass
# --repo-url / export UNBOUND_PUBLIC_REPO_URL with the same base (required while the setting is empty):
# export UNBOUND_PUBLIC_REPO_URL="https://github.com/OWNER/REPO"
export UNBOUND_TEAM_ID="YOURTEAMID"
# Use the same expressly registered bundle ID and Sparkle account for every build.
# Set UNBOUND_BUNDLE_ID and UNBOUND_SPARKLE_ACCOUNT before running the commands below.
release_root="$(mktemp -d "$HOME/unbound-release.XXXXXX")"
stage="$release_root/Release"            # must not exist yet
fetch_dir="$HOME/unbound-opencode"       # output of fetch-opencode.py

python3 -IB deploy/macos/package-public-mac.py prepare \
  --stage "$stage" --bundle-id "$UNBOUND_BUNDLE_ID" \
  --version 0.1.0 --build 1 --arch arm64 \
  --opencode-zip "$fetch_dir/opencode-darwin-arm64.zip" \
  --opencode-license "$fetch_dir/OpenCode-LICENSE.txt" \
  --sparkle "$HOME/Downloads/Sparkle-2.11.0.tar.xz" \
  --sparkle-account "$UNBOUND_SPARKLE_ACCOUNT" \
  --signing-style automatic

# On macOS, archive and export with Developer ID, then notarize and package:
python3 -IB deploy/macos/package-public-mac.py archive --stage "$stage"
python3 -IB deploy/macos/package-public-mac.py export --stage "$stage"
python3 -IB deploy/macos/package-public-mac.py notarize --stage "$stage" \
  --keychain-profile "$notary_profile"
python3 -IB deploy/macos/package-public-mac.py package --stage "$stage" \
  --notes "First public Mac release."
```

Useful options for `prepare`:

- `--signing-style automatic` (default) or `manual` with `--provisioning-profile SPECIFIER` (and optional `--signing-identity`, e.g. `Developer ID Application`). The Developer ID export needs the app's Data Protection Keychain group authorized by a provisioning profile on any Mac; automatic signing fetches it through Xcode with `-allowProvisioningUpdates`.
- `--bundle-id`, `--team-id`, `--version`, `--build`, `--arch arm64|x86_64`, `--repo-url` (public repository base URL; same as `UNBOUND_PUBLIC_REPO_URL` and must agree with `project.yml` and the environment when set), `--sparkle-account`, `--theme-alias` (default `candy`, never `unbound` or `classic`), `--theme-title` (default `Candy`). The public Mac tools path is `<short bundle-specific folder>/Tools`; `--tools-storage-path` is only accepted if it repeats that path.
- `--stage-only --sparkle-public-key FIXTURE_KEY` stages and validates everything possible without signing or reading the Keychain. On non-macOS hosts it skips the Mach-O inspection of the helper.

`archive` writes `$stage/Unbound.xcarchive`, `export` writes `$stage/Export/Unbound for Mac.app`, `notarize` checks signatures, entitlements, the paired Keychain group and provisioning profile, uploads to Apple's notary service, staples and validates the ticket, and `package` verifies the stapled app and writes `$stage/Release/Unbound-<build>.zip` and `$stage/Release/appcast.xml` signed with Sparkle. Use a fresh stage for each build.

The exported app must pass these checks before packaging: bundle identity and version/build match `Release.json`; `UnboundPublicRepoURL` matches `UNBOUND_PUBLIC_REPO_URL` and `SUFeedURL` is its derived `<base>/releases/latest/download/appcast.xml`; the app does not carry a built-in Recap server address or documentation override (the own-server Recap connection stays available with its placeholder and requires the user's address); the embedded OpenCode helper matches the pinned 2.7.0 binary digest and carries the three Bun hardened-runtime entitlements; the app itself keeps Hardened Runtime protections, uses only its own paired Keychain group, has the audio-input/address-book/Apple-events entitlements for what its Info.plist asks for, and has the matching Developer ID provisioning profile with no device list; `Contents/Resources` has `OpenCode-LICENSE.txt`, `LiveKitWebRTC-LICENSE.txt`, `LiveKitWebRTC-THIRD_PARTY_NOTICES.txt`, `Sparkle-LICENSE.txt`, and the compiled `OpenCodeKit_OpenCodeKit.bundle` with workspace files and bundled plugin archives; `Contents/Library/LaunchAgents/<bundle-id>.tools.plist` has label `<bundle-id>.tools` and `BundleProgram` `Contents/MacOS/unbound-tools`; Sparkle is 2.11.0 with signed-feed, bundle-identifier and pre-extraction verification enabled, with automatic checks and installation on by default. `archive`, `export`, `notarize` and `package` all fail while the repository base is empty or disagrees with the staged configuration.

## Public download page

Render the static page after `package` using the signed ZIP and appcast (the template is `deploy/macos/public-site/index.html`; the renderer checks the enclosure URL, length, signature and appcast link):

```sh
python3 -IB deploy/macos/render-public-site.py \
  --archive "$stage/Release/Unbound-1.zip" \
  --appcast "$stage/Release/appcast.xml" \
  --arch arm64 \
  --output "$stage/Release/index.html"
```

Publish in this order: upload `Unbound-<build>.zip` and `appcast.xml` so the appcast URL resolves and the ZIP is at the enclosure URL, then upload the rendered `index.html` as the download page. The appcast and enclosure URLs are derived from `UNBOUND_PUBLIC_REPO_URL`; upload both files to the public repository that base names. On GitHub releases, attach both `Unbound-<build>.zip` and `appcast.xml` to one release and publish it as the latest release, not a pre-release: the `/releases/latest/download/` path skips pre-releases. Each release needs both files. The rendered page can be hosted on the same repository's Pages site or any static host and must keep the repository base unchanged. Never put a GitHub token in the app to reach a private repository; use a public repository.

## First download and updates

An older build without Sparkle cannot update itself. The first updating build is downloaded by hand from the public page; it keeps the user's workspace under Application Support. After that, Sparkle checks the HTTPS appcast, verifies the signed feed, bundle identifier and Ed25519 archive signature, and installs updates automatically by default. **Check for Updates…** in the app menu can check immediately. To test an update end to end, build and publish one build, install it on a clean Mac by the same download route users take, then publish a second build with a higher `--build` and confirm the offer, install, relaunch and retained workspace. Keep Gatekeeper enabled and test the downloaded ZIP from a fresh account or VM. The repository base (`UNBOUND_PUBLIC_REPO_URL`), bundle ID, signing team and Sparkle account must stay the same across builds.

## Notifications without a relay

Apple push alerts are an iPhone and iPad feature; the Mac app has no APNs entitlement, never registers for remote notifications, and needs no notification relay. The public packager sets `UnboundPushTopic` to the release bundle ID so it matches `CFBundleIdentifier` (the runtime contract in [Push alerts for your own build](../../docs/push-alerts.md)); a missing or mismatched topic makes `OCBuildProfile` treat notifications as unconfigured for that build. On Mac the value is unused because registration code is iOS-only, and the packaged app's signed entitlements carry no `aps-environment` (the packager rejects one). Without a relay the Mac app shows attention inside its own window while open: approval and question cards, sidebar/tab attention state, unread dots and task counts, and Sparkle's own update prompt. It does not post local macOS notification banners, play alert sounds, bounce the Dock icon, show an app-icon badge, or use remote push; channel notification levels and lost-device controls are settings for paired phones. Remote iPhone/iPad alerts need your own APNs key, a relay you run, and an app signed with the production push entitlement, as described in [Push alerts for your own build](../../docs/push-alerts.md).

## Source build versus ready-made app

`Get started` and `Run on this Mac` need the bundled stock OpenCode helper at `Contents/Helpers/opencode`, its license, the compiled OpenCodeKit workspace resources, the Mac tools executable and a LaunchAgent configured in `Info.plist`; the plain source build does not include those. Source and ready-made builds both leave `UnboundPortableBuild` unset. The ready-made app opts into a separate, persistent short bundle-specific folder in Application Support and Caches for its workspace, OpenCode home, drafts and tools. It uses its own bundle ID for preferences, its own Keychain services and group, its own tools LaunchAgent, and registers only `unbound-<bundle-id>` (lowercase) with macOS. Paste an existing pairing link into the app as usual. The bundled OpenCode server binds to loopback on an OS-selected port. As usual, OpenCode can discover project settings, skills and plugins in parent folders of the workspace, including the macOS home directory. There is no migration from other builds. The native bridge to Chrome running on this Mac is not included in this ready-made release; source builds and connections to Chrome on a server are unchanged. The custom color theme is exposed neutrally as the third theme (`Candy` by default); no private title or alias is required. Recording, live voice and contacts/Apple Events access need the matching usage descriptions already in `Info.plist`; the packager carries the corresponding microphone, address-book and Apple-events entitlements.