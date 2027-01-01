# Search recorded conversations

Searches transcripts and recaps in your own Recap account without silently importing anyone else’s recordings.

Status: Needs an account — Needs an account.

Devices: Mac, iPhone, iPad.

You need: A Recap service/account containing recordings and a compatible OpenCode server; about 2–5 minutes. Recap's own plan terms apply; public price not verified. Each person must use their own account; a shared OpenCode pair is not a per-person isolation boundary.

## Steps
- **Settings** → **Connections** → **Add a connection or skill** → search Recap → **Recap**. The Recap settings link takes you directly to setup if no connection is configured.
- Enter the address of your own Recap server, starting with https://. Use the address your Recap administrator gave you, not the example shown in the field. Choose **Connect**, then follow your own Recap sign-in when offered.
- Verify by asking for an allowed known recording, then check that a second isolated server/account cannot see the first's recordings.

## Check that it worked
A known recording/transcript returns for the signed-in account; another account/server does not see it.

## If something goes wrong

- Couldn’t check the connection → retry from Connections; you don’t need to open the link again.
- Missing results → confirm the recording exists in Recap and the account has rights.
- Repeated auth → retry **Sign in** and verify callback.
- Shared OpenCode pair that must be separate → use separate private servers/accounts.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Recap: unbound://settings/connections/recap
- Connections: unbound://settings/connections

## Agent notes

Check first (read-only): Read `GET /api/mcp`, `GET /api/mcp/resource` and `GET /api/integration` with `location[directory]` set on each to the project’s absolute path. Verify each response’s `location.directory` before checking Recap. A failed or mismatched read is not proof that Recap is absent. If unconfigured, link to its setup form and ask for the person’s own server address.

Who does what: Person signs in/authorizes their own Recap account; agent can search that account.

Data and state: Recap search results reach the selected server and agent, and can be sent to the model; use your own account/server if conversations are private.

Not verified: Provider enrollment, multi-account isolation, and exact Recap plan price; confirm with two isolated accounts/servers.
