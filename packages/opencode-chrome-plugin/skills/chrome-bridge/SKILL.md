---
name: chrome-bridge
description: Operate allowed or owner-shared Google Chrome tabs on paired Macs via Unbound's native OpenCode client-MCP bridge.
---

# Unbound Chrome Bridge (Native Client-MCP)

Each Mac running the desktop Unbound app with **Chrome Bridge** enabled attaches directly to OpenCode over `/api/experimental/client-mcp` under its own namespace (for example `chrome_mac_studio` or `chrome_macbook_pro`).

- In direct tool mode (when Code Mode `execute` is disabled), Stock OpenCode `2.6.6` exposes the 8 tools directly as `<namespace>_<op>` (e.g. `chrome_mac_studio_open`, `chrome_mac_studio_observe`) with zero extra config.
- In Code Mode, tools appear as `tools.<namespace>.<op>(args)` (e.g. `const res = await tools.chrome_mac_studio.observe({ handle })`). OpenCode `2.6.6` automatically unwraps and parses JSON text responses into `{ type: "response", id, ok: true, result: { ... } }` and throws on `isError: true`.

## Available Operations
- `status`: Check whether the Mac's Chrome extension is connected and how many handoffs are pending.
- `open({ url })`: Open a background tab on a site the owner allowed in **Unbound for Chrome**.
- `observe({ handle })`: Read sanitized visible text and up to 32 safe interactive controls (`link`, `button`, empty `textbox`). Returns a **single-use 30-second `observation` token**.
- `click({ handle, origin, observation, ref })`: Click a non-textbox control using the latest single-use `observation`.
- `fill({ handle, origin, observation, ref, text })`: Fill an empty textbox (`<= 2000` chars, non-sensitive text only, does not submit forms) using the latest single-use `observation`.
- `handoff({ handle })`: Pause the tab so the owner can take over in Chrome (sign-in, 2FA, checkout, uploads, review).
- `release({ handle })`: Stop sharing/unlink the tab while leaving it open in Chrome.
- `close({ handle, origin })`: Close a tab opened by Unbound (owner-shared tabs cannot be closed).

## Mandatory Safety Loop
1. **Single-use observations:** Always call `observe` immediately before every `click` or `fill`, and call `observe` again after any navigation or DOM update.
2. **Respect `permission_required`:** Ask the owner to open **Unbound for Chrome** on that site and click **Allow this site** (or **Share this tab** for one existing tab).
3. **Respect `owner_active` / `status: "paused"`:** Stop immediately. Tell the owner they have control and to click **Return to Unbound** in the extension popup, then switch away from that tab so work can resume.
4. **Sensitive pages (`unsupported`):** Passwords, 2FA/OTP codes, payment/checkout, uploads, and delete actions stay with the owner. Call `handoff({ handle })` and wait.
5. **Never ask for share codes in chat:** To share an existing open tab, direct the owner to **Computer → Google Chrome on this Mac → Share Chrome Tab…** in Unbound. The 16-character popup code is redeemed out-of-band directly against their Mac.
