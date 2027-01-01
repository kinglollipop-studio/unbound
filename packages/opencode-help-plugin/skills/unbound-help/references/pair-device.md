# Use it on your iPhone

Connect another iPhone, iPad or Mac to a server you already set up. A paired device gets full access to that server and its files, so pair only your own devices.

Status: A few taps, Needs a server — Needs a server; then A few taps.

Devices: Mac, iPhone, iPad; Watch pairing is separate (`watch`).

You need: Reachable private HTTPS server (for example on the same Tailscale network), a fresh single-use server invitation (valid once for one device, expires in 5 minutes), and private network access on the device. Pairing has no fee; host/network plans are separate. About 2–5 minutes if the server is ready.

## Steps
- New iPhone or iPad: Unbound opens with **Pair with a server**; tap **Scan pairing code** and point it at the terminal QR code (use the scanner inside Unbound, not the Camera app; grant camera permission if prompted). Or transfer the link securely to your own phone, paste it into **Pairing link**, and tap **Continue** (appears after you paste). Don't open the link in a browser.
- iPhone already set up: **Settings** → **Server** → server row → **Pair with a server** → **Scan pairing code**.
- New Mac: choose **Connect to another computer** from **Welcome to Unbound** (or from **Sign in to your AI**; it is the smaller link below **Get started** if a local server is available and the main button if not). Paste the complete link into **Pairing link**, click **Continue** (appears after you paste).
- Existing Mac: **Settings** → **Server** → server row → **Pair with a server**, paste the link, click **Continue**.
- On **Pair with OpenCode**, compare the address with the server's `https://…ts.net` address, then tap **Pair with OpenCode**. If it doesn't match, choose **Use another link**.
- After pairing, **Setup checklist** opens on iPhone and in a new macOS account.
- For another device later, run `sudo unbound-server pair` in the server console for a fresh QR/text link (valid once, five minutes), or use **Settings** → **Server** → **Pair another device** (remote pairing shows a QR code for another phone).

## Check that it worked
The existing server and its conversations appear; reopen the app and it reconnects; **Settings** → **Server** shows the server as **Connected**; a harmless prompt gets a reply.

## If something goes wrong

- Used/expired or malformed link → get a fresh single-use link/QR with `sudo unbound-server pair` (valid once, five minutes); don't open the link in a browser.
- “Couldn’t reach OpenCode” → connect Tailscale/private network, check host awake/HTTPS service and retry.
- “This server didn’t report OpenCode 2” → server admin checks endpoint/version; don't expose it publicly.
- Camera denied → paste the link instead.
- Keychain locked → unlock the device and retry.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Server: unbound://settings/server

## Agent notes

Check first (read-only): `GET /api/info` from the server confirms it answers; device-side connection state is app-local. The agent can list sessions to confirm a paired client sees the same server, but should not print tokens.

Who does what: Person taps/scans/pastes the link and compares the address; server admin generates a new code if expired. Agent can explain the steps or read server status.

Data and state: The pairing token is stored in the device Keychain. Chats and files remain on the server. A second pair is not a guest account; recipients can see the whole server and its files.

Not verified: Physical iPhone camera scan and Mac paste against the final public server; clean-device pairing on the signed release. Confirm by pairing a fresh iPhone and Mac to a fresh server and checking the conversation list and reply.
