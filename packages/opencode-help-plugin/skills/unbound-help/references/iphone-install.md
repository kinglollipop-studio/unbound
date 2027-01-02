# Install on iPhone or iPad

Puts Unbound on an iPhone or iPad. TestFlight by invitation is coming; until then you build it yourself with Xcode. There is no App Store download. The phone connects to your server; it does not run one.

Status: Needs an account, Advanced — Advanced: today you build it yourself. TestFlight by invitation is coming.

Devices: iPhone and iPad (target iOS/iPadOS 27.0 in this revision).

You need: A Mac with Xcode 27 or later (iOS 27 and macOS 27 SDKs), XcodeGen, an Apple developer team for signing, an iPhone or iPad with iOS or iPadOS 27 or later, and a server to connect to. Allow 20–60 minutes the first time. Apple's Developer Program costs US $99 a year (local currency varies). A build signed with a free Apple account has not been tried. Server and AI costs are separate.

## Steps

### Build it yourself

- Get the source: `git clone https://github.com/kinglollipop-studio/unbound && cd unbound/apple/UnboundApp`. The full steps are linked from the README at https://github.com/kinglollipop-studio/unbound.
- In `project.yml`, set `DEVELOPMENT_TEAM` to your team and `UNBOUND_APP_BUNDLE_ID` to an identifier of your own. The other identifiers follow from it.
- Run `./generate.sh`, or `./generate.sh --without-companions` to leave out the widgets and the Watch app. Then open `Unbound.xcodeproj`.
- Connect and unlock the iPhone or iPad, accept Trust This Computer, choose the Unbound scheme and your device, and press Run. Turn on Developer Mode when the device asks.
- Open Unbound, choose **Connect your computer** and connect it to your server (see `pair-device`). To look around without a server first, choose **Try the demo**.

### TestFlight

- TestFlight by invitation is coming. There is no public link and no date yet.

## Check that it worked
The app launches, pairs, shows the server's conversations, and a prompt gets a reply; **Settings** → **Server** → **About** → **App build** shows the build after relaunch.

## If something goes wrong

- Signing fails → correct team/bundle IDs/capabilities/profiles/device registration.
- Xcode doesn't see device → unlock, trust cable, update Xcode/device support, enable Developer Mode.
- Missing build permission/entitlement → verify your own team actually supports the extension/app group/APNs capability used.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Server: unbound://settings/server

## Agent notes

Check first (read-only): Server side `/api/info`; device-side app build is visible under **Settings** → **Server** → **About** → **App build**; server can list sessions but not verify the client binary.

Who does what: Person owns Apple signing, device trust and Developer Mode. Agent can prepare the commands and check server pairing.

Data and state: The app stores pairing material in the Keychain; chats and files stay on the server.

Not verified: Signing and installing this source on a physical iPhone or iPad. The unsigned build runs in GitHub's checks.
