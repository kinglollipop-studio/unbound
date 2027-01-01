# Run your own server

Install a private OpenCode server on a Linux machine you control so your Mac, iPhone and iPad can reach the same chats over Tailscale.

Status: A few taps, Needs a server, Advanced — Needs a server; Advanced to set up for provisioning; pairing is A few taps once ready.

Devices: Server is Linux; Mac, iPhone, and iPad pair to it.

You need: One spare Linux computer left on, or a fresh rented server, with internet and a terminal using an administrator account (`sudo` or root login). Tested choices: Ubuntu 24.04 LTS x86-64 and Debian 13 x86-64; Ubuntu 24.04 arm64 and Debian 13 arm64 are accepted by the installer but have not been rehearsed with OpenCode 2.7.0 and a physical device. Suggested rental starter 2 vCPU / 4 GB RAM / 20 GB disk for chat with an online provider (not a tested minimum). Do not install over another OpenCode setup or on a server already serving Tailscale HTTPS port 443 or using port 4096. Install the Unbound app on your iPhone/Mac first (this guide provides no app download), and Tailscale on each iPhone/Mac signed in with the same account; free Tailscale Personal is enough. The installer needs `curl`; on a minimal image run `sudo apt-get update && sudo apt-get install -y curl ca-certificates` first (omit `sudo` if signed in as root). Hosting is billed by your chosen host/provider; AI usage is separate. Setup downloads about 130 MB and usually takes a few minutes.

## Steps
- Install Tailscale on each iPhone/Mac and sign in with the same account; keep it on. On the Linux server, run the public installer command once it is live (the public installer address is not live yet and returns 404).
- Follow the terminal in order: it prints `Setting up OpenCode on this computer…`; if needed, `Open this link to sign in to Tailscale, then return here.` (open the link in a browser, sign in with the same account, approve the new computer if asked); if needed, enable MagicDNS and in the Tailscale admin console open DNS → HTTPS Certificates, turn on HTTPS certificates, then press Enter in the same terminal.
- Setup installs OpenCode 2.7.0 and runs it under a separate non-administrator account with systemd (restarts after crash or reboot, listens only on `127.0.0.1:4096`), sets up private Tailscale Serve HTTPS (no public Funnel and no public OpenCode port), and installs the seven checksum-verified starter add-ons: coordinator, Artifacts, Proactive, Fallback, Limits, Quiet Alerts, and Unbound Help, with the same starter instructions and ask-first rules as the Mac app.
- It prints a QR code and the same private link as text, with these messages: `On your iPhone, open Unbound, find Pair with a server, and tap Scan pairing code.` and `On your Mac, open Unbound, choose Connect to another computer, paste the link below into Pairing link, then click Continue.` and `Check that the address matches, then choose Pair with OpenCode.` The link works once for one device and expires in 5 minutes; `sudo unbound-server pair` makes a new one.
- It also tries to install Claude Code for Claude subscriptions without signing in; if that fails, setup continues and says how to retry with `sudo unbound-server claude`. If setup says nothing about Claude Code, it was installed or already available.
- Setup finishes with `Starter add-ons are installed: coordinator, Artifacts, Proactive, Fallback, Limits, Quiet Alerts, and Unbound Help. Updates refresh them, and your own settings are kept.`
- Shared home memory is on by default for new servers: OpenCode can send recent chat text from projects to the AI model used for daily cleanup. Turn it off in **Settings** → **Server** → **Advanced** → **Experiments** → **Shared home memory**.

## Check that it worked
The terminal prints the pairing link/QR and the starter add-ons message; on the server `tailscale status` shows connected; all seven starter add-ons are active; after pairing, a chat gets a one-line reply and can make an artifact.

## If something goes wrong

- Public installer command returns 404 → the installer is not live yet; don't rent a server for it or use a placeholder.
- Tailscale HTTPS step → enable MagicDNS first if asked and HTTPS certificates in the admin console, then return to the same terminal and press Enter; setup leaves existing routes alone.
- Setup stops about Tailscale Funnel/port 443 → run `tailscale status` and `tailscale serve status`; turn Funnel off with `sudo tailscale funnel --https=443 off` or another route with `sudo tailscale serve --https=443 off` if that route belongs to nothing else, then rerun; if it belongs to another service, use another server.
- Setup stops about port 4096 → run `sudo ss -ltnp 'sport = :4096'` to see the program; keep it and use another server, or stop it and rerun setup.
- Pairing link expired or already used → `sudo unbound-server pair` makes a new one (valid once, five minutes).
- Can't reach server → check Tailscale is connected on iPhone/Mac and the server is awake/online; if setup didn't finish the private address, rerun setup.
- Claude Code didn't install → `sudo unbound-server claude`.
- Remove the server service or reset paired devices → `sudo unbound-server remove` or `sudo unbound-server reset-sign-ins`; see backup and lost-device entries.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Server: unbound://settings/server
- Advanced: unbound://settings/advanced
- Setup checklist: unbound://settings/setup-checklist

## Agent notes

Check first (read-only): `GET /api/info` reports version (expected 2.7.0), `GET /api/plugin` and `/api/provider` show server state. Server admin commands below are operator-only.

Who does what: Person/operator creates the server, signs in to Tailscale, and runs `sudo` commands; the guide's commands can be pasted by the person. An agent with shell/root access could assist, but must not install over another service or expose the server.

Data and state: Chats, working files, settings, and credentials live under `/var/lib/unbound-opencode` on the server; don't delete that folder to repair. Tailscale keeps the server on a private network; the guide sets up no public Funnel and no public OpenCode port. Model inputs go to the chosen provider from the server.

Not verified: Real Tailscale sign-in and HTTPS certificate prompts, physical iPhone scan and Mac pairing against a live server, app screens on a physical device, Ubuntu 24.04 arm64 on OpenCode 2.7.0, Debian 13 arm64, non-root sudo flow, real provider sign-in, the 130 MB/few-minute duration, and public deployment. Offline unit tests pass and container walks on Ubuntu 24.04 x86-64 and Debian 13 x86-64 passed fresh install, guards, reboot, pairing, update, rollback, interrupted update, route and Funnel rejection, all seven starters active, reset sign-ins, and remove. Confirm by running the public page's steps on a fresh supported server and pairing both a physical iPhone and a Mac.
