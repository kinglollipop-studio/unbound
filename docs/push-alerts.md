# Push alerts for your own build

Apple push alerts work on iPhone and iPad. They need your own Apple Developer Program team, an app signed with a production APNs entitlement and topic, a relay you run, and an HTTPS server you pair the app with. There is no hosted relay and no shared credentials.

The relay is described in [deploy/apple-push/README.md](../deploy/apple-push/README.md). This page is the end-to-end checklist for a self-built app.

## What you need

- A paid Apple Developer Program team. Push Notifications requires a real team; a free personal team cannot create an APNs key or production push profile.
- A bundle ID you control, for example `com.example.unbound`, with the **Push Notifications** capability enabled on its App ID. The iOS app and its embedded extension targets also need App IDs/profiles for your team (the project's default suffixes are `.notifications`, `.share`, and `.live`; companion features add more targets).
- An APNs auth key (`.p8`) created in the Apple Developer account under **Keys** with **Apple Push Notifications service (APNs)** enabled, its 10-character **Key ID**, and your 10-character **Team ID**.
- An HTTPS OpenCode server that the iPhone or iPad can pair with and that can reach the relay's callback URL. The app requires HTTPS for notifications.
- Node.js 22 for the relay and an HTTPS reverse proxy you control at `/apple-delivery/`.

## Build the app

1. Set your team and bundle ID in `apple/UnboundApp/project.yml`, or in Xcode's Signing & Capabilities for the `Unbound` target and its iOS extensions. The base settings are `DEVELOPMENT_TEAM` and `UNBOUND_APP_BUNDLE_ID` (default `org.example.unbound`); every embedded target derives its identifier from that bundle ID.
2. The checked-in `apple/UnboundApp/project.yml` puts `UnboundPushTopic` in the app's Info.plist as `$(PRODUCT_BUNDLE_IDENTIFIER)` and generates the environment contract from `$(UNBOUND_PUSH_ENVIRONMENT)`:

   ```yaml
   UnboundPushTopic: $(PRODUCT_BUNDLE_IDENTIFIER)
   UnboundPushEnvironment: $(UNBOUND_PUSH_ENVIRONMENT)
   ```

   Keep `UnboundPushTopic` equal to the app's `CFBundleIdentifier`. The project sets `UNBOUND_PUSH_ENVIRONMENT` to `none` for simulator and other non-device builds and `development` for `iphoneos*` device builds, matching the checked-in development entitlement. The app offers enrollment only when the contract says `production`, because a development-signed build gets a sandbox APNs token that the production-only relay rejects. For a production-signed build, set `UNBOUND_PUSH_ENVIRONMENT=production` (or write `UnboundPushEnvironment` `production` into the generated Info.plist); if your signing profile removes `aps-environment`, set it to `none`. Release signing can rewrite `aps-environment`, so verify the exact signed export with `codesign -d --entitlements :- /path/to/Unbound.app` and make the generated Info.plist match it before distribution; do not infer the environment from Release optimization alone. The app reads only these public Info.plist values; it does not query code-signature entitlements at runtime. If you changed or removed these keys, restore them under `targets.Unbound.info.properties` and run `xcodegen generate` in `apple/UnboundApp`, or set the same keys directly in the generated `Info.plist` if you do not regenerate.
3. Keep the app's push entitlement in `Direct/UnboundPush.entitlements` (or `Direct/UnboundPushWithWidgets.entitlements` when companion features are enabled). For delivery through the relay's default production environment, set `aps-environment` to `production` and sign with a provisioning profile that carries the production APNs entitlement (for example an App Store, TestFlight, or Ad Hoc distribution profile; a development-signed build receives a sandbox APNs token, which production APNs rejects). Verify the signed app with:

   ```sh
   codesign -d --entitlements :- /path/to/Unbound.app
   ```

   The current app insists that `GET /apple-delivery/info` reports `"environment":"production"`, so run the relay with the default `APPLE_PUSH_ENVIRONMENT=production` unless you also change the app.
4. Keep the app and its `UnboundNotifications` Notification Service extension signed by the same team with the same `keychain-access-groups` entitlement (`$(AppIdentifierPrefix)$(UNBOUND_APP_BUNDLE_ID)` in the checked-in entitlements files). With manual signing, make sure both provisioning profiles authorize that keychain group; with automatic signing, add the shared group to both targets' Keychain Sharing capability. The extension is already in `project.yml` and `NotificationService/`: it is embedded in the iOS app, decrypts the box with the device identity in the shared Keychain, and replaces the generic banner with the conversation title and preview. The `UIBackgroundModes` value `remote-notification` is also already set in `project.yml`.
5. Install a signed build on a physical iPhone or iPad. Check the built app's Info.plist has `UnboundPushTopic` equal to its bundle ID and `UnboundPushEnvironment` `production`, and the signed entitlement has `aps-environment` `production`. A development-signed or no-entitlement build must declare `development` or `none` accordingly (simulator builds never deliver); Notifications, Help, search and the chat offer then show one plain sentence instead of enrollment controls.

## Run the relay

Generate a persistent 32-byte route key and keep it, the APNs `.p8` key, and any proxy secret outside the repository with mode `0600`:

```sh
openssl rand 32 > route-key
chmod 600 route-key AuthKey_XXXXXXXXXX.p8
```

Configure the relay from [deploy/apple-push/README.md](../deploy/apple-push/README.md), for example:

```sh
APPLE_PUSH_TOPIC=com.example.unbound \
APPLE_TEAM_ID=YOURTEAMID \
APPLE_KEY_ID=YOURKEYID1 \
APPLE_APNS_KEY_PATH=/path/outside/repo/AuthKey_XXXXXXXXXX.p8 \
APPLE_ROUTE_KEY_PATH=/path/outside/repo/route-key \
APPLE_PROXY_IDENTITY_HEADER=X-Unbound-Relay-Identity \
APPLE_PROXY_IDENTITY='replace-with-a-long-random-token' \
APPLE_DELIVERY_HOST=127.0.0.1 \
APPLE_DELIVERY_PORT=17428 \
node deploy/apple-push/relay.mjs
```

`YOURTEAMID` and `YOURKEYID1` are placeholders for your 10-character IDs. If any required setting is missing or invalid, the relay exits with a clear error instead of starting with a partial configuration.

Put an HTTPS reverse proxy in front of it on the same origin as your paired OpenCode server:

- Route `/apple-delivery/` to `127.0.0.1:17428` (or the private Unix socket configured with `APPLE_DELIVERY_SOCKET`). Keep the base path at `/apple-delivery` for the stock app.
- Terminate HTTPS with a certificate the iPhone or iPad trusts. The app refuses plain HTTP for notifications.
- On `/apple-delivery/register`, strip any client-supplied copy of `APPLE_PROXY_IDENTITY_HEADER` and add exactly one copy with `APPLE_PROXY_IDENTITY` only after your proxy has authenticated the request as you. Either use a proxy identity header supplied by your private network (for example Tailscale Serve supplies `Tailscale-User-Login`, so set `APPLE_PROXY_IDENTITY` to your own login) or have your own reverse proxy inject a random secret header on authenticated requests.
- Do not expose the raw loopback listener. A loopback TCP port is reachable by other local accounts; use the private Unix socket option if local isolation matters. Do not let proxy access logs record request URLs or headers, and do not put callback URLs in shared places.
- Make sure the OpenCode server can reach the callback URL under the paired origin and that it does not forward its own `Authorization` header to the relay (the relay rejects `Authorization` unless you chose it as the identity header).

Then pair the app with the HTTPS server and open **Settings → Notifications** on the iPhone or iPad. Turn **On this device** on and allow notifications. The app calls `GET /apple-delivery/info` (it must return your `APPLE_PUSH_TOPIC` and `"production"`), registers its APNs token with `POST /apple-delivery/register`, and stores the HTTPS callback route in OpenCode. A 403 means the proxy identity header does not match `APPLE_PROXY_IDENTITY`; "incompatible" means the relay's topic or environment does not match the app.

Routes last 60 days and are renewed while the app is used. If you change `APPLE_ROUTE_KEY_PATH`, existing routes stop working until each device turns notifications off and on again.

## What does not work

- **No hosted relay.** You run the relay and HTTPS endpoint, and no one else's relay or keys are used. A relay only accepts routes for its own route key.
- **No notification alerts on the Mac app.** The Mac app needs no relay, and the ready-made public Mac app embeds none. It has no remote push, no local system notifications, no sounds, and no app-icon badge; Sparkle update prompts are separate. See the section below for exactly what a Mac user sees.
- **iOS Simulator limits.** Use a physical iPhone or iPad for end-to-end alerts. Simulator builds declare no push environment, so alert enrollment shows the plain unavailable sentence instead of a switch. `xcrun simctl push` only injects a payload locally; it does not exercise registration, your relay, or APNs. Some recent Xcode versions can register a Simulator for sandbox APNs, but this app checks the relay's `production` environment and Simulator signing/token behavior does not prove production delivery. Treat Simulator results as local UI checks.
- **No direct push to Apple Watch.** The Watch app has no APNs entitlement; it runs independently against the server and plays a haptic only when a reply arrives while you wait in an open Watch chat. iOS can mirror iPhone alerts to a paired Apple Watch if notification mirroring is enabled.
- **No sandbox relay with the stock app.** The app checks that the relay reports `production`; it does not accept a relay configured for `sandbox`. Use a production profile/entitlement.
- **No plain HTTP.** Notifications settings require a paired HTTPS server.
- **No plaintext banners from Apple or the relay.** Apple and the relay only show the generic `Unbound` banner; the conversation title and preview appear only when the Notification Service extension can open the encrypted box on the device (for example, not before the first unlock after a restart).

## Privacy

- OpenCode chooses notification recipients and encrypts each message for the device's key (ECDH P-256, HKDF-SHA256, AES-GCM). The relay carries the base64 box unchanged and never sees plaintext; the device private key stays in the device Keychain.
- Apple and APNs see the device token, topic, delivery timing, the generic alert text (`Unbound` / `Open Unbound to see your update.`), sound, and mutable-content flag, plus the opaque `oc` box and device UUID. The Notification Service extension decrypts locally to fill in the real title and preview; lock-screen preview visibility follows iOS settings.
- The relay sees the device token, device UUID, route capabilities, and encrypted boxes. Keep it private: treat route URLs as bearer capabilities, keep route keys and the APNs `.p8` key secret (an APNs key authorizes pushes for apps in your team), and keep route URLs, tokens, and headers out of logs. The relay logs only APNs acceptance/failure by type and status.
- Silent clears use background APNs delivery; Apple may delay or drop background notifications, so a cleared alert can remain in Notification Center until the app next runs. Removing notifications in the app unregisters the device from OpenCode.

## What alerts work on the Mac app without a relay

The Mac app needs no notification relay, and the table below applies to any Mac build whether or not it has a push topic or relay. The ready-made public Mac app from `deploy/macos/package-public-mac.py` sets `UnboundPushTopic` to the release bundle ID so it matches `CFBundleIdentifier`, embeds no relay, and carries no `aps-environment` entitlement (the packager rejects one). The topic value is unused on Mac because notification registration is iOS-only, and plain source builds may leave it empty. Regardless of the topic or relay, a Mac user gets:

| Alert or signal | Works on Mac with no relay? | What it needs / why |
| --- | --- | --- |
| Remote APNs alert or silent clear | No | `OCNotificationDelegate`, notification registration, and `UNUserNotificationCenter` are compiled for iOS only (`OCNotifications.swift` is under `#if os(iOS)`). The Mac target has no `aps-environment` entitlement and never calls `registerForRemoteNotifications`. Settings → Notifications on Mac says push is available on iPhone and iPad. |
| Local system notification (banner/sound/badge) scheduled by the app | No | The active app has no macOS `UNUserNotificationCenter` scheduling, no sounds, no Dock badge, and no Dock bounce. The older `DuetKit` notification manager is not part of the `Unbound` app target. |
| In-app updates while Unbound is open | Yes | New replies, questions/permission cards, morning brief/check-ins, task and unread states appear in the open app over its normal server connection. They are not system alerts; if the app is closed or in another space, nothing pops up. |
| Unread dots, task attention counts, "Ready for review" | Yes, inside the app | Shown in the sidebar, Tasks, and chat while you look at Unbound; no Dock or app-icon badge. |
| Per-conversation notification levels for your phones | Yes, as settings | Channel settings → Notifications on Mac writes OpenCode's server-side push choice for the conversation and its tasks; it configures alerts for paired iPhone/iPad, not for the Mac. It needs a relay and enrolled phones for alerts to arrive. |
| Lost-device alert controls | Yes, as settings | Settings → Lost device lists and removes phone push registrations on the server; it does not create alerts on the Mac. |
| On-screen confirmation | Yes, server-side only | While the Mac app is active, visible, and recently used (within 2 minutes), the On-Screen plugin treats the open conversation as seen and suppresses phone alerts for it. The Mac shows no alert. |
| Dictation Live Activity | No | `UnboundLive` / ActivityKit is iOS-only, for microphone dictation on iPhone/iPad; the Mac has no Live Activities. |
| Apple Watch alert from the Watch app | No | The Watch app has no notification handling; its only alert-like feedback is a haptic when a reply finishes while you are waiting in an open Watch chat. iPhone pushes can mirror to Watch via iOS settings. |
| Signed update prompt (Sparkle) | Yes for the ready-made Mac app | `deploy/macos/package-public-mac.py` embeds Sparkle 2.11.0 and derives the update feed from `UNBOUND_PUBLIC_REPO_URL` as `<base>/releases/latest/download/appcast.xml`. The app checks the signed appcast, verifies the signed update, and asks before installing; it does not install automatically. This is an updater prompt, not a Notification Center alert, and needs no relay. Source builds do not include Sparkle or automatic updates; older builds without Sparkle show no update prompt. |
| Mac helper (`unbound-tools`) alerts | No | The helper runs tools and fills the macOS password window with a sealed password; it does not post notifications. |

In short: the Mac app needs no relay and posts no macOS notification banners, sounds, or badges. Apart from Sparkle's own update prompt in the ready-made app, it is quiet outside its own window. Push alerts are an iPhone/iPad feature, and the Mac's role is to view conversations and configure or stop alerts for paired phones.
