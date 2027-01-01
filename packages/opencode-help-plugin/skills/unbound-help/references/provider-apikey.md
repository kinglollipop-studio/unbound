# Add an API key

Adds a model provider by saving its API key on the server, then shows that provider’s models in chat.

Status: Needs an account — Needs an account.

Devices: Mac, iPhone, iPad.

You need: A valid provider API key, access to the intended models, network/service access from the OpenCode host, and the provider's billing account. The API provider bills model usage at its published rates; OpenAI API billing is separate from ChatGPT and Anthropic Console from Claude Code plan usage. No universal per-token price is quoted here. About 1–4 minutes with a key.

## Steps
- **Settings** → **Connections** → **Add a connection or skill** → **Models** (or from **Setup checklist** → **Connect an AI provider**) → search in **Model providers** (for example **Anthropic** or **OpenAI**) → **Use an API key** → **API key** → **Save API key**.
- If shown, use **Check key**.
- Then choose a model from that provider in the chat model picker or project/default model settings, and send a short prompt.

## Check that it worked
**API key saved** is not proof; the key check passes (if available), the **Setup checklist** provider row shows the provider name and **Connected**, and a real prompt with an enabled provider model returns a reply.

## If something goes wrong

- **API key not accepted** → choose **Use another API key**, verify the key, scope, and billing account.
- **Account saved · Models unavailable** → check workspace model enablement or pick an actually available model.
- **OpenCode’s provider directory is unavailable** → reconnect the server, **Retry checking providers**, and verify network.
- Never paste a key into chat.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Models: unbound://settings/connections/models

## Agent notes

Check first (read-only): Read `GET /api/provider` and `GET /api/integration` with `location[directory]` set on both to the project’s absolute path. Verify each response’s `location.directory` matches before using provider names or status. Never echo keys from `/api/config`.

Who does what: Person obtains the key and enters it in the app or provider flow; agent can inspect status and help choose a model.

Data and state: The key is stored by OpenCode on the server/host. Prompts/context go to that provider for inference.

Not verified: Exact provider-specific key screens and live validation for each provider; confirm with one real key on the chosen host.
