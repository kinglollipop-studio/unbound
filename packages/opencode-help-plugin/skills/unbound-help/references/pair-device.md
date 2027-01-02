# Use it on your iPhone

Connect another iPhone, iPad or Mac to a server you already set up. A paired device gets full access to that server and its files, so pair only your own devices.

Status: A few taps, Needs a server — Needs a server; then A few taps.

Devices: Mac, iPhone, iPad; Watch pairing is separate (`watch`).

You need: Reachable private HTTPS server (for example on the same Tailscale network), a fresh pairing link (works once for one device, expires in 5 minutes), and private network access on the device. Pairing has no fee; host/network plans are separate. About 2–5 minutes if the server is ready.

## Steps
- On the server, run `sudo unbound-server pair` for a fresh QR code and link, or on a device that is already connected open **Settings** → **Server** → **Pair another device**.
- New iPhone or iPad: open Unbound, choose **Connect your computer**, then **Scan the code**, and point it at the QR code. Use the scanner inside Unbound, not the Camera app, and allow the camera if asked. No second screen? Choose **Use a link instead**, paste the whole link into **Pairing link** and choose **Continue**. Don't open the link in a browser.
- New Mac: open Unbound, choose **Connect your computer**, then **Another computer**, paste the whole link into **Pairing link** and click **Continue**.
- On **Is this your computer?**, compare the address with the `https://…ts.net` address on the server, then choose **Connect this device**. If it doesn't match, choose **Use another link**.
- Unbound already set up on that device: **Settings** → **Server** → the server listed there → **Pair with a server**. Scan with **Scan pairing code** or paste the link and choose **Continue**, compare the address, then choose **Pair with OpenCode**.
- A server that already has chats opens straight away. On a new server, **Choose your AI** comes next, and then your first message is sent.

## Check that it worked
The existing server and its conversations appear; reopen the app and it reconnects; **Settings** → **Server** shows the server as **Connected**; a harmless prompt gets a reply.

## If something goes wrong

- Used, expired or malformed link → get a fresh one with `sudo unbound-server pair` or **Pair another device**; don't open the link in a browser.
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

Not verified: Scanning with a physical iPhone and pasting on a Mac against a real server. Confirm by pairing both with a fresh server and checking the conversation list and a reply.
