# Use widgets

Adds Home Screen and Lock Screen widgets for launching a project, checking what needs you, or starting live voice.

Status: A few taps, Advanced — Advanced for distributor/signing; A few taps once the companion build is installed/signed.

Devices: iPhone/iPad on supported OS.

You need: A companion-enabled signed build with the widget extension profiles/App Group. In the checked-in base project, `CompanionFeatures.yml` is disabled, so building/TestFlight of the base app alone does not include widgets or Watch. The extensions must be included when the companion build is made. No separate widget fee; Apple signing and optional voice/provider costs are separate. About 2–5 minutes once signed.

## Steps
- On the Home Screen use Apple's widget picker to add **Unbound** → **Launcher** (medium), **Needs you**, or **Activity** (small); on a supported Lock Screen add **Live voice** in the system widget editor.
- In Unbound: **Settings** → **General** → **Home Screen widgets** → **Share widget details** to expose project labels/counts; hold a sidebar project → **Choose for Launcher widget** (undo with **Remove from Launcher widget**).
- Launcher offers **Message**, dictation shortcut **Open dictation in chat**, and **Start live voice**.
- For the standalone shortcut routing: **Settings** → **Voice** → **Widgets** → **Start voice in** → **Everything** / **Last used for voice**.

## Check that it worked
Tapping a control opens the correct project/app section; a known count matches within the snapshot and shows an As of time.

## If something goes wrong

- Missing widget/control → validate a companion-enabled signed archive with the right extensions/profiles/App Group.
- Generic label/**Open to check** → enable **Share widget details**, open the paired app to refresh, or choose a favorite project.
- Live shortcut can't talk → check eligible model/unlocked device/Live voice prerequisites; try from inside the app.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- General: unbound://settings/general
- Voice: unbound://settings/voice

## Agent notes

Check first (read-only): No server API for widgets. Agent can inspect server pairing/model availability; the person verifies the widget on device.

Who does what: Person installs/configures widgets and toggles sharing; agent can help with server/voice prerequisites.

Data and state: Widget counts are device-local snapshots, not live server polling; project labels/counts are shared with the widget extension only after **Share widget details**. Live voice audio follows the call data rules.

Not verified: Widget picker/deep links on real signed iPhone/iPad and the public companion build; confirm on a registered device.
