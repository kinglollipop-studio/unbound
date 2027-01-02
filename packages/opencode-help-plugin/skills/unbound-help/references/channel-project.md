# Start a chat

Creates a project or channel, a conversation with its own working folder on the server, and starts a chat in it.

Status: A few taps — A few taps after the server and provider work.

Devices: Mac, iPhone, iPad.

You need: Online server with write access; GitHub sign-in only if selecting repositories; about 1–3 minutes plus clone time. No separate charge for creating a folder.

## Steps
- Open the sidebar and tap + (accessibility **New channel or project**) → **New project** or **New channel** → enter **Project name** / **Channel name**; optionally choose **Icon**, **Add repository**, and **Instructions** for a fresh folder.
- To reuse an existing server folder, toggle **Use an existing folder** → **Folder** (enter an absolute path on the server, or **Use the open conversation’s folder**), then **Create**.
- Send a prompt in the new conversation.
- Confirm sidebar placement and use [conversation name] → **Advanced** → **Copy folder path** or **Files** to locate it.
- Right-click for **Rename**, **Name and icon**, **Move to Channels** / **Move to Projects**, or **Archive**; **Archived** at the bottom of the sidebar → **Restore** brings an archived chat back.
- **Delete conversation** is permanent for the conversation/tasks, not the files/repository.

## Check that it worked
The new row appears under the chosen group and a message gets a reply; **Copy folder path** shows the intended server folder.

## If something goes wrong

- **Create** disabled → add a nonblank name and an absolute path if reusing a folder.
- Folder rejected → use a folder the paired host account can open (not a path on your phone/Mac locally), or turn off **Use an existing folder**.
- No **Instructions** box when reusing a folder is intentional; update shared instructions later.
- Can't find chat → check **Archived**; deleting is not archive.

## Links

This feature has no dedicated page link. Use the exact path in the steps above.

## Agent notes

Check first (read-only): List sessions/projects via session APIs; inspect the project directory from the server shell read-only (`pwd`, ls). Don't create/rename/delete from a check.

Who does what: Person creates/chooses the folder and confirms delete; agent can inspect/read or suggest a project layout.

Data and state: Conversations and files live on the paired server in the project folder. A reused folder shares its files/instructions with other conversations in that folder; sidebar grouping doesn't isolate access.

Not verified: Physical-device create/reuse/delete flows; confirm on Mac and iPhone against a disposable server folder.
