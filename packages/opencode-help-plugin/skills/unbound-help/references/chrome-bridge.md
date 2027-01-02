# Use signed-in Chrome

Lets a conversation read a Chrome tab you share from a Mac, or open tabs on sites you allow, using your existing browser sign-ins.

Status: A few taps, Advanced — A few taps once the prerequisite below is met; Advanced for the first setup (about 5–12 minutes).

Devices: Mac only for setup/browser host; a paired iPhone/iPad or Mac can chat with the same server.

You need: Mac build with the bundled extension, a compatible OpenCode Client MCP on the same server, Chrome profile connected, and per-site permission. Optional **Unbound Chrome** plugin adds discovery/skill; it doesn't connect a Mac itself. No bridge fee shown; Chrome profile sites, selected model, and hosting have their own costs. The first Mac download and an app built from the public source don't include the extension yet, so Chrome Bridge isn't available there.

## Steps
- On the Mac: **Settings** → **Connections** → **Apps** → **Chrome** → **Chrome Bridge** (also **Computer** → **Chrome Bridge** where supported).
- Choose **Open Chrome** or **Copy Extensions address**; open `chrome://extensions`, turn on Developer mode, drag the **Unbound Chrome** folder from **Show in Finder** or use Load unpacked.
- In Chrome's Extensions menu open **Unbound for Chrome** → **Connect this profile** (or **Try again**).
- For a specific tab: extension Share this tab, then Unbound **Share Chrome Tab…**, paste into the 16-character share code → **Claim Tab**; confirm **Tab linked**.
- **Insert into conversation draft** is optional.
- For sites, use Allow this site in the extension, not all sites.
- Ask the chat to read a benign element on the shared/allowed tab.

## Check that it worked
The tab shows **Tab linked** and the chat can read a benign page element or open an allowed site in a background tab; foreground tab pause behaves as expected.

## If something goes wrong

- Missing extension/profile/wrong Mac → verify the correct build, Chrome profile, and same server; use **Forget Chrome Profile…** → **Forget profile** and reconnect.
- Foreground tab pauses agent access → switch to another Chrome tab.
- Inactive/incorrect chat or offline → reopen the target chat and bridge, use a fresh share code, and never put the code in chat.
- “Chrome sharing isn’t in this build of Unbound”, or no **Chrome Bridge** at all → this build doesn't include the extension, or client MCP isn't available on this server.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Chrome: unbound://settings/connections/chrome
- Connections: Plugins: unbound://settings/connections/plugins

## Agent notes

Check first (read-only): Read `GET /api/mcp` with `location[directory]` set to the project’s absolute path. Verify the response’s `location.directory` before checking the Chrome MCP server. Check bridge status if exposed, or read a shared/allowed tab. Don’t navigate to sensitive pages as a check.

Who does what: Person installs/loads the extension, connects the profile, allows sites, and shares tabs; agent can read/use the permitted page.

Data and state: Browser sign-ins remain in the Mac Chrome profile. Permitted page data can reach the OpenCode server/model. Chrome profile data stays on the Mac; the conversation runs on the paired server.

Not verified: Clean Mac + paired-device browser flow and public build behavior; confirm with a disposable site/tab.
