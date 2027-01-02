# Use ChatGPT

Signs OpenCode in with your ChatGPT account so eligible models can use your ChatGPT or Codex plan allowance.

Status: Needs an account — Needs an account.

Devices: Mac first-run, or any paired Mac/iPhone/iPad when the server offers the method.

You need: Browser, eligible ChatGPT account/workspace, and an OpenCode host with OpenAI integration. Official pricing checked 2026-12-31: Free $0, Go $8/mo, Plus $20/mo, Pro from $100/mo; plan/workspace eligibility for third-party/CLI sign-in varies and Free/Go have limited Codex offerings. OpenAI bills the plan and any enabled extra usage; API-key billing is separate. About 1–5 minutes.

## Steps
- In the tutorial: **Choose your AI** → **OpenAI**, sign in with ChatGPT in the browser, and choose **OpenAI** again when it says **Ready**. On a Mac where you left the tutorial with **Later**: **ChatGPT** → **Sign in**, then **Continue**.
- Later or from a paired server: **Settings** → **Connections** → **Sign in to a model provider** (or **Settings** → **Setup checklist** → **AI provider** → **Connect an AI provider**), find **OpenAI** under **Model providers**, and follow the browser or device-code prompt.
- If offered for a headless server, choose **Sign in with a device code** → **Copy** → **Open sign-in**, finish in the browser, then return to the app; some flows use **Finish sign-in**. Return to **Setup checklist** and check the **AI provider** row.

## Check that it worked
The account shows **Signed in** / **Ready to use** or **Connected**, the **Setup checklist** provider row shows **OpenAI** and **Connected**, and a real prompt sent with a listed ChatGPT/OpenAI model returns a reply.

## If something goes wrong

- **Waiting** → finish in the same browser/approved workspace.
- Failed/expired → **Try again** or restart sign-in.
- Host browser callback fails → use **Sign in with a device code** when offered.
- Account saves but models are missing → check live plan/workspace eligibility and choose a listed model; don't assume every plan exposes the same models.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Models: unbound://settings/connections/models
- Connections: unbound://settings/connections

## Agent notes

Check first (read-only): For the project, read `GET /api/provider` and `GET /api/integration` with `location[directory]` set on both to the project’s absolute path. Verify that each response’s `location.directory` matches before looking for a ready OpenAI entry. Never read out tokens.

Who does what: Person completes the browser sign-in/workspace approval; agent can inspect connection status and suggest a model.

Data and state: OpenCode stores the credential on the OpenCode host. Your prompts/context go to OpenAI for inference.

Not verified: Which exact plans/workspaces are accepted by the live OpenCode/OpenAI sign-in on 2026-12-31, and real clean-account sign-in. Confirm by authenticating a Free/Go/Plus/Pro account as applicable and getting a model reply; record which succeeds.
