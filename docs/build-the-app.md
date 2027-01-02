# Build the app

Build Unbound from source for a Mac, iPhone or iPad. If you only want to use it on a Mac, check first whether the [Mac download](../README.md#mac) is out.

An app you build yourself differs from the Mac download in two ways: it has no OpenCode of its own, so it connects to [a server](first-server-setup.md), and it doesn't update itself.

## What you need

- An Apple silicon Mac with Xcode 27 (Swift 6.4, and the macOS 27 and iOS 27 SDKs)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- For your own iPhone or iPad: iOS or iPadOS 27 or later, and an Apple developer team
- Python 3.11 or later, only for the [source checks](#check-the-bundled-plugins-and-notices)

## Try it on your Mac, without signing

```sh
git clone https://github.com/kinglollipop-studio/unbound
cd unbound/apple/UnboundApp
./generate.sh
BUILD_ROOT="$(mktemp -d)"
xcodebuild -project Unbound.xcodeproj -scheme Unbound -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath "$BUILD_ROOT/DerivedData" \
  -clonedSourcePackagesDirPath "$BUILD_ROOT/SourcePackages" \
  -packageCachePath "$BUILD_ROOT/PackageCache" \
  GCC_GENERATE_DEBUGGING_SYMBOLS=NO CODE_SIGNING_ALLOWED=NO build
echo "$BUILD_ROOT/DerivedData/Build/Products/Release"
```

The first build can take 15 minutes or more. The last line prints the folder with the finished `Unbound.app`. This only checks that the source builds. To use the app, sign it with your own team as below.

## Run it on your iPhone, iPad or Mac

1. Clone the repository as above. In [`apple/UnboundApp/project.yml`](../apple/UnboundApp/project.yml), under `settings.base`, set `DEVELOPMENT_TEAM` to your ten-character Apple Team ID (on [your developer account](https://developer.apple.com/account) under **Membership details**) and `UNBOUND_APP_BUNDLE_ID` to an identifier of your own, such as `com.example.unbound`. The App Group, the Keychain group and the other targets follow from it. The defaults are neutral examples that build only without signing.
2. From the `unbound` folder, generate the project and open it:

   ```sh
   cd apple/UnboundApp
   ./generate.sh
   open Unbound.xcodeproj
   ```

   This includes the Home Screen widgets and the Watch app. Without a paid Apple developer team, leave them out with `./generate.sh --without-companions` (or `WITH_COMPANIONS=0 ./generate.sh`). Signing with a free Apple account hasn't been tried.
3. Connect and unlock your iPhone or iPad and trust the Mac. In Xcode's toolbar, choose the **Unbound** scheme and next to it your device, or **My Mac**. Press **Run**. On an iPhone or iPad, turn on Developer Mode when it asks.
4. Open Unbound, send the first message, and [connect it to your server](first-server-setup.md#3-connect-your-devices). On a Mac choose **Another computer**; **Use this Mac** needs the download.

Run `./generate.sh` again after you change targets, resources or Info.plist properties. `xcodegen generate` does the same as `./generate.sh` without options.

To update, run `git pull --ff-only`, `./generate.sh`, and build again. Install over the old app instead of deleting it first, with the same team and identifier, so it stays connected.

## What a source build contains

- Live voice settings are included. Only explicit test builds set `UnboundPortableBuild`.
- The Chrome bridge's code is included, but the Chrome extension it needs is not in this repository yet, so the app says **Chrome sharing isn’t in this build of Unbound.**
- Mac tools start with neutral defaults, and you can set them up for your own account.
- The stock OpenCode helper and Sparkle, the updater, are not included.
- Alerts on iPhone and iPad need your own relay and push key: [Push alerts for your own build](push-alerts.md).

## Make a Mac app for other people

[Public macOS release](../deploy/macos/public-release.md) describes the signed and notarized app with stock OpenCode 2.7.0, Sparkle updates and the workspace resources. `deploy/macos/fetch-opencode.py` fetches OpenCode 2.7.0 from its official release and checks pinned SHA-256 checksums.

If you publish a fork, set `UNBOUND_PUBLIC_REPO_URL` in `settings.base` of `project.yml` to your own public repository. The app's repository links and the update feed of a signed Mac app both use it, and the release packager refuses to package while it is empty.

## Check the bundled plugins and notices

Run these from the top folder of the source:

```sh
python3 -IB scripts/check_bundled_sources.py
python3 -IB scripts/check_third_party_notices.py
```

The first compares the bundled plugin archives with their package sources in `packages/` and the release catalog. The second checks the pinned list of third-party notices. Neither needs old Git history or a network.