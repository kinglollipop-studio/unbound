# Update the app and server

Updates the Mac app, iPhone or iPad app and server separately; updating one does not update the others.

Status: A few taps, Advanced — A few taps on a Sparkle/TestFlight-enabled build; Advanced for source/server administration.

Devices: Mac app (Sparkle or manual replace); iPhone/iPad (TestFlight or rebuild); server (admin command).

You need: Trusted signed build/feed or TestFlight invitation; for server, admin access and a safe moment when no work is running. No provider charges for app updates; distribution/hosting fees belong to their providers. A few minutes plus download; server update usually a few minutes.

## Steps
- Mac (Sparkle-enabled build): menu **Unbound** → **Check for Updates…**, follow the updater sheet.
- The prepared public ready-made Mac app is intended to use Sparkle with a public feed, but that feed is not live; the current Mac preview build has no self-update, so quit, replace **Unbound** in Applications with the new trusted download, and reopen.
- Plain source targets also do not self-update. iPhone and iPad: in Apple's **TestFlight** → **Unbound** → **Update** (or enable Automatic Updates), or install a newer signed build over the app from the signing Mac; don't uninstall first if you want to keep pairing.
- Server: when idle, run `sudo unbound-server update` in the server console once the public installer is live. It prints `Updating OpenCode and the starter add-ons…` and then `OpenCode 2.7.0 is ready; the starter add-ons are up to date, and your chats, settings, and files were kept.`
- The server update installs only the verified OpenCode version from the current official installer, refreshes the seven starter add-ons without changing your own settings, keeps chats and settings, restores the previous binary if the new one fails to start and checks that it answers, and tells you to rerun if interrupted.

## Check that it worked
**Settings** → **Server** → **About** → **App build** / **Server version** shows the expected new build/version; existing projects open; a test message works.

## If something goes wrong

- No **Check for Updates…** menu → your build isn't updater-enabled; update manually.
- Feed unreachable/invalid signature → retry on the required network and use the official signed bundle; don't bypass verification.
- TestFlight has no newer build → check processing/group/OS compatibility or build number; same-bundle install fails → verify team/profile and cable/unlock.
- Server update fails or is interrupted → run `sudo unbound-server update` again; it restores the previous binary if the new version fails to start and checks that it answers; check the service before trying again.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Server: unbound://settings/server

## Agent notes

Check first (read-only): `GET /api/info` reports server version; app build is app-local (**Settings** → **Server** → **About** → **App build**). Agent cannot verify Mac/iPhone binary version from the server.

Who does what: Person taps app-update controls and enters admin password on server; agent/operator can run a server update if authorized, after checking no work is active.

Data and state: App update preserves local app data on normal signed update; server update keeps `/var/lib/unbound-opencode` data. Uninstalling or replacing the Mac app manually doesn't delete the app's Application Support data unless you remove it. Replacing an earlier Mac build with a newer one keeps the app's workspace and existing `opencode.jsonc`, but an existing workspace keeps its old starter plugins and old ask-first rules.

Not verified: Public Mac Sparkle feed/signature, public iPhone distribution channel, and clean update installs. The current preview build is signed and notarized but has no self-update; a real update from an earlier build preserving history was checked in the source only, not tried. Confirm with a signed update from the public feed/TestFlight and verify build number + existing chat.
