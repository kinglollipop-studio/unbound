# Work with GitHub

Signs the server in to GitHub so projects can clone repositories, push branches and open pull requests.

Status: Needs an account — Needs an account and server capability (the `gh` command on the OpenCode host).

Devices: Mac, iPhone, iPad.

You need: GitHub account, repository/organization access (SSO if required), and `gh` installed on the OpenCode host. About 2–5 minutes plus clone/push time. GitHub bills any paid plan/usage; GitHub Free is $0.

## Steps
- **Settings** → **Connections** → **Apps** → **GitHub** → **Sign in**; the **Sign in to GitHub** sheet offers **Copy code and open GitHub**.
- Enter the device code on GitHub, approve, and return to the waiting screen (it continues itself).
- To use a repo: open the project/channel name or icon → **Files & repositories** → **Repositories** → **Add repository**; **Add repositories** offers **Search repositories** or paste a GitHub link, then **Add** / **Add** (for several).

## Check that it worked
GitHub shows **Connected** with your account; the repo copy completes and you can read a file in it; a branch/PR action works when you ask.

## If something goes wrong

- Missing `gh` → install it on the server, not the phone.
- Expired/rejected code → **Get a new code** and authorize the correct account.
- Repo absent/clone delayed → check org/SSO/repo rights, **Try again** in the picker or **Copy again** in the copy view.
- **Sign out** breaks access for every project on that server; existing clones stay.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: GitHub: unbound://settings/connections/github
- Project: Repositories: unbound://settings/project/repositories

## Agent notes

Check first (read-only): Read-only server command `gh auth status`/`gh api user` (if permitted) or inspect repo status; `GET /api/mcp` may show GitHub access if configured as MCP. Never print tokens.

Who does what: Person authorizes GitHub and chooses repositories; agent can clone/read/push within granted permissions.

Data and state: `gh` authentication stays on the server (not in each repo). Repo code goes to/from GitHub; the selected model can read cloned files when asked.

Not verified: Live device-code sign-in and a private org/SSO repo on the public server; confirm with a harmless test repo.
