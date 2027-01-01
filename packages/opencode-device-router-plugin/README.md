# DeviceRouter for OpenCode

Sign in to DeviceRouter once, then let conversations rent remote iOS simulators and Android emulators from Linux or macOS. It uses the `agent-device` command line pinned to 0.22.21 (MIT, Callstack) and its DeviceRouter provider plugins pinned to the same version. Nothing is installed globally.

## Accounts and setup

This is an optional server-side add-on for OpenCode. It needs no credentials from us.

- Your own DeviceRouter account, signed in once through the device-code flow below. Rentals are billed to that account.
- Every rental is limited by the `minutes` and `max_usd` caps you pass to `rent`; there is no default cap.
- On first use, the plugin installs `agent-device@0.22.21` and its DeviceRouter provider plugins with npm into its own state directory. Nothing is installed globally.

## Setup

Add `@unbound/opencode-device-router` to `plugins` in OpenCode, then open Unbound → **Settings → Connections → Apps → DeviceRouter**. Tap **Sign in**: the page shows a link and a short code, you approve it in a browser on any device, and the row changes to **Signed in until <date>**. No localhost callback is needed.

The sign-in is one private CLI session file on the OpenCode server (`<stateDir>/agent-state/auth/cli-session.json`, mode 0600, directory mode 0700). Its token is never shown to a model or written to logs. OpenCode stores only the connection label and expiry; the plugin supplies a device-code OAuth method and writes the CLI session file itself. Removing the connection in OpenCode signs out: the plugin tries to return every rental, ends the cloud login, and removes the local session. A rental is only marked returned when DeviceRouter confirms it stopped or its deadline has passed; anything else stays in `status().active` with its deadline and is reported in the sign-out result.

By default `stateDir` is `$XDG_STATE_HOME/unbound-device-router` or `~/.local/state/unbound-device-router`. It contains:

- `runtime/` and `agent-home/`: the pinned `agent-device@0.22.21` CLI and `@agent-device/router@0.22.21` provider plugins, installed with npm on first use.
- `agent-state/`: the single `AGENT_DEVICE_STATE_DIR` shared by every folder. One daemon serves all open folders and sessions; it exits after its idle window.
- `rentals/`: one journal file per rental (job name, owner session, deadline, limit, final charge).
- `screenshots/`: default PNG output.
- `watchdog.lock`: held only while a rental is active.

Options (for tests or custom servers): `stateDir`, `cli` (path to an `agent-device.mjs` to use instead of installing), `node`, `cloudBaseUrl` (HTTPS, or HTTP on loopback), `env`, `watchdog: false`, `cwd`.

## Tools

Two compact Code Mode tools, shared by every folder:

- `device_router`: `status`, `list`, `rent`, `release`, `cost`. `rent` requires a job name, `minutes` (5–1440) and `max_usd` (positive, at most six decimals); there is no default cap. Connecting is not permission to spend: rent only after the user agrees to a time and money cap. `list` and `status` never spend. Missing sign-in, missing access and low balance come back as `signed_out`, `no_access` and `no_balance`/`needs_account` with the cloud's own message.
- `device_router_device`: `install`, `open`, `snapshot`, `screenshot`, `press`, `fill`, `type`, `scroll`, `orientation`, `fold`, `close` against a named rental. It never rents or changes the budget.

Every rental is limited by both `--max-minutes` and `--max-usd`. The receipt (`usd`, `usdMicros`, `billedSeconds`, `status`) comes back from `release` and from `cost`. `release` returns `ok: true` only when DeviceRouter confirmed the stop, when the CLI reports that specific connection is gone, or when the deadline has passed (then `releaseConfirmed` is false and `closedBy` says why). Otherwise it returns `ok: false` and the rental stays open with its deadline. A rental is also returned:

- when the renting conversation's run ends (`session.execution.succeeded`, `session.idle`), fails or is interrupted;
- when the session is deleted;
- at its deadline, or when the OpenCode server process exits, by a separate Node watchdog that runs only while a rental is active;
- on plugin startup, for journals left by an earlier server process (a startup sweep runs once per server, before a new rental).

## Provider notes (agent-device 0.22.21)

What was checked on rented devices and in the CLI's own code:

- **No provider can fold the iPhone Duo.** Both Revyl and Limrun refuse `fold` with `UNSUPPORTED_OPERATION`; only a local iOS Simulator on a Mac host has the fold helper. Use `fold` only to see that refusal, not to test a folded layout.
- **The Duo shows only one size.** In a hosted Duo session the screenshots stayed 466×678 portrait; no provider gives a second outer/inner size. Treat it as one fixed-size device.
- **Sideways orientation is unproven.** Limrun reported success for `orientation`, but its screenshots stayed byte-identical in portrait. Revyl refused with a device-credential 403. Do not rely on rotation results.
- **Existing XCUITests cannot run there.** DeviceRouter sessions are driven by agent-device's own commands (`open`, `snapshot`, `press`, `fill`, `scroll`, `screenshot`, `batch`, `.ad` replay). There is no documented way to upload and run an `xcodebuild test` XCUITest bundle in a rented simulator.
- **Use iOS 27 providers only for a build made with the iOS 27 SDK.** A simulator `.app` whose `MinimumOSVersion` is 27.0 fails on Run Cloud's iOS 26 iPhone 17e and iPad A16; lowering the plist lets it install but the SDK-27 app exits to Home. Revyl and Limrun offer iOS 27 simulators (Duo, iPhone, iPad). Offers advertise only "iOS 27", "iOS 26" or "iOS 18"; the exact version seen on a Duo was iOS 27.1, and no provider listed 27.3.
- Pass `--needs app-install` (or `needs: ["app-install"]`) when the job installs its own simulator `.app`.
- A simulator `.app` copied from macOS must not contain AppleDouble `._*` files, and its files must be readable by the CLI. Revyl accepts `fill` and refuses `type`; Limrun supports `fill` and `type`. Prefer `fill` for text entry so the same tool works on both.
- Provider gaps: Revyl refuses `uninstall`, `reinstall`, `push`, `logs`, clipboard, alerts and recording; Limrun supports recording and push simulation. App extensions, widgets, app groups and real push delivery inside a rented simulator were not exercised.

## Tests

```sh
node --test
python3 -B test_opencode.py --opencode /path/to/opencode-2.6.7
python3 -B test_opencode.py --opencode /path/to/opencode-2.7.0
```

The unit tests use a pretend CLI and cloud endpoint. `test_opencode.py` runs isolated stock OpenCode servers in standard and full Code Mode with a pretend model, cloud and CLI; it makes no outside requests and tests startup sweep, sign-in, both limits, device commands, automatic return when a turn ends, sharing across folders, and sign-out. The sign-in test also checks that the real agent-device CLI reads the session file this plugin writes.
