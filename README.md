<p align="center"><img src="docs/images/unbound-icon.png" width="104" height="104" alt=""></p>

<h1 align="center">Unbound</h1>

<p align="center">Run coding agents on your own computer,<br>and talk to them from your Mac, iPhone&nbsp;or&nbsp;iPad.</p>

<p align="center">
  <a href="https://github.com/kinglollipop-studio/unbound/releases/latest"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/download-for-mac-dark.png"><img src="docs/images/download-for-mac.png" width="236" height="52" alt="Download for Mac"></picture></a>
</p>

<p align="center"><sub>For Macs with Apple silicon and macOS 27 or later. Free&nbsp;and&nbsp;open&nbsp;source.</sub></p>

<!-- Pictures: the real app with an invented project. Replace the files in docs/images to change them. -->
![Unbound on a Mac: a conversation in the middle, and on the right four tasks, one of them ready for review](docs/images/unbound-mac.png)

Send one line about your project. A lead agent splits the work among several others, asks you only what matters, and waits for your approval wherever you are. The work itself runs in [OpenCode](https://opencode.ai/), on a computer you choose.

![Unbound on three devices: an iPhone chat asks whether to fix only the crash or add tests too, an iPad shows a dark mode sketch of a shop, and an Apple Watch asks to approve a git push](docs/images/unbound-devices.webp)

*The real app, with an invented project. The iPhone, iPad and Watch apps aren't a download yet; see [below](#iphone-and-ipad).*

## Start here

### Mac

1. Download the ZIP from the [latest release](https://github.com/kinglollipop-studio/unbound/releases/latest) and unzip it. Move **Unbound for Mac** to your **Applications** folder before you open it, so it can update itself.
2. Open it and send the message that is waiting there.
3. Choose **Use this Mac**, then sign in to the AI you already use, or use a local model. Unbound brings OpenCode along, so you don't need a server.

It keeps itself up to date: signed updates install when you quit the app.

### iPhone and iPad

A public TestFlight is coming. **Want to try it before then?** Message [@MrKingLollipop on X](https://x.com/MrKingLollipop) or [ask here on GitHub](https://github.com/kinglollipop-studio/unbound/issues/new?template=testflight.yml) for access to the early TestFlight. You can also [build the app yourself](docs/build-the-app.md).

You need iOS or iPadOS 27 or later. Early builds don't send alerts with your own server yet, so open the app to see replies. Your phone also needs a computer that stays on, such as the server below; it can't use the Mac app as its server.

### Linux server

Use an empty computer or rented server with Ubuntu 24.04 or Debian 13, and a free Tailscale account:

```sh
git clone https://github.com/kinglollipop-studio/unbound && bash unbound/deploy/opencode/first-server/setup.sh
```

It installs OpenCode and Tailscale, a private network between your own devices. It asks you to sign in to Tailscale, then shows a QR code to scan in Unbound. The [server guide](docs/first-server-setup.md) has every step.

## Good to know

**Cost.** Unbound is free. You pay for your own AI: a plan such as ChatGPT or Claude, an API key, or nothing for a model on your own computer. [What can cost extra](docs/costs-and-limits.md#what-it-costs)

**Your data.** Chats, files and settings stay on the computer where OpenCode runs. Unbound has no account and no server of its own. The AI you choose receives what it needs to answer, and on a new setup OpenCode keeps notes for later chats, which you can [turn off](docs/data-and-connections.md#shared-home-memory). Anyone you pair with your server can use everything on it. [More about your data](docs/data-and-connections.md)

**Not there yet.** There is no App Store version and no app for Windows, Linux or Android. [Want to build one?](docs/other-platforms.md) The Mac app doesn't send alerts while it's closed, and agents can't use the tabs in your own Chrome. [All limits](docs/costs-and-limits.md#what-doesnt-work-yet)

## Help

- In the app: **Settings → Help**, or ask in a chat how something works.
- [Ask a question or report a fault](https://github.com/kinglollipop-studio/unbound/issues/new/choose). Issues are public, so leave out pairing links, keys and real chats.
- Private questions and security problems: <support@kinglollipop.com>. See the [security policy](SECURITY.md).

## More to read

- **Set up:** [your own server](docs/first-server-setup.md), or [the same by hand](docs/first-server.md); [dictation on your server](docs/set-up-dictation.md)
- **Use:** [your data and connections](docs/data-and-connections.md), with memory, updates, Recap and Coordinator; [costs and limits](docs/costs-and-limits.md)
- **Build:** [the app from source](docs/build-the-app.md); [how Unbound and OpenCode divide the work](docs/opencode-ownership.md); [what is bundled, and icon credits](docs/bundled-software.md); [a version for Windows, Linux or Android](docs/other-platforms.md); [contributing](CONTRIBUTING.md)

## License

[AGPL-3.0-only](LICENSE). Bundled material keeps its own terms; see [Third-party notices](THIRD_PARTY_NOTICES.md). Unbound is independent of OpenCode, Apple and the services named here.
