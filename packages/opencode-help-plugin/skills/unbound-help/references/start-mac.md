# Start on your Mac

Set up Unbound on a Mac: it runs its own private server on this Mac, connects your AI and sends your first message.

Status: Works right after install, Needs an account — Works right after install for the server; Needs an account (or a reachable configured model) for the first reply.

Devices: Mac only for the local server.

You need: The Mac download from the Releases page at https://github.com/kinglollipop-studio/unbound/releases, macOS 27 or later, and an AI account or a local model. An app you built from source has no server of its own, so it must connect to another computer. Unbound is free; your AI provider may charge. About 2–5 minutes, not counting the download and sign-in.

## Steps
- Download the Mac app from the Releases page, open the ZIP, move **Unbound for Mac** to Applications, and open it.
- Unbound opens with a sample shop. Choose **Try the demo** to look around first: it's built in, works offline and needs no account.
- When you're ready, choose **Connect your computer**.
- On **Where should I work?**, choose **Use this Mac**. Unbound starts the server that comes with it.
- On **Choose your AI**, choose **OpenAI**, **Claude Agent** or **Other providers** and sign in. Claude Agent needs Claude Code on this Mac. If you already run Ollama, LM Studio or oMLX, choose **Use a local model** instead.
- Check **Your first message** and change it if you like. When the provider says **Ready**, choose it. Unbound creates **General** and sends your message.
- Left the tutorial with **Later**? Open Help and choose **Resume tutorial**. To start over, choose **Replay tutorial**; your connections are kept. **Help** also opens the demo again: choose “Can I try a demo without an account?”, then **Open the demo**.

## Check that it worked
**General** opens with a reply from your AI, and **Choose what to try next** appears above it. **Settings** → **Setup checklist** shows **2 of 2 ready**.

## If something goes wrong

- “Couldn’t get this Mac ready” → an app you built from source has no server of its own; choose **Another computer**. With the downloaded app, try again, then quit and reopen it.
- “The bundled OpenCode server’s signature couldn’t be verified” → delete the app and download it again from the Releases page; don't bypass Gatekeeper.
- The provider doesn't say **Ready** → open it again and finish the sign-in, or choose another provider.
- “Your computer isn’t connected” → wait a moment and choose the provider again; your draft is kept.
- Workspace permission error → run Unbound from your own account's private home folder; don't make it world-writable.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Setup checklist: unbound://settings/setup-checklist
- Server: unbound://settings/server
- Advanced: unbound://settings/advanced
- Connections: Models: unbound://settings/connections/models

## Agent notes

Check first (read-only): `GET /api/info` confirms the local server is up; `GET /api/provider`/`GET /api/integration` show connected accounts; a harmless provider/tool read plus a real user-visible reply confirms the model. App-local setup is not server-visible.

Who does what: Agent can inspect server status and suggest the next step. Person chooses **Use this Mac**, completes the browser sign-in, approves macOS prompts, and sends the first message.

Data and state: The local server listens only on loopback and stops when the app quits. Workspace data is in the app's Application Support folder, with projects under `Files`. Prompts and model inputs go to the chosen provider (for example OpenAI or Anthropic). Shared home memory is on by default for a new Mac workspace; **Where are my chats kept?** on **Where should I work?** says OpenCode can send recent chat text to its cleanup model; turn off in **Settings** → **Server** → **Advanced** → **Experiments** → **Shared home memory**.

Not verified: A real provider sign-in on a clean Mac. Confirm in a new macOS user account with the downloaded app and a real reply.
