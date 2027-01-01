# Give instructions

Saves lasting instructions for all projects, one project or channel, or only the coordinator, so you do not repeat them in every chat.

Status: A few taps — A few taps.

Devices: Mac, iPhone, iPad.

You need: Online server and write access; no separate fee, though longer instructions consume prompt context on the selected provider. About 1–3 minutes.

## Steps
- Global: **Settings** → **Instructions** → **All projects** → **Edit** → **Save** (or **All projects** → **Edit for all projects**).
- Project/channel: open its name/icon → **General** → **Instructions** → **This project** / **This channel** → **Edit** → **Save**.
- To target only the root: **This coordinator only** → **Save**.
- Reopen to confirm saved text, then test with a short instruction on a later turn.
- **Built-in instructions** → **Every chat** / **Coordinator** / **Tasks** is read-only where shown.

## Check that it worked
Saved text remains after leaving/reopening the page, and a later reply follows the instruction.

## If something goes wrong

- Can't read/save → check host connection/access and edit on a writable server; don't assume a copy in another folder applies.
- Save conflict in coordinator editor → compare and choose **Use the newer version** or **Keep mine and save** only deliberately.
- Text too large → shorten below the 262,144-byte encoded coordinator limit.
- No **This coordinator only** on a child task is intentional; use project instructions or give that task its prompt.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Instructions: unbound://settings/instructions
- Project: Project instructions: unbound://settings/project/instructions
- Project: This coordinator only: unbound://settings/project/coordinator

## Agent notes

Check first (read-only): Read the project/global `AGENTS.md` files and config read-only; session/thread read APIs show the coordinator entry. Don't edit during a check.

Who does what: Person writes/approves lasting rules; agent can inspect current instructions or draft text for approval.

Data and state: Global/project instructions are the respective `AGENTS.md` on the server; coordinator-only text is stored in OpenCode's `channel-coordinator` session entry. They are sent to the model as prompt context.

Not verified: Save-conflict and size-limit UI on a physical device; confirm on a disposable project.
