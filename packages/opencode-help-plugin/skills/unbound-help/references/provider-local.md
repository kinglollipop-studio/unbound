# Run a model here

Lets OpenCode use a model runtime you run yourself, such as Ollama, LM Studio or vLLM, instead of a hosted provider.

Status: Advanced — Advanced; not bundled.

Devices: Mac, iPhone, iPad can all use the same server model catalog; the runtime must run on or be reachable from the **OpenCode host**.

You need: Installed runtime, downloaded/loaded chat model, enough RAM/storage, working API endpoint, and network access from the OpenCode host. No per-token subscription for inference on your hardware; you pay hardware/electricity/hosting. About 5–20+ minutes plus model download.

## Steps
- Outside Unbound, install/start the runtime and load a chat-capable model.
- OpenCode V2 can probe default localhost endpoints for Ollama, LM Studio, and vLLM; a custom remote endpoint is configured in OpenCode on the server.
- In the app, open **Settings** → **Server** → **Advanced** → **Models & agents** → **Model providers** for the native config surface.
- Then pick the model under **Settings** → **Models & agents** → **Default coordinator** → **Model** or the chat's **Choose a model**; discovery may label it **Runs on your own computer** or **Available on this server**.
- Send a short prompt.

## Check that it worked
The model appears in the app's list and a short prompt returns a response with that model selected.

## If something goes wrong

- Model missing → ensure the endpoint is reachable from the OpenCode host (not the phone's localhost), runtime is running, and a completion-capable model is loaded; correct API URL/model ID; if needed **Settings** → **Server** → **Reload server settings** (server-wide; wait for safe moment).
- If the runtime is on another machine, use its reachable address and open the port only on your private network.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Models & agents: unbound://settings/models
- Connections: Models: unbound://settings/connections/models
- Advanced: unbound://settings/advanced

## Agent notes

Check first (read-only): `GET /api/provider` may list local entries; `GET /api/info` and model catalogs confirm availability. A harmless completion request through the selected model confirms real use.

Who does what: Person installs/loads the runtime and configures server/endpoint if needed; agent can inspect config/model catalog and verify a reply, but needs shell/admin permission for server changes.

Data and state: Requests go only to your runtime/hardware (and the endpoint you configure); OpenCode and chats remain on the host.

Not verified: Accountless local-model onboarding through the welcome screen (the welcome gate appears to require an account-ready provider), and an oMLX/custom-endpoint walkthrough. Confirm in an isolated fresh Mac profile with Ollama/LM Studio and with a custom endpoint before advertising it as the only first-run route.
