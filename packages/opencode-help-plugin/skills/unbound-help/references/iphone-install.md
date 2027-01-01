# Install on iPhone or iPad

Installs the Unbound iPhone or iPad app by building it from source or through a TestFlight invitation. There is no App Store download. The phone connects to your server; it does not run one.

Status: Needs an account, Advanced — Advanced for source build; Needs an invitation for TestFlight.

Devices: iPhone and iPad (target iOS/iPadOS 27.0 in this revision).

You need: For source build: Mac with Xcode and matching SDK, XcodeGen, package access, Apple signing team/profiles, and a reachable server; about 20–60 minutes the first time. For TestFlight: an authorized invitation for the exact app, Apple's TestFlight app, and about 5–10 minutes for the tester. Apple Developer Program paid membership is US $99/year (local currency varies) for distribution; a Personal Team build of the stock target was not verified. Server/model costs separate.

## Steps

### source build

- From the public source root, `cd apple/UnboundApp`, run `xcodegen generate`, open `Unbound.xcodeproj`; under Signing & Capabilities, choose your own team and matching bundle/App Group/extension identifiers and profiles (not the checked-in team's).
- Select the Unbound scheme and your device; unlock and cable-connect it; accept Trust This Computer; in Xcode use Run or Device Hub.
- Enable Developer Mode if required and confirm after restart.
- Launch Unbound, pair to the server (`pair-device`); **Setup checklist** opens after a new pairing, then send a harmless prompt.

### TestFlight

- Install Apple's TestFlight, accept the invitation for this app, tap **Install**, open Unbound, pair, and send a test message.
- There is no verified public TestFlight link or current build; don't present it as a general download.

## Check that it worked
The app launches, pairs, shows the server's conversations, and a prompt gets a reply; **Settings** → **Server** → **About** → **App build** shows the build after relaunch.

## If something goes wrong

- Signing fails → correct team/bundle IDs/capabilities/profiles/device registration.
- Xcode doesn't see device → unlock, trust cable, update Xcode/device support, enable Developer Mode.
- No TestFlight build → check invitation account/group, processing, and OS eligibility with the distributor.
- Missing build permission/entitlement → verify your own team actually supports the extension/app group/APNs capability used.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Server: unbound://settings/server

## Agent notes

Check first (read-only): Server side `/api/info`; device-side app build is visible under **Settings** → **Server** → **About** → **App build**; server can list sessions but not verify the client binary.

Who does what: Person owns Apple signing/team invitations, Xcode signing, device trust/Developer Mode, and TestFlight acceptance. Agent can prepare commands/docs and check server pairing.

Data and state: The app stores pairing material in Keychain; chats/files stay on the server. TestFlight/Apple handle distribution; app data stays on the phone.

Not verified: Any signed physical iPhone/iPad install from the public copy, TestFlight distribution, and clean source build of public branch. Confirm on a fresh Mac/Xcode and a registered device.
