import { readFile } from "node:fs/promises"
import { fileURLToPath } from "node:url"

export const SKILL_ID = "unbound-help"
export const SKILL_PATH = fileURLToPath(new URL("./skills/unbound-help/SKILL.md", import.meta.url))
export const SKILL_DESCRIPTION =
  "Use only for Unbound itself — the chat app this conversation runs in — never for the user's own app, code, site, " +
  "editor, local dev server, repo, VPS, host or project. Answer questions about installing, setting up, pairing, " +
  "updating, or using Unbound — the chat app this conversation runs in — and its own screens, settings and features " +
  "(iPhone, iPad, Mac, server, AI providers, connections, dictation, live voice, artifacts, sharing, schedules, " +
  "notifications, widgets, Watch). Use when the user asks about this app itself, about doing something here or in " +
  "this app (in Unbound, not in their own project), or about getting it on another device, including questions like " +
  "how do I get this on my phone or how do I talk to you. That applies only to Unbound itself: if this app, here or " +
  "the server means software the user names or runs themselves (their own VPS, host, cloud, repo, codebase or " +
  "project), it is not Unbound. Never use this skill to update, deploy, host, run or debug an app or server on the " +
  "user's own VPS, host or machine (updating this app and the server on my VPS, deploying this app to my server), " +
  "or to get an app they are building running on a phone. Never use it for the user's own software: if they name " +
  "another app, code, site, editor, local server, repo, VPS or project (my Node app, this Node app running on my " +
  "phone, my React app, my Python or Django app, my SwiftUI editor, my local dev server, my repo, my VPS, this app " +
  "on my VPS), or ask to add LLM/OpenAI, ChatGPT, Google Drive, dictation, voice, notifications, widget or sharing " +
  "features to their own app, or how to talk to an LLM or use an OpenAI key from their code or app, it is their own " +
  "work — even if the wording mentions iPhone, phone, pairing, dictation, voice, notifications, widgets, GitHub, " +
  "Google Drive, sharing, settings, updates or schedules, do not use this skill. Do not use it for implementing " +
  "similar features in their project, notifications for their own CI, or ordinary coding, research, cron jobs or " +
  "schedules in their repo."

export default {
  id: "unbound.help",
  async setup(ctx) {
    const source = await readFile(SKILL_PATH, "utf8")
    const body = source.replace(/^---\n[\s\S]*?\n---\n/, "").trimStart()
    await ctx.skill.transform((editor) => {
      if (!editor.get(SKILL_ID)) {
        editor.add({
          id: SKILL_ID,
          name: "unbound-help",
          description: SKILL_DESCRIPTION,
          autoinvoke: true,
          path: SKILL_PATH,
          content: body,
        })
      }
    })
  },
}