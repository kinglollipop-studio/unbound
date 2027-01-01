# Start on your Mac

Set up Unbound on a Mac: it starts a private server on this Mac, connects an AI account, and opens a first chat.

Status: Works right after install, Needs an account — Works right after install for the server; Needs an account (or a reachable configured model) for the first reply.

Devices: Mac only for the local server.

You need: Apple silicon Mac (documented release route), macOS 27 or later, intact signed app, writable private home folder, internet for provider sign-in. The app has no purchase step; provider plan/API charges follow the chosen model. About 2–5 minutes excluding download and sign-in.

## Steps
- Download the official Mac build (extract the ZIP) when its public download link is available, move **Unbound** to **Applications**, and open it.
- On **Welcome to Unbound**, click **Get started** (the big button; **Run on this Mac** is the button in the server chooser, not this screen).
- Unbound starts its bundled server and shows **Choose your AI**.
- Choose **ChatGPT** → **Sign in**, **Claude** → **Sign in** (or **Install and sign in** / **Update and sign in** if Claude Code needs it), or **Use a different provider** and finish that provider's method. Or connect a local runtime such as Ollama, LM Studio or oMLX under **Model providers** if you already run one on the computer.
- Return and click **Continue**; if there is no chat yet, Unbound creates **General**.
- Type a short prompt (for example, “Reply with: first-day check complete.”) and wait for a reply.

## Check that it worked
**General** opens and a real model reply appears. The setup checklist should show **2 of 2 ready** under **To start chatting**.

## If something goes wrong

- **Continue** stays disabled → finish a provider connection first; a saved key alone may not count until checked.
- “Missing its bundled OpenCode server” or signature error → use the trusted signed package or **Connect to another computer**; don't bypass Gatekeeper.
- “OpenCode didn’t become ready” → wait for shutdown and retry; if it persists, reopen the app.
- Workspace permission error → run from your own account's private workspace; don't make it world-writable.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Setup checklist: unbound://settings/setup-checklist
- Server: unbound://settings/server
- Advanced: unbound://settings/advanced
- Connections: Models: unbound://settings/connections/models

## Agent notes

Check first (read-only): `GET /api/info` confirms the local server is up; `GET /api/provider`/`GET /api/integration` show connected accounts; a harmless provider/tool read plus a real user-visible reply confirms the model. App-local setup is not server-visible.

Who does what: Agent can inspect server status and suggest the next step. Person clicks **Get started**, completes browser sign-in, approves macOS prompts, and sends the test message.

Data and state: The local server listens only on loopback and stops when the app quits. Workspace data is in the app's Application Support folder, with projects under `Files`. Prompts and model inputs go to the chosen provider (for example OpenAI or Anthropic). Shared home memory is on by default for a new Mac workspace; the welcome notice says OpenCode can send recent chat text to its cleanup model; turn off in **Settings** → **Server** → **Advanced** → **Experiments** → **Shared home memory**.

Not verified: The public Mac download URL and a clean-account click-through of this exact flow. The current preview build is signed, notarized, stapled and scanned, but was not launched on a clean Mac or quarantined via Gatekeeper. Confirm by installing the published signed build in a new macOS user account and getting a real reply.
