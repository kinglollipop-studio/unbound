# Find smaller settings

Covers smaller everyday controls: appearance, code display, chat context, file changes, activity, and sidebar actions.

Status: Works right after install, A few taps — Works after install No separate fee.

Devices: Mac, iPhone, iPad.

You need: Online server (for project/server views) and the app; no account beyond your existing provider/model. About 1–2 minutes per setting.

## Steps
- **Settings** → **Appearance** — **Color mode** (**System** / **Light** / **Dark**); app theme picker (public build currently exposing the Unbound/Classic theme choices; a custom theme is exposed in current builds, colors only); **Code** section: **Code size**, **Font**, **Wrap long lines**, **Show + and − in changes**, with preview.
- Chat text follows the device's text size.
- **Settings** → **General** — default start tab / open behavior and device preferences where shown.
- **Project settings** → **Goal** — see `goal`.
- **Project settings** → **Chat context** — how full the chat context is, compaction, token usage. Value: know when a long chat may compact/lose detail; start a new chat when it is full.
- **Project settings** → **File changes** — diff/patch of files changed in the conversation. Value: review what the agent changed before keeping it.
- **Project settings** → **Conversation activity** — tools, steps, reasoning, conversation updates. Value: see what an agent did without reading every raw line.
- **Project settings** → **This coordinator only** — extra instructions only for the root coordinator (see `instructions`).
- Sidebar and project actions — **Pin**, **Name and icon**, **Rename**, **Move to Channels** / **Move to Projects**, **Archive**, **Archived** → **Restore**, **Delete conversation**.
- Archive keeps the chat; delete is permanent for the conversation/tasks, not files.

## Check that it worked
The chosen appearance/controls persist after relaunch; context/activity/diff pages show the current conversation's data.

## If something goes wrong

- Setting not visible in a portable/public build (for example Voice/theme options are hidden) → check the exact build/visibility; older remote servers may lack a project tab.
- Chat context huge → start a new chat or let compaction run; file changes empty → confirm the agent actually edited files in this project.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Appearance: unbound://settings/appearance
- General: unbound://settings/general
- Project: Chat context: unbound://settings/project/context
- Project: File changes: unbound://settings/project/changes
- Project: Conversation activity: unbound://settings/project/activity
- Project: This coordinator only: unbound://settings/project/coordinator

## Agent notes

Check first (read-only): Theme/appearance is app-local. Project context/activity/diffs can be read from session APIs/native tools; agent can summarize but shouldn't mutate settings unasked.

Who does what: Person chooses look/archive/delete; agent can read context/diffs/activity and point out risks.

Data and state: Appearance/device preferences are local to the device; project/chat context/activity/diffs come from the server and may include file contents.

Not verified: Public custom-theme exposure and exact hidden settings on the public build; confirm on the final signed build.
