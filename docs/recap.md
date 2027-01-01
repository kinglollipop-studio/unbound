# Use Recap with Unbound

The Recap connection lets Unbound search recorded conversations and bring their transcripts and recaps into a conversation. Each person connects to their own Recap server; Unbound does not include a Recap address.

## What you need

- Your own Recap server with its connector set up, reachable over HTTPS at your domain (for example `recap.yourdomain.com`).
- A Recap account signed in on your iPhone, with the app's **Recap in Claude** upload turned on.
- A **Services ID** for Sign in with Apple on the web, registered for your Recap domain and return URL.

## Set up your Recap server

These steps are from Recap's own setup guide.

1. In the Recap app on your iPhone, go to **Settings** → **Recap in Claude** and turn on **Use Recap in Claude**. Choose **Include Audio** if you want audio in the mirror. If another iPhone already shares with Claude, tap **Use This iPhone for Claude**. Uploads go to your Recap server, not to a Claude account, and the server stores them encrypted with `mirror.key`.
2. In Apple's Certificates, Identifiers & Profiles, open **Identifiers**, choose **+**, select **Services IDs**, and register one such as `com.yourname.recap.web`.
3. Open the Services ID, tick **Sign in with Apple**, and choose **Configure**: set the primary App ID to your app, the domain to your Recap domain, and the return URL to `https://recap.yourdomain.com/oauth/apple/callback`. Save.
4. On the Recap server, set `RECAP_APPLE_WEB_SERVICES_ID=com.yourname.recap.web` in `/etc/recap/recap.env`, then run `dc up -d --force-recreate service`.

If you use a build of the Recap iPhone app made by someone else (such as a TestFlight build), the Services ID must be created in that build's Apple team and its owner must register your domain and return URL. A Services ID from your own team returns a different Apple user identifier and will not match the account the app created.

## Add Recap in Unbound

1. Open **Settings** → **Connections** and search for **Recap**. A Recap link in chat can also open setup. If Unbound couldn’t check the existing connection, retry from Connections without reopening the link.
2. Enter your own Recap server address, starting with `https://`, such as `https://recap.yourdomain.com/mcp`. A base address such as `https://recap.yourdomain.com` is completed with `/mcp`.
3. Choose **Connect**. OpenCode signs you in to your Recap server; sign in with the same Apple Account you use in the Recap app.

## Check that it works

The Recap connection appears under **Connected** in Connections. Open a chat and try:

> Find the conversation where we discussed launch timing and summarize the decision.

It should search the conversations available to your account on your Recap server. If sign-in fails, check that the Services ID, domain and return URL match your Recap server and that you signed in with the same Apple Account as the app.
