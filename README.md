# Unbound

Unbound is a Mac, iPhone and iPad app for running coding agents on your own computer with [OpenCode](https://opencode.ai/). Send one line from your phone: a lead agent splits the work among several others, asks you only what matters, and waits for your approval wherever you are.

<!-- Picture: replace docs/images/unbound-mac.png to change it. Use the real app with an invented project. -->
![Unbound on a Mac: a conversation in the middle, and on the right four tasks, one of them ready for review](docs/images/unbound-mac.png)

*The real app, with an invented project.*

## Start here

OpenCode does the work on a computer you choose. Unbound is how you talk to it.

### Mac

<p><b>The Mac download isn't published yet.</b> Until it is, you can <a href="docs/build-the-app.md">build the app yourself</a> and connect it to the Linux server below.</p><!-- Delete this whole line when the release is published; the steps below then appear.
1. Download the ZIP from the [latest release](https://github.com/kinglollipop-studio/unbound/releases/latest), unzip it. In Finder, move **Unbound for Mac** to **Applications** before opening it so automatic updates can work.
2. Open it and send the message that is waiting there.
3. Choose **Use this Mac**, then sign in to the AI you already use. Unbound brings OpenCode along, so you don't need a server.

It keeps itself up to date: signed updates install when you quit the app.
<!-- -->

### iPhone and iPad

TestFlight by invitation is coming. Until then, [build the app yourself](docs/build-the-app.md). Your phone also needs a computer that stays on, such as the server below; it can't use the Mac app as its server.

### Linux server

Use an empty computer or rented server with Ubuntu 24.04 or Debian 13:

```sh
git clone https://github.com/kinglollipop-studio/unbound && bash unbound/deploy/opencode/first-server/setup.sh
```

It installs OpenCode and Tailscale, a private network between your own devices. It asks you to sign in to Tailscale, then shows a QR code to scan in Unbound. The [server guide](docs/first-server-setup.md) has every step.

## What you need

| To | You need |
| --- | --- |
| Use the Mac download | An Apple silicon Mac with macOS 27 or later, and an AI account or a local model |
| Work from your iPhone or iPad | iOS or iPadOS 27 or later, and a computer that stays on |
| Run a server | Ubuntu 24.04 or Debian 13, and a free Tailscale account |
| Build the app yourself | An Apple silicon Mac with Xcode 27 and XcodeGen, and a server to connect to |

## What it costs

Unbound is free and open source. You pay for your own AI: a plan such as ChatGPT or Claude, an API key, or nothing for a model on your own computer. A rented server and live voice calls (your own OpenAI API key) cost extra. Building for your own iPhone may need Apple's developer program, US $99 a year.

## Where your data goes

- Chats, files and settings stay on the computer where OpenCode runs. Unbound has no account and no server of its own.
- The AI you choose receives what it needs to answer, including files the agents read.
- On a new setup, **Shared home memory** is on: OpenCode keeps notes for later chats, and recent chat text can go to your AI to tidy them. You can [turn it off](docs/data-and-connections.md#shared-home-memory).
- Anyone you pair with your server can use everything on it. Pair only your own devices.

More in [Your data and connections](docs/data-and-connections.md).

## What doesn't work yet

- **Alerts when the app is closed:** only in an iPhone or iPad app you build yourself, with [your own small relay](docs/push-alerts.md). The Mac app shows what is waiting inside its window.
- **App Store:** there is no App Store version, and no app for Windows, Linux or Android.
- **Chrome on your Mac:** agents can't use the tabs in your own Chrome yet, neither in the first Mac download nor in an app you build.

## Help

- In the app: **Settings → Help**, or ask in a chat how something works.
- [Ask a question or report a fault](https://github.com/kinglollipop-studio/unbound/issues/new/choose). Issues are public, so leave out pairing links, keys and real chats.
- Private questions and security problems: <support@kinglollipop.com>. See the [security policy](SECURITY.md).

## More to read

- [Set up your own server](docs/first-server-setup.md), or [do it by hand](docs/first-server.md)
- [Build the app](docs/build-the-app.md)
- [Your data and connections](docs/data-and-connections.md): memory, updates, Recap, Coordinator
- [Dictation on your server](docs/set-up-dictation.md)
- [What is bundled, and icon credits](docs/bundled-software.md)
- [How Unbound and OpenCode divide the work](docs/opencode-ownership.md)
- [Contributing](CONTRIBUTING.md)

## License

[AGPL-3.0-only](LICENSE). Bundled material keeps its own terms; see [Third-party notices](THIRD_PARTY_NOTICES.md). Unbound is independent of OpenCode, Apple and the services named here.