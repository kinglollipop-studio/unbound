# Set up your own Unbound server

OpenCode does the work on a Linux computer that stays on. Unbound on your iPhone, iPad or Mac connects to it over Tailscale, a private network between your own devices. Setup takes a few minutes, plus two sign-ins.

You need:

- **An empty Linux computer or rented server** with Ubuntu 24.04 LTS or Debian 13, internet, and an administrator account (`sudo` or `root`). If you rent, 2 vCPUs, 4 GB of memory and 20 GB of disk is a reasonable start for an online AI; that is a suggestion, not a tested minimum. Large projects, local models and model downloads need more. Check the final rental price first.
- **Unbound** on the device you want to connect. See [Start here](../README.md#start-here).
- **A Tailscale account.** The [free Personal plan](https://tailscale.com/pricing) is enough for your own devices and noncommercial use.
- **An AI you already use**, or a local model. Its provider may charge you.

Don't use a computer that already runs OpenCode, serves something over Tailscale HTTPS on port 443, or uses port 4096. Prefer to do it by hand? Follow the [manual steps](first-server.md).

## 1. Put Tailscale on your devices

Install Tailscale on each iPhone, iPad or Mac you will connect: from the App Store, or from [tailscale.com/download](https://tailscale.com/download). Sign in with the same account everywhere and keep it on. Tailscale lets your devices reach the server without opening a public port.

Do this first, because the pairing link in step 3 is valid for only five minutes.

## 2. Run setup on the server

Open a terminal on the server. For a rented server that is the web console or the SSH command your provider gives you ([Akamai/Linode](https://techdocs.akamai.com/cloud-computing/docs/access-your-system-console-using-lish): **Launch LISH Console**, [DigitalOcean](https://docs.digitalocean.com/products/droplets/how-to/connect-with-console/): **Web Console**). On many rented servers you sign in as `root` with the password you chose when you created it. Paste this into that terminal, not into a browser's address bar or into Unbound:

```sh
git clone https://github.com/kinglollipop-studio/unbound && bash unbound/deploy/opencode/first-server/setup.sh
```

If it says `git: command not found`, install Git and run the command again:

```sh
sudo apt-get update && sudo apt-get install -y git ca-certificates
```

Signed in as `root`? Leave out `sudo`, here and below. Keep the `unbound` folder: retries and updates run from it.

Setup installs the tools it needs, Tailscale and OpenCode, about 130 MB in all. It may ask for your Linux password first. Then it asks for two things:

1. **Open this link to sign in to Tailscale, then return here.** Open the link in any browser, sign in with the same Tailscale account, and approve the new computer if asked. Setup waits three minutes.
2. Only if it is still off: **In the Tailscale admin console, open DNS → HTTPS Certificates, turn on HTTPS certificates, then press Enter here.** Turn on **MagicDNS** first if the console asks. Tailscale then publishes the server's name in public certificate records; the server itself stays private.

If setup skips one of these, it is already done. If setup stops or the terminal closes, run `bash unbound/deploy/opencode/first-server/setup.sh` again; it continues where it left off.

At the end, the terminal shows a QR code and the same private link as text.

## 3. Connect your devices

The link works once, for one device, for five minutes. For a new one, run `sudo unbound-server pair`. Treat it like a password: whoever uses it gets full access to this server and its files. Don't open it in a browser or paste it into a chat.

**New iPhone or iPad:** open Unbound, send the first message, choose **Scan the code** and point it at the QR code. Use the scanner inside Unbound, not the Camera app. Can't scan? Choose **Use a link instead**, paste the whole link into **Pairing link** and choose **Continue**.

**New Mac:** open Unbound, send the first message, choose **Another computer**, paste the whole link into **Pairing link** and click **Continue**.

On **Is this your computer?**, compare the address with the `https://…ts.net` address in the terminal. If they match, choose **Connect this device**. If not, choose **Use another link**.

**Unbound is already set up on the device:** open **Settings → Server**, choose the server listed there and find **Pair with a server**. On an iPhone or iPad use **Scan pairing code**; otherwise paste the link into **Pairing link** and choose **Continue**. Compare the address, then choose **Pair with OpenCode**.

**One more device later:** run `sudo unbound-server pair` again, or choose **Settings → Server → Pair another device** on a device that is already connected.

## 4. Connect your AI

A new server takes you to **Choose your AI**. A server that already has chats opens straight away; there, and any time later, use **Settings → Connections → Sign in to a model provider**.

- **ChatGPT, or an API key:** choose **OpenAI** or **Other providers** and follow the sign-in. If OpenCode offers no sign-in for your provider, see [OpenCode's provider setup](https://opencode.ai/docs/providers/).
- **Claude subscription:** this needs Claude Code on the server, which setup doesn't install. Run `sudo unbound-server claude` there once. In Unbound choose **Claude Agent**, then **Use Claude Code sign-in**. A terminal sheet opens: choose **Open sign-in in browser**, approve, copy the code Claude shows, go back to the terminal, paste it and press Return. Unbound then closes the terminal sheet. If it doesn't say **Connected** yet, choose **Check sign-in again**. A free Claude account doesn't include Claude Code.
- **Local model:** choose **Use a local model** if Ollama, LM Studio or oMLX runs on the server.

When the provider says **Ready**, choose it. Unbound creates the channel **General** and sends your first message. When the answer arrives, you're done.

Left the tutorial with **Later**? **Settings → Setup checklist** shows what is still open.

## Optional

- **Dictation** works with Apple's own on the device. [Transcription on your server](set-up-dictation.md) needs its own setup.
- **Alerts when the app is closed** aren't part of this setup. They need your own relay and an iPhone or iPad app you build yourself: [Push alerts for your own build](push-alerts.md). On a Mac, the checklist says **Push alerts are available on iPhone and iPad.**

## What setup changes on the server

- OpenCode 2.7.0 runs under its own account, `unbound-opencode`, without administrator rights. It starts again after a crash or restart.
- It listens only on the server itself. Tailscale Serve gives it a private HTTPS address. No public port, no Tailscale Funnel.
- It adds seven starter add-ons, the same as in the Mac app: Coordinator, Artifacts, Proactive, Fallback, Limits, Quiet Alerts and Unbound Help. They, `new-workspace-instructions.md` and `new-workspace-permissions.json` come from [your clone](../deploy/opencode/first-server/site/unbound/packages/), not from a website, and are checked against the SHA-256 checksums in `setup.sh`.
- **Shared home memory is on.** OpenCode can send recent chat text from your projects to the AI model it uses for daily cleanup. To turn it off: **Settings → Server → Advanced → Experiments → Shared home memory**. [More about it](data-and-connections.md#shared-home-memory).
- Chats, files and settings are in `/var/lib/unbound-opencode`. Don't delete that folder to repair an installation.

## Update your server

For a server installed from this guide, run:

```sh
sudo unbound-server update
```

This installs only a tested, signed Unbound release. It waits for OpenCode work to finish before restarting. Your chats, files, settings and personal add-ons stay on the server. If the new release doesn't start, the updater tries to bring the previous release back and reports what happened.

If the OpenCode version changes, the updater needs enough free disk space for a temporary local database backup. It checks before restarting, and restores the backup if the new OpenCode doesn't become ready. The backup is removed after a successful update. If you moved the OpenCode database outside the setup's default location, back it up and use the manual Git update instead.

If a database restore can't finish, for example because the disk is full, OpenCode stays off until the restore can finish. A crash in the seconds before the update is recorded as complete can lose messages sent during those seconds.

### Enable updates on a server installed earlier

When no work is running, go to the `unbound` folder on the server and run this once:

```sh
git pull --ff-only && bash deploy/opencode/first-server/setup.sh update-pinned
```

You can still use the Git command to install the OpenCode and add-on versions pinned in the checkout. Use it again if Unbound tells you the signing key has changed and you have verified the new installer. A server you set up by hand is not managed by Unbound; update it the same way you installed it.

## If something goes wrong

| What happened | What to do |
| --- | --- |
| The link expired or was used | Run `sudo unbound-server pair` for a new one. |
| Unbound can't reach the server | Check that Tailscale is on, on your device and on the server (`tailscale status`), with the same account. Then run setup again. |
| Setup stopped about Tailscale Funnel or a route | Setup leaves existing routes alone. `tailscale serve status` shows them. Turn Funnel off with `sudo tailscale funnel --https=443 off`, or a route on port 443 with `sudo tailscale serve --https=443 off`, and run setup again. If something else needs that route, use another server. |
| Setup stopped about port 4096 | `sudo ss -ltnp 'sport = :4096'` shows the program that uses it. Stop it and run setup again, or use another server. |
| Claude Code is missing or too old | Run `sudo unbound-server claude`. |
| Unbound says the host uses specific Claude profiles | Use [Claude Code's own sign-in](https://code.claude.com/docs/en/authentication) on the server with the right account, then choose **Check sign-in again**. |
| You want to sign out all devices | Run `sudo unbound-server reset-sign-ins`. It restarts OpenCode. Then pair each device you still have. |
| You lost a device | Remove it under [Tailscale Machines](https://console.tailscale.com/admin/machines) (**Remove**, then **Remove machine**), and mark an iPhone as lost in Find My. That closes its way in, but its sign-in stays valid. To end that too, run `sudo unbound-server reset-sign-ins`. |
| You want to remove the server | Run `sudo unbound-server remove`. It removes OpenCode, its private route and the `unbound-server` command. Tailscale, your chats and your files stay. |

## What has been tried

On January 2, 2027, these commands were followed in empty Ubuntu 24.04 and Debian 13 systems, on x86-64 and arm64: setup, the pairing link, the update, Claude Code, signing out all devices, a crash, removal and a second installation. Setup reached Tailscale's real sign-in page; from there a stand-in took Tailscale's place. An earlier version was used with real Tailscale HTTPS on Ubuntu 24.04 arm64 with a command-line Apple client. Scanning the code with a physical iPhone and connecting a real Mac haven't been checked with this version.
