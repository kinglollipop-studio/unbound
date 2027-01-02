# Use Graphban with Unbound

Graphban is a task board and memory for agents that you run on your own computer or server. The Graphban connection lets OpenCode read and update the board through Graphban's MCP endpoint at `/api/mcp`. Unbound does not include a Graphban address or any Graphban code.

## Add Graphban in Unbound

1. Open **Settings** → **Connections** and search for **Graphban**.
2. Enter the address of your own Graphban server, such as `http://localhost:8000` or `https://graphban.example.com:8443`. A base address is completed with `/api/mcp`. OpenCode runs on the computer or server you connect to, so `localhost` means the machine running OpenCode, not the phone or Mac showing Unbound.
3. Connect with either:

   - **An API key.** In Graphban, open **Settings** → **API Keys**, create a key for your project, and paste it into **API key (optional)**. A key works with `http://` and `https://` addresses. OpenCode saves the key on its host.
   - **Browser sign-in.** Leave the key empty and choose **Connect**. This needs an `https://` address. OpenCode opens Graphban's approval page, where you pick one project and read-only or read-and-write access. If the browser lands on a `127.0.0.1` address that cannot answer on your device, copy that address and paste it into the sign-in sheet.

   If Graphban uses its own certificate authority, install `graphban-box-ca.crt` (Graphban **Settings** → **This box** → **HTTPS**) on the machine running OpenCode, and on the device whose browser opens the approval page. For a Node-based client, point `NODE_EXTRA_CA_CERTS` at the file; OpenCode may need it in its service environment.

4. Unbound checks the connection before closing the form. A refused key, an unreachable server or a wrong address is named in the form and the unfinished connection is removed. You can correct the value and try again.

A read-only key offers about half as many tools on the board. Ordinary OpenCode loads MCP tools on demand through Code Mode, so the whole Graphban manifest does not enter every prompt: a connected Graphban server adds roughly 100 tokens to an agent's start. Keeping OpenCode's default Code Mode for the server is the lightest good setup; turning it off puts every tool schema into each request.

## Remove Graphban

Remove the connection in **Connections** or its details page. Unbound removes the OpenCode configuration and any stored sign-in for that server. A key you pasted is stored only in that OpenCode configuration. In Graphban, you can also end a signed-in client under **Settings** → **API Keys** → **Connected clients**.

## Guide for agents

Save this as a skill (for example `~/.config/opencode/skills/graphban/SKILL.md` for the account running OpenCode) or paste it into the project's instructions when the project uses a Graphban board.

```markdown
---
name: graphban-board
description: Use the connected Graphban board to take, update and finish tasks tracked there. Do not duplicate work that already lives in Unbound's own plans.
---

# Working with the Graphban board

Use the `graphban` tools when the user asks about the board or when this project's tasks are tracked in Graphban.

- **Look before creating.** Call `get_context`, then `search_items` or `get_backlog`. Read `get_item_details` before working an item. Do not create a task for work that already exists in Unbound's own plans, chats or task list, and do not mirror every plan into Graphban; keep Graphban for the work the user tracks there.
- **Take a task.** Claim one ready item with `claim_next` (or the item the user named) so two agents do not take the same task. Call `heartbeat` while you hold it if the work takes longer than a few minutes.
- **Update it.** Keep the item's status accurate: `in_progress` while working, `blocked` with a blocker when waiting on something, and add a short note or evidence for decisions and checks. Put acceptance as a list under `## Acceptance`. Do not silently change the scope of a task.
- **Finish it.** Move finished work to `review` with `update_item`, including a branch or pull-request link as evidence so a reviewer has something to read. Graphban normally needs an independent reviewer to `sign_off` to `done`; only mark `done` directly when the board rules allow it or the user asks you to close it. If you cannot continue, `release_item` with a reason instead of leaving the lease to expire.
- **Report back.** Tell the user what changed on the board: the item id, its new status, and anything waiting on them.
```
