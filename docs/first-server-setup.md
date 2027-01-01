# Set up your own Unbound server

Use a spare Linux computer you can leave on, or a fresh Linux server you rent. OpenCode does the work there; Unbound on your iPhone or Mac connects to it over a private Tailscale network. The computer needs internet access and a terminal where you can use an administrator account (`sudo` or a root login).

This guide runs the installer from a clone of this repository on your Linux server. You don't need a hosted installer. If you'd rather configure the server yourself, follow the [manual instructions](first-server.md).

Choose **Ubuntu 24.04 LTS** on **x86-64 (amd64) or arm64**, or **Debian 13** on **x86-64**. Ubuntu 24.04 x86-64 and Debian 13 x86-64 went through the full installer walkthrough. Ubuntu 24.04 arm64 was tried earlier with real Tailscale HTTPS and a command-line Apple client, not with the current OpenCode 2.7.0 build or a physical iPhone; Debian 13 arm64 is accepted by the installer but has not been rehearsed. A physical iPhone and a Mac pairing still need a live check before outside use. Don't install over another OpenCode setup or on a computer that already serves something else over Tailscale HTTPS port 443 or uses port 4096.

If you're renting, start with **2 vCPUs, 4 GB of memory and 20 GB of disk** for chat using an online AI provider. This is a suggested starter size, not a tested minimum. Large projects, local models and model downloads need more. Check the final rental price before you create the server; AI charges are separate.

## 1. Get your devices ready

Open the Unbound build you already have on the iPhone or Mac you want to pair. If you don't have one, this guide doesn't provide an iPhone build or a Mac download; install the Unbound app before you pair. On a Mac, the server pairing steps work in a new macOS user account with the app's **Welcome to Unbound** screen, and on a Mac that already has a local server through **Settings → Server**.

Install Tailscale on each iPhone or Mac you will pair, and sign in with the same account. Tailscale lets your devices reach the server on a private network without opening a public port. Its [free Personal plan](https://tailscale.com/pricing) is enough for this noncommercial setup. On iPhone, install Tailscale from the App Store; on Mac, install it from [tailscale.com/download/mac](https://tailscale.com/download/mac). Connect Tailscale on each device and keep it on while you use Unbound. Setup installs Tailscale on the Linux server and connects it to this same private network. Have the apps ready before making a pairing code so you have the full five minutes to use it.

## 2. Open the Linux terminal

On a computer in front of you, open its **Terminal** app. For a rented server, sign in to the hosting website, select the new server, and open its web console. On [Akamai/Linode](https://techdocs.akamai.com/cloud-computing/docs/access-your-system-console-using-lish), choose **Launch LISH Console** and sign in as `root` using the password you set when creating the server. On [DigitalOcean](https://docs.digitalocean.com/products/droplets/how-to/connect-with-console/), open the Droplet and choose **Web Console**, or **Actions → Connect**. If your provider gives you an SSH command instead, paste that command into Terminal on your own computer first. When the prompt belongs to the Linux server, paste the setup command there—not in the hosting website's address bar or in Unbound.

If Git isn't installed on the server, run `sudo apt-get update && sudo apt-get install -y git ca-certificates`. If you signed in as root, omit `sudo` here and in the commands below.

On this repository's GitHub page, choose **Code → HTTPS** and copy the clone URL. In the Linux terminal, run `git clone URL unbound`, replacing `URL` with the address you copied. Run `cd unbound` to enter the clone, then run:

```sh
bash deploy/opencode/first-server/setup.sh
```

Keep the `unbound` folder for retries and updates. Run the setup command from that folder each time rather than copying the script out by itself. Setup installs any missing tools, Tailscale and stock OpenCode; it still needs internet access for those downloads.

### What setup shows in the terminal

You may be asked for your Linux administrator password. Start with the terminal open and follow the messages shown there:

1. **Setting up OpenCode on this computer…**
2. If the server isn't signed in yet: **Open this link to sign in to Tailscale, then return here.** Open the Tailscale link in a browser on your computer or phone, sign in with the same Tailscale account you use on your iPhone or Mac, and approve the new computer if asked.
3. If needed: **In the Tailscale admin console, open DNS → HTTPS Certificates, turn on HTTPS certificates, then press Enter here.** Enable **MagicDNS** first if the console asks. A network administrator may need to do this. Tailscale publishes the server's hostname in certificate records; the server itself stays private. Return to the same Linux terminal. If it closed, paste the setup command again. If setup skips either Tailscale step, that part is already ready on this server.
4. The terminal shows a QR code and the same private link as text:
   - **On your iPhone, open Unbound, find Pair with a server, and tap Scan pairing code.**
   - **On your Mac, open Unbound, choose Connect to another computer, paste the link below into Pairing link, then click Continue.**
   - **Check that the address matches, then choose Pair with OpenCode.**

Setup downloads about 130 MB and usually takes a few minutes. It does not install Claude Code or sign in to an AI account. If you want to use Claude Agent with a Claude subscription, run `sudo unbound-server claude` on the Linux server after setup. Otherwise, skip it and choose your provider in Unbound.

Shared home memory is on by default for new servers: OpenCode can send recent chat text from your projects to the AI model it uses for daily cleanup; turn it off in **Settings → Server → Advanced → Experiments → Shared home memory**.

OpenCode is the only server installed for Unbound. It runs as a separate account without administrator rights; systemd starts it after a crash or restart. Tailscale Serve connects to the local OpenCode listener with trusted HTTPS. There is no public Funnel or public OpenCode port to enable.

Setup also installs the same starting add-ons as the ready-made Unbound Mac app: Coordinator, Artifacts, Proactive, Fallback, Limits, Quiet Alerts, and Unbound Help. The seven package archives, `new-workspace-instructions.md` and `new-workspace-permissions.json` are checked into the clone under [`deploy/opencode/first-server/site/unbound/packages/`](../deploy/opencode/first-server/site/unbound/packages/). Setup reads these files from the clone and checks their SHA-256 hashes against the pins in `setup.sh` before installing them. It does not fetch starter add-ons from the website.

## 3. Pair your devices

The pairing link works once, for one device, and expires in five minutes. Don't open it in a browser or put it in a chat or ticket. If it expires, run `sudo unbound-server pair` in the Linux console for a new one (leave off `sudo` if signed in as root). Whoever pairs gets full access to this OpenCode server and the files its account can access, so pair only your own devices.

### On iPhone

On a new account, Unbound opens with **Pair with a server**. If Unbound is already set up on the iPhone, open **Settings → Server**, click the server row, and scroll to **Pair with a server**. Under **Pair with a server**, tap **Scan pairing code** and point the iPhone at the QR in the terminal. Use the scanner inside Unbound, not the iPhone Camera app. Give Unbound camera access if prompted. If you can't scan, transfer the link securely to your own phone, paste it into **Pairing link**, then tap **Continue** (the button appears after you paste). Don't open the link in a browser.

Compare the address on the **Pair with OpenCode** screen with the `https://…ts.net` address in the terminal's link. If they match, tap **Pair with OpenCode**. If they don't, tap **Use another link** and use the correct link.

### On Mac

In a new macOS user account, Unbound opens with **Welcome to Unbound**. Choose **Connect to another computer**—it's the smaller link below **Get started** when the bundled local server is available, or the main button when it isn't. If you chose **Get started** and see **Sign in to your AI**, choose **Connect to another computer** at the bottom instead. If Unbound is already set up on that Mac, open **Settings → Server**, choose the server listed there, and find **Pair with a server**.

Under **Pair with a server**, paste the complete link from the terminal into **Pairing link**. The **Continue** button appears after you paste; click **Continue**. On the **Pair with OpenCode** screen, check that the server address matches the `https://…ts.net` address in the terminal's link, then click **Pair with OpenCode**. If you see **Use another link**, use that to try a different link.

To pair a second device later, run `sudo unbound-server pair` in the Linux console for a fresh QR and text link. On an already paired iPhone or Mac, **Settings → Server → Pair another device** also shows a QR code for another phone.

### Connect an AI provider

After pairing, Unbound opens **Setup checklist** on an iPhone and in a new macOS user account. If it doesn't open, open **Settings → Setup checklist**. Under **To start chatting**, **Server** should say **Connected**; **AI provider** says **Not connected**. Choose **Connect an AI provider**. It opens **Connections** with **Models** selected, under the **Model providers** heading.

- **Claude subscription:** Choose **Claude Agent**, then choose **Use Claude Code sign-in**. Unbound opens a terminal sheet titled **Sign in to Claude Code**. Open Claude's sign-in link in the browser—choose **Open sign-in in browser** below the terminal, or click the link in the terminal. On iPhone the browser opens inside Unbound; on Mac it opens in your browser. Approve the sign-in in the browser (sign in to your Claude account if Claude asks), copy the code Claude shows, close the browser sheet to return to the terminal sheet, paste the code at the prompt, and press Return. Unbound closes the terminal sheet and returns to the **Claude Agent** screen. Wait for **Connected**. If it says **Claude Code signed in** without **Connected**, or offers **Check sign-in again**, choose **Check sign-in again**. You can finish sign-in without returning to the Linux console once Claude Code is installed. If you skipped the optional install or it failed, run `sudo unbound-server claude` on the server, then try again in Unbound. You can also open that provider screen directly from **Settings → Connections → Models → Claude Agent**. If Unbound says the host uses specific Claude profiles, use [Claude Code's host sign-in](https://code.claude.com/docs/en/authentication) with the intended account, then reopen **Connections** and choose **Check sign-in again**. A free Claude account doesn't include Claude Code.
- **Other providers:** Choose the provider you already use under **Model providers**. Follow the browser, device-code or API-key prompt when OpenCode offers one. If it doesn't offer interactive sign-in, follow [OpenCode's provider setup](https://opencode.ai/docs/providers/) on the server. A separate provider subscription or usage charges may apply. You don't need Claude Code to use other providers.

Return to **Setup checklist** after signing in. The AI provider row should show the provider as **Connected**. The checklist also offers optional **Dictation** and **Notifications** steps; if it stays open, choose **Skip optional steps** to finish it. You can change Dictation and Notifications later in **Settings**.

## 4. Send your first message

If you don't see a channel yet, choose **New channel**, enter a **Channel name** such as `First chat`, and choose **Create**. Send **“Reply with: first-day check complete.”** and check that you get one reply. Pairing and signing in don't send a message or choose a model for every future chat.

Dictation is optional; [server transcription needs its own setup](set-up-dictation.md). This setup doesn't send push alerts; open Unbound to check for replies and approvals. Apple push alerts need your own relay on a self-built iPhone or iPad app, described in [Push alerts for your own build](push-alerts.md). On Mac, the checklist's Notifications row says **Push alerts are available on iPhone and iPad.**

## Update your server

When no work is running, open a terminal in the `unbound` clone on the server and run:

```sh
git pull --ff-only && bash deploy/opencode/first-server/setup.sh update-pinned
```

This uses the OpenCode version and starter files pinned by the updated checkout and keeps your chats, files and settings. It does not use the hosted installer; `sudo unbound-server update` requires that installer to be available. Changed starter add-ons can restart the service even when OpenCode stays on the same version. If the new version can't start, setup puts the previous binary back, checks that it answers, and tells you. If setup is interrupted, run the update command again.

## If you need to come back

| What happened | What to do |
| --- | --- |
| The link expired or was used | In the Linux console run `sudo unbound-server pair`. Use the new code; it works once for five minutes. On an already paired iPhone or Mac, **Settings → Server → Pair another device** also makes a code for another phone. You don't need to reinstall or sign into Tailscale again. |
| Unbound can't reach the server | Make sure Tailscale is connected on your iPhone or Mac and the server is online in the same private network. In the server console, `tailscale status` should print the server; Tailscale on your iPhone or Mac should show it connected. If the installer didn't finish setting up the private address, run the setup command again. On Mac, the server must also be awake. |
| You want to update | Follow [Update your server](#update-your-server) from the clone. |
| Setup stopped about Tailscale Funnel or a route | Setup leaves existing routes alone. Run `tailscale serve status` in the Linux console to see them. Turn Funnel off with `sudo tailscale funnel --https=443 off`, or another route on port 443 with `sudo tailscale serve --https=443 off`, then run setup again. If that route belongs to something else, use another server. |
| Setup stopped about port 4096 | Run `sudo ss -ltnp 'sport = :4096'` in the Linux console to see which program uses OpenCode's port. Keep it running and use another server, or stop it and run setup again. |
| You want to remove the server | Run `sudo unbound-server remove`. This stops the service, removes the private route created by setup (not Tailscale itself), and removes the `unbound-server` command; run the setup command again if you want to reinstall. Your files and chats stay on the computer. |
| You want to sign out paired devices | Run `sudo unbound-server reset-sign-ins` in the server console. This restarts OpenCode and signs out every paired device. Run `sudo unbound-server pair` for each device you still have. |
| You lost an iPhone or Mac | In [Tailscale Machines](https://console.tailscale.com/admin/machines), verify the lost device, open its menu, choose **Remove**, then **Remove machine**. Mark an iPhone as lost in Find My. This blocks that network route but doesn't clear the device's OpenCode sign-in. If you think the sign-in was exposed, run `sudo unbound-server reset-sign-ins`; this restarts OpenCode and signs out every paired device. Run `sudo unbound-server pair` once for each device you still have. |
| Install or repair Claude Code (optional) | In the Linux console run `sudo unbound-server claude`. It installs or repairs Claude Code for the OpenCode account and tells you where to sign in on your iPhone or Mac. |

Working files, settings, and chat data are kept under `/var/lib/unbound-opencode`, the server account's home. Don't delete that folder to repair an installation.
