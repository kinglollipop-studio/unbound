# Save to Google Drive

Lets agents find and save files in your Google Drive, and optionally sends finished work to each project’s Drive folder.

Status: Needs an account, Advanced — Needs an account and a server; Advanced to set up for first setup (about 10–25 minutes).

Devices: Mac, iPhone, iPad (server extension does the work).

You need: OpenCode with the **Unbound Drive** server extension, your Google account, and your own Google OAuth Desktop app client. Google bills optional storage/Workspace; Google accounts include up to 15 GB storage, Google One plans are paid. The app describes creating the OAuth client as free.

## Steps
- Find **Google Drive** under **Settings** → **Connections** → **Apps**, or search via **Add a connection or skill**.
- In its native page: **1. Make your own key** → **Open Google** (or **I have the file**); in Google choose Desktop app → **Create** and download the client file.
- **2. Add the file** → **Choose file** (or **Paste it instead** → **Client ID** / **Client secret** → **Add**).
- **3. Sign in** → **Sign in with Google**, authorize your account.
- Then use **Main folder** and optionally **Save finished work**.
- For a project override: open its settings → **Files & repositories** → **Google Drive folder**; open a folder then **Use “[folder]”**, or **New folder** → **Make**.

## Check that it worked
The Drive connection shows **Connected**; a harmless finished file lands in the intended Drive folder; check **Waiting to be sent** if an upload is queued.

## If something goes wrong

- Missing native row/controls → verify the Drive extension is installed/active (the Composio Drive tile does not enable auto-save).
- Wrong OAuth file/account → **Use a different key** or **Disconnect**, then sign in again.
- Uncertain upload → check Drive before retrying; a held upload may already exist and is not sent again automatically.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Google Drive: unbound://settings/connections/google-drive
- Project: Repositories: unbound://settings/project/repositories

## Agent notes

Check first (read-only): `GET /api/mcp`/`/api/plugin` for the Drive extension; native plugin read status if exposed; a harmless folder listing. Don't upload/delete as a check.

Who does what: Person creates/loads the OAuth client in Google and signs in; agent can inspect/save files within granted access.

Data and state: File transfers go directly between the OpenCode host and Google, not through the model. Independently asking an agent to read file contents can expose them to the model. OAuth material stays on the server; the UI says Can see: **Your whole Drive**. **Disconnect** leaves existing files in Drive.

Not verified: Live OAuth Desktop-client creation and upload on a fresh server; confirm with a disposable file and inspect Drive.
