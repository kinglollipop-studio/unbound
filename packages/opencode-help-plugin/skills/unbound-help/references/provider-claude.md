# Use Claude

Uses Claude Code on the server as Claude Agent so eligible Claude plans can be used from Unbound.

Status: Needs an account — Needs an account and Claude Code 2.1.248+ on the machine running OpenCode.

Devices: Mac first-run; Mac/iPhone/iPad can use an existing server's supported connection.

You need: Internet/browser, eligible Claude Code login, Claude Code installed/updated on the OpenCode host. Official Claude pricing checked 2026-12-31: Pro $20/mo ($200 billed yearly), Max $100/mo, Ultra $200/mo; Claude Code is included on paid plans; a free account does not include it. Team/Enterprise eligibility varies. Anthropic bills the plan or metered Console account depending on authentication; an existing `ANTHROPIC_API_KEY` can make Claude Code use API billing instead of plan usage. About 2–8 minutes, or 1–4 minutes if Claude Code is already installed.

## Steps
- In the tutorial: **Choose your AI** → **Claude Agent** → **Use Claude Code sign-in**, and choose **Claude Agent** again when it says **Ready**. Claude Code must already be on the computer that does the work.
- On a Mac where you left the tutorial with **Later**: **Claude** → **Sign in**. If Claude Code is missing, that row offers **Install and sign in**; if it is old, **Update and sign in**.
- Follow the browser and wait for **Signed in** / **Ready to use** → **Continue**.
- Later, from **Settings** → **Connections** → **Sign in to a model provider** → **Claude Agent** (also reachable from **Setup checklist** → **Connect an AI provider**), choose **Use Claude Code sign-in** (or **Replace Claude Code sign-in** when offered; this replaces the host login, not just this device's choice).
- In the **Sign in to Claude Code** terminal sheet, choose **Open sign-in in browser** (or click the terminal link), approve in Claude, copy the code, close the browser sheet to return to the terminal sheet, paste the code at the prompt, and press Return.
- Unbound closes the terminal sheet and returns to the **Claude Agent** screen; wait for **Connected**. If **Claude Code signed in** appears without **Connected**, or **Check sign-in again** appears, choose **Check sign-in again**.
- Return to **Setup checklist** and check the **AI provider** row. Send a test with a Claude Agent model.

## Check that it worked
Claude Agent shows **Connected** (or the welcome row is ready) and a real Claude model reply appears.

## If something goes wrong

- Missing/old Claude Code on a remote server → install/update on that host (or `sudo unbound-server claude` on your Linux server), not on the iPhone.
- Linux server → setup doesn't install Claude Code; run `sudo unbound-server claude` on it once.
- Local installer fails → check internet, **Try again**, or **Open Anthropic’s download page**.
- Browser canceled/terminal timed out → retry after checking whether the host actually signed in.
- Host uses specific Claude profiles/shared accounts → use Claude Code's host sign-in with the intended account, then **Check sign-in again**; don't replace someone else's login.
- A free Claude account does not include Claude Code; other providers do not need Claude Code.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Models: unbound://settings/connections/models

## Agent notes

Check first (read-only): `GET /api/provider` / `/api/integration` for Claude Agent readiness; if Claude Code is on the OpenCode host, check its installed version read-only (must be ≥ 2.1.248) and model catalog. Don't read or print credential files.

Who does what: Person approves in the browser and pastes the terminal code; agent/operator can run the host installer/update if permitted and verify version/status.

Data and state: Authentication lives in the host's Claude Code account/profile; inference goes to Anthropic.

Not verified: Live sign-in on each Claude plan and the `Install and sign in` / `Update and sign in` actions on a clean Mac/remote server. Confirm with a real paid-plan account and a Claude Agent reply.
