# Read and send Messages

Lets agents read Messages from a signed-in Mac and, with approval, send a text from one of its conversations.

Status: Advanced — Needs a Mac and server; Advanced to set up

Devices: Agents are prompted from Mac/iPhone/iPad, but it requires a signed-in Mac in its owner's login session, macOS permissions, and a reachable OpenCode MCP host.

You need: Operator-provisioned `imsg` LaunchAgent/socket and separate read/send MCP entries with outgoing approval; on the Mac: **Settings** → **Permissions** → **This Mac** → **Allow Mac access**, **Messages**, and macOS permissions (**Full Disk Access** for the actual `imsg` process, control of Messages for send, **Contacts** if name lookup is needed). Those switches alone do not install the MCP worker. About 20–60 minutes operator setup, 2–5 minutes permissions. Apple/carrier plan and model costs may apply; no public per-message rate confirmed.

## Steps
- After operator setup, ask the agent for one known recent conversation and confirm the read.
- For a separately authorized send, use one test recipient and check the Messages receipt.
- For suggestions only, enable **Settings** → **Proactive** → **Suggestions for new texts** when shown.

## Check that it worked
A known conversation's contents appear correctly; an approved test send lands in Messages; suggestions never auto-send.

## If something goes wrong

- Missing history → allow the actual helper in System Settings → Privacy & Security → **Full Disk Access**, check the Mac login session/socket and Messages account.
- Send blocked → grant Messages automation and approve the tool action.
- Ambiguous send → verify in Messages; do not repeat it.
- Suggestions omit groups/short codes and depend on a usable Proactive model.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Permissions: unbound://settings/permissions
- Proactive: unbound://settings/proactive

## Agent notes

Check first (read-only): `GET /api/mcp` for the iMessage read/send servers; native read tool for a known conversation. Never send as a check. Mac permissions are readable only on the Mac (Settings app / helper), not the remote API.

Who does what: Person signs in to Messages on the Mac and grants macOS permissions; agent can read and request approval to send.

Data and state: Message bodies seen by tools go from the Mac to OpenCode; Proactive may send selected text to its model. The service Mac can differ from the hosted OpenCode server; the phone app cannot read its native Messages database.

Not verified: Live signed-in Mac read/SMS delivery and full setup on a fresh server; confirm with a test recipient and one read.
