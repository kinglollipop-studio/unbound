# Check what is ready

Shows what is ready to chat and what is optional, with a button to fix each item.

Status: Works right after install, A few taps, Needs an account, Needs a server — Works right after install/first pairing; optional rows can be A few taps, Needs an account, or Needs a server.

Devices: Mac, iPhone, iPad.

You need: A local Mac workspace or a paired server; no separate charge. About 30–60 seconds to review.

## Steps
- The tutorial covers the same steps on a new device. The checklist shows what is still open; if you leave the tutorial with **Later**, it is one way to finish.
- Reopen **Settings** → **Setup checklist**.
- Under **To start chatting**, check **Server** (badge **Connected**; **Check connection** if offline) and the provider row. A paired server initially shows **AI provider** → **Not connected**; tap **Connect an AI provider** to open **Connections** with **Models** selected under **Model providers**.
- For Claude choose **Claude Agent** → **Use Claude Code sign-in** (see provider-claude); for other providers choose one under **Model providers** and follow the browser, device-code, or API-key prompt when offered, or follow OpenCode provider setup on the server. Charges may apply; Claude Code is not needed.
- Return to **Setup checklist** and look for **2 of 2 ready**; the AI provider row then shows the provider name and **Connected**.
- Under **Optional**, use **Dictation** → **Open Dictation settings** (or **Open microphone settings** when microphone access is off) and **Notifications** → **Set up alerts** / **Open Notifications settings** (push is iPhone/iPad only; Mac says **Unbound push notifications are available on iPhone and iPad**). If this build or server can't deliver alerts, Notifications shows one plain sentence instead of a switch. Alerts when the app is closed need an iPhone or iPad app you build yourself and your own relay (see notifications).
- On the first-day card, choose **Skip optional steps** once chat is ready or **Not now**; the checklist closes by itself when every applicable check is ready.

## Check that it worked
**Server** says **Connected**, the provider row shows the provider name and **Connected** with **2 of 2 ready**, and a real message gets a reply.

## If something goes wrong

- Offline/“Checking…” → fix **Server** first; provider check may still say **Checking…** until online.
- “Not connected”/“Couldn’t check the AI provider” → open **Settings** → **Connections** → **Sign in to a model provider**, choose the provider and retry; `Retry checking providers` refreshes the list.
- If this build or the paired server can't deliver push alerts, the optional **Notifications** row explains why and Notifications shows one plain sentence instead of a switch.
- A checklist “Connected” may count a saved untested key, and an accountless local model may not be recognized as an account — trust a real reply over the badge.
- Dictation says choose a model/Apple download → open Dictation settings; notifications unavailable → check secure `https` server, OS permission, and the server's relay.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Setup checklist: unbound://settings/setup-checklist

## Agent notes

Check first (read-only): App-local checklist state. Server side: `/api/info`, `/api/provider`, `/api/integration`. Agent can tell the person which row is failing but cannot see the checklist UI.

Who does what: Person taps rows/buttons; agent can inspect server/provider status and guide the fix.

Data and state: Reads the current server/provider/dictation/notification status; no separate storage.

Not verified: A clean signed install and an upgrade from an older one. Confirm in a new macOS user account and on a freshly paired iPhone.
