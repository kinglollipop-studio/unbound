# Update the app and server

Updates the Mac app, iPhone or iPad app and server separately; updating one does not update the others.

Status: A few taps, Advanced — A few taps for the downloaded Mac app; Advanced for apps you built yourself and for the server.

Devices: Mac app (the download updates itself; an app you built needs a rebuild); iPhone and iPad (rebuild today); server (one command).

You need: The downloaded Mac app, or the source you built from. For the server, an administrator account and a moment when no work is running. Updates are free. A few minutes plus the download.

## Steps
- Downloaded Mac app: it checks for new versions, downloads a signed update in the background and installs it when you quit the app. It asks only if macOS needs your permission or the app stays open for a long time. To update now, open the app's own menu at the top left and choose **Check for Updates…**.
- An app you built yourself doesn't update itself: run `git pull --ff-only`, generate the project and build again. On an iPhone or iPad, install over the old app instead of deleting it first, so it stays paired.
- Server: when no work is running, open the `unbound` folder you set it up from and run `git pull --ff-only && bash deploy/opencode/first-server/setup.sh update-pinned`. It prints `Updating OpenCode and the starter add-ons…` and then `OpenCode 2.7.0 is ready; the starter add-ons are up to date, and your chats, settings, and files were kept.`
- The server update installs the OpenCode version pinned in the source, refreshes the seven starter add-ons without changing your own settings, and keeps chats and settings. If the new version doesn't start, the previous one is put back.

## Check that it worked
**Settings** → **Server** → **About** → **App build** / **Server version** shows the expected new build/version; existing projects open; a test message works.

## If something goes wrong

- No **Check for Updates…** in the menu → this app was built from source; build a newer one.
- The updater can't reach GitHub or rejects the signature → try again on another network; don't bypass the check.
- A new iPhone build doesn't install over the old one → use the same team and bundle identifier as before.
- The server update stops or fails → run the same command again. `sudo unbound-server update` needs a hosted installer that doesn't exist yet, so use the command from the `unbound` folder.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Server: unbound://settings/server

## Agent notes

Check first (read-only): `GET /api/info` reports server version; app build is app-local (**Settings** → **Server** → **About** → **App build**). Agent cannot verify Mac/iPhone binary version from the server.

Who does what: Person taps app-update controls and enters admin password on server; agent/operator can run a server update if authorized, after checking no work is active.

Data and state: App update preserves local app data on normal signed update; server update keeps `/var/lib/unbound-opencode` data. Uninstalling or replacing the Mac app manually doesn't delete the app's Application Support data unless you remove it. Replacing an earlier Mac build with a newer one keeps the app's workspace and existing `opencode.jsonc`, but an existing workspace keeps its old starter plugins and old ask-first rules.

Not verified: An update of the published Mac app from one release to the next, and an update of a signed iPhone build. Confirm the build number and an existing chat afterwards.
