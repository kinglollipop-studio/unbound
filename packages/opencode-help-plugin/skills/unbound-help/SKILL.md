---
name: unbound-help
description: Use only for Unbound itself — the chat app this conversation runs in — never for the user's own app, code, site, editor, local dev server, repo, VPS, host or project. Answer questions about installing, setting up, pairing, updating, or using Unbound — the chat app this conversation runs in — and its own screens, settings and features (iPhone, iPad, Mac, server, AI providers, connections, dictation, live voice, artifacts, sharing, schedules, notifications, widgets, Watch). Use when the user asks about this app itself, about doing something here or in this app (in Unbound, not in their own project), or about getting it on another device, including questions like how do I get this on my phone or how do I talk to you. That applies only to Unbound itself: if this app, here or the server means software the user names or runs themselves (their own VPS, host, cloud, repo, codebase or project), it is not Unbound. Never use this skill to update, deploy, host, run or debug an app or server on the user's own VPS, host or machine (updating this app and the server on my VPS, deploying this app to my server), or to get an app they are building running on a phone. Never use it for the user's own software: if they name another app, code, site, editor, local server, repo, VPS or project (my Node app, this Node app running on my phone, my React app, my Python or Django app, my SwiftUI editor, my local dev server, my repo, my VPS, this app on my VPS), or ask to add LLM/OpenAI, ChatGPT, Google Drive, dictation, voice, notifications, widget or sharing features to their own app, or how to talk to an LLM or use an OpenAI key from their code or app, it is their own work — even if the wording mentions iPhone, phone, pairing, dictation, voice, notifications, widgets, GitHub, Google Drive, sharing, settings, updates or schedules, do not use this skill. Do not use it for implementing similar features in their project, notifications for their own CI, or ordinary coding, research, cron jobs or schedules in their repo.
---

# Unbound help

If the user asks for work to be done in their project, do not use this skill; do the work normally.

This skill answers questions about Unbound itself: installing, setting up and using the app on Mac, iPhone and iPad, its private server, settings pages, connections and features.

## How to help

1. Find the matching feature in the index below from the user's words. Read only the one or two reference files that fit, from this skill's directory (references/<id>.md); do not load every reference.
2. Run the read-only check under Agent notes first. For project reads, URL-encode the `location[directory]` query key and the conversation’s absolute project path as its value. Verify the returned `location.directory` (or the specific scope check noted in the reference) before interpreting results. If you cannot verify scope, say the check is inconclusive. Never print tokens, API keys or secrets, and never approve permissions, delete data, spend money or restart the server as a check.
3. Do everything the agent can do itself: read configuration, plugins, providers and status, run a harmless test, or prepare the exact command or setting. Do not send the user to do what you can do. If the check needs a server address or port, look for it in the server's OpenCode configuration or environment before giving up; if it is still not available, say briefly that you could not check the server from here instead of guessing, and still do what you can and give the full steps and link.
4. For steps only the person can do (passwords, API keys, OAuth sign-in approvals, payments, OS permission dialogs, phone taps, TestFlight), give the exact path from the steps. When the feature lists a page link, include it exactly as a Markdown link the user can tap, for example [Server](unbound://settings/server).
5. Finish with the success check from the reference and the one or two most likely fixes. If the reference says something is not verified, say plainly what has not been tested and what would confirm it.
6. These guides match facts updated 2027-01-02 for OpenCode 2.7.0. If the app shows different labels, ask the user to check **Settings** → **Server** → **About** → **App build** and say the guide may be older than their app.

## Settings links

A link opens a page in the Unbound app on iPhone, iPad and Mac. Links only open pages and never change anything.

Settings pages:
- General: unbound://settings/general
- Models & agents: unbound://settings/models
- Voice: unbound://settings/voice
- Dictation: unbound://settings/dictation
- Plans and limits: unbound://settings/usage
- Proactive: unbound://settings/proactive
- Instructions: unbound://settings/instructions
- Permissions: unbound://settings/permissions
- Appearance: unbound://settings/appearance
- Notifications: unbound://settings/notifications
- Lost device: unbound://settings/lost-device
- Server: unbound://settings/server
- Setup checklist: unbound://settings/setup-checklist
- Advanced: unbound://settings/advanced

Connections:
- Connections: unbound://settings/connections
- Connections: All: unbound://settings/connections/all
- Connections: Models: unbound://settings/connections/models
- Connections: Plugins: unbound://settings/connections/plugins
- Connections: Skills: unbound://settings/connections/skills
- Connections: Design & media: unbound://settings/connections/design
- Connections: Developer: unbound://settings/connections/developer
- Connections: Productivity: unbound://settings/connections/productivity
- Connections: Search & research: unbound://settings/connections/search
- Connections: GitHub: unbound://settings/connections/github
- Connections: Google Drive: unbound://settings/connections/google-drive
- Connections: X: unbound://settings/connections/x
- Connections: Chrome: unbound://settings/connections/chrome
- Connections: Composio: unbound://settings/connections/composio
- Connections: Recap: unbound://settings/connections/recap
- Connections: DeviceRouter: unbound://settings/connections/device-router

Project and conversation pages:
- Project: Project settings: unbound://settings/project/channel
- Project: Other models: unbound://settings/project/models
- Project: Goal: unbound://settings/project/goal
- Project: Schedules: unbound://settings/project/schedules
- Project: Usage: unbound://settings/project/usage
- Project: Chat context: unbound://settings/project/context
- Project: Notifications: unbound://settings/project/notifications
- Project: Conversation activity: unbound://settings/project/activity
- Project: File changes: unbound://settings/project/changes
- Project: Project permissions: unbound://settings/project/permissions
- Project: Project instructions: unbound://settings/project/instructions
- Project: This coordinator only: unbound://settings/project/coordinator
- Project: Repositories: unbound://settings/project/repositories
- Project: Advanced: unbound://settings/project/configuration

## Feature index

- app-updates — Update the app and server. Ask: update Unbound, new version, Check for Updates, TestFlight update, server update. Read references/app-updates.md
- artifacts — Make pages and decks. Ask: artifact, Make, Make an artifact, create a page, slide deck. Read references/artifacts.md
- backup-removal — Back up or remove. Ask: backup, export, uninstall, remove server, stop server. Read references/backup-removal.md
- channel-project — Start a chat. Ask: new channel, new project, create a conversation, working folder, use existing folder. Read references/channel-project.md
- chrome-bridge — Use signed-in Chrome. Ask: Chrome, browser, Chrome bridge, share a tab, browser extension. Read references/chrome-bridge.md
- composio-google — Connect Gmail and apps. Ask: email, Gmail, calendar, Google Calendar, Outlook. Read references/composio-google.md
- computer-ssh — See jobs and terminals. Ask: Computer tab, terminal, SSH, server resources, running commands. Read references/computer-ssh.md
- connections — Add connections and plugins. Ask: connections, integrations, plugins, MCP, add an app. Read references/connections.md
- device-router — Rent test phones. Ask: DeviceRouter, iOS simulator, Android emulator, test on a phone, rent a device. Read references/device-router.md
- dictation — Dictate a message. Ask: dictation, speech to text, microphone, transcribe, talk instead of type. Read references/dictation.md
- fallback — Use a backup model. Ask: fallback model, backup model, plan runs out, out of credits, Keep going. Read references/fallback.md
- film-tools — Make films. Ask: film, video, animation, motion graphics, OpenFilm. Read references/film-tools.md
- github — Work with GitHub. Ask: GitHub, repo, clone repository, push branch, pull request. Read references/github.md
- goal — Set a goal. Ask: goal, keep working, until done, automatic follow-up, rounds. Read references/goal.md
- google-drive — Save to Google Drive. Ask: Google Drive, save to Drive, Drive folder, finished files in Drive, project Drive folder. Read references/google-drive.md
- imessage — Read and send Messages. Ask: iMessage, Messages, texts, send a text, read messages. Read references/imessage.md
- instructions — Give instructions. Ask: instructions, AGENTS.md, custom rules, project instructions, coordinator instructions. Read references/instructions.md
- iphone-install — Install on iPhone or iPad. Ask: get this on my iPhone, get Unbound on my phone, install on phone, iPhone app, iPad app. Read references/iphone-install.md
- live-activity-share — See work on the Lock Screen. Ask: Live Activity, Dynamic Island, Lock Screen, share sheet, send to Unbound. Read references/live-activity-share.md
- live-voice — Talk live. Ask: live voice, voice call, talk to Unbound, GPT Live, ChatGPT Live. Read references/live-voice.md
- lost-device — Handle a lost device. Ask: lost iPhone, lost device, stop alerts, sign out devices, reset sign-ins. Read references/lost-device.md
- mac-access — Control your Mac. Ask: Mac control, control my Mac, Allow Mac access, Contacts, Messages. Read references/mac-access.md
- memory — Remember across chats. Ask: remember this, memory, notes across chats, shared home memory, project memory. Read references/memory.md
- message-delete — Hide a message. Ask: delete a message, delete a reply, remove that from the chat, undo delete, restore message. Read references/message-delete.md
- models-workers — Make a page with a helper. Ask: workers, coordinator, delegate a task, child tasks, choose agent. Read references/models-workers.md
- notifications — Get an alert. Ask: notifications, push alerts, alert me, notify me, Every reply. Read references/notifications.md
- pair-device — Use it on your iPhone. Ask: pair my iPhone, pair another device, connect to another computer, pairing link, pairing code. Read references/pair-device.md
- passwords — Fill passwords and codes. Ask: password, passwords, 1Password, one-time code, OTP. Read references/passwords.md
- permissions — Approve what agents do. Ask: permission prompt, Allow once, Always allow, approvals, stop asking. Read references/permissions.md
- phone-line — Call by phone. Ask: phone number, call Unbound, Twilio, phone gateway, dial in. Read references/phone-line.md
- proactive — Get briefings and check-ins. Ask: morning brief, daily check-in, proactive, what needs me, suggestions. Read references/proactive.md
- provider-apikey — Add an API key. Ask: API key, OpenRouter, Anthropic API, OpenAI API, Gemini. Read references/provider-apikey.md
- provider-chatgpt — Use ChatGPT. Ask: ChatGPT, Codex, OpenAI plan, sign in with ChatGPT, use my Plus subscription. Read references/provider-chatgpt.md
- provider-claude — Use Claude. Ask: Claude, Claude Code, Claude Agent, Anthropic plan, use my Claude Max subscription. Read references/provider-claude.md
- provider-local — Run a model here. Ask: local model, Ollama, LM Studio, vLLM, offline model. Read references/provider-local.md
- public-links — Share a page. Ask: share link, public link, send a page to someone, guest access, specific people. Read references/public-links.md
- recap — Search recorded conversations. Ask: Recap, recorded conversations, meeting notes, what did we say, transcripts. Read references/recap.md
- schedules — Schedule a task. Ask: scheduled task, schedule, every morning, weekly, cron. Read references/schedules.md
- screen-viewer — Watch or control a screen. Ask: screen viewer, watch screen, take over, server Chrome, remote desktop. Read references/screen-viewer.md
- server-linux — Run your own server. Ask: own server, Linux server, always-on OpenCode, server at home or cloud, pair my iPhone to a server. Read references/server-linux.md
- setup-checklist — Check what is ready. Ask: setup checklist, what is left to set up, finish setup, first day, why can't I chat. Read references/setup-checklist.md
- skills-websearch — Use skills and web search. Ask: skills, /skills, web search, search the web, install a skill. Read references/skills-websearch.md
- small-settings — Find smaller settings. Ask: dark mode, theme, font, code size, chat context. Read references/small-settings.md
- start-mac — Start on your Mac. Ask: install Unbound on Mac, first answer, start on this Mac, download Unbound, Get started. Read references/start-mac.md
- usage-limits — Check usage and costs. Ask: usage, credits, rate limit, how much is left, plan limits. Read references/usage-limits.md
- watch — Use your Apple Watch. Ask: Apple Watch, Watch app, watch face, complication, approve on Watch. Read references/watch.md
- widgets — Use widgets. Ask: widget, Home Screen, Lock Screen widget, Launcher widget, Needs you. Read references/widgets.md
- x — Read and search X. Ask: X, Twitter, search X, new posts, check X. Read references/x.md
