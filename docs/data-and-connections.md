# Your data and connections

## What stays where

Unbound sends your messages and the attachments you pick to the OpenCode server you chose: the one inside the Mac app, or your own. OpenCode keeps the sessions and handles model requests, tool permissions and provider connections. An online model or a connected tool receives what it needs for your request. Read the terms of the server, models and tools you use.

On the device, the app keeps your sign-in to the server in the Keychain, and your unsent drafts. [How Unbound and OpenCode divide the work](opencode-ownership.md) lists the rest.

## Who can see your work

A paired device can open every session on that server and work with its files. A project folder is not a wall between people. Give everyone who needs separate access their own server, operating system account and workspace.

A pairing link is like a password. It works once, for one device, and expires after five minutes.

## Shared home memory

Shared home memory is on by default on a new server from the Linux guide and on a new Mac setup. OpenCode writes notes as files on the server and can use them in later conversations. Once a day it can send recent chat text from all your projects to the AI model it uses for tidying them. If that model is online, the text goes to its provider, which may charge for the request. Notes from one project can turn up in another.

To turn it off, go to **Settings → Server → Advanced → Experiments → Shared home memory** for that server. This stops new recall. It doesn't delete saved notes or remove text already in a conversation. Pairing with a server or updating never turns it on for an existing workspace.

## Updates

- **Mac download:** checks for new versions, downloads a signed update in the background and installs it when you quit the app. It asks only if macOS needs your permission or the app stays open for a long time. To update now, choose **Check for Updates…** in the app's own menu at the top left.
- **An app you built:** doesn't update itself. [Build it again](build-the-app.md#run-it-on-your-iphone-ipad-or-mac).
- **Linux server:** [update your server](first-server-setup.md#update-your-server). Managed servers check a public file on GitHub for tested releases. GitHub receives a normal HTTPS request, not your chats, server settings or pairing credentials. Unbound sends no update telemetry.

## Alerts

Alerts when the app is closed exist only on iPhone and iPad. They need your own Apple developer build, an APNs key and a small relay, described in [Push alerts for your own build](push-alerts.md). The Mac app shows approvals, questions and unread chats inside its window. It doesn't use push or post macOS notifications.

## Connections

**Settings → Connections** is where you add model providers, apps, skills and plugins. Most services sign in with your own account. Each plugin and server add-on that comes with Unbound has a README in [`packages/`](../packages/) that says which account it needs, if any.

- **Live voice calls (ChatGPT Live)** need an OpenAI API key on your server with access to a GPT Live model. OpenAI processes the call audio under your own API account and bills it.
- **Recap** is an optional connection to your own Recap server. It always asks for your HTTPS address, because Unbound doesn't include one. See [Use Recap with Unbound](recap.md).

## Coordinator

Coordinator adds instructions for the lead agent and its workers. OpenCode's role picker and workers also work without it.

- The Linux setup command and the Mac download install the same starter add-ons, including Coordinator **0.1.3**. Setups they manage keep that version.
- A server you [set up by hand](first-server.md) starts with stock OpenCode alone.
- On a server you connect to, Unbound shows an existing Coordinator, but its controls are read-only: the app doesn't install, remove, replace or reload it.
- Coordinator doesn't add the separate project-plan and milestone view.
