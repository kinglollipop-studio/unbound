# Talk live

Starts a two-way spoken call in a chat using a supported OpenAI live model and your own OpenAI API key.

Status: Needs an account, Advanced — Needs an account and a server; Advanced to set up.

Devices: Mac, iPhone, iPad (with microphone/audio). Watch calls are separate (`watch`).

You need: An OpenCode experimental voice/GPT Live model with `openai-live`/WebRTC support in the current chat's directory, your own OpenAI API key that can use a GPT Live model, microphone permission, and network. OpenAI receives call audio and bills the connected API account separately from any ChatGPT/Claude subscription; app warning: “OpenAI processes what you say and charges your API account.” The text work request also uses the chat model. About 3–10 minutes after API credentials.

## Steps
- Connect OpenAI: **Settings** → **Connections** → **Models** (or **Sign in to a model provider**) → **OpenAI** → **Use an API key** → **Save API key**.
- Open the chat, leave the composer empty, and tap the waveform **Live voice**.
- If not configured, the app says: “Live voice needs a GPT Live model. Connect OpenAI with an API key that can use it, then try again.” During the call use **Mute** / **Unmute** and **End live voice**.
- In another chat, **Move here** explicitly changes where later requests go; browsing alone does not.
- Optional preferences: **Settings** → **Voice** → **Live calls** → **Voice** → **Choose a voice**, **Talking speed** (Slower/Normal/Faster), **Reply timing** (Patient/Normal/Quick), **Style**, **Call feedback**; they affect the next call.

## Check that it worked
You hear a spoken reply and a harmless request (for example “What is in the current project's README first line?”) appears in the original chat; captions, if supported, appear under **Voice call captions** after hangup.

## If something goes wrong

- No eligible model → confirm the OpenAI API key/credit and a supported GPT Live model in the current directory, check **Connections**, then **Try again**.
- Mic denied/another recording → grant access, stop the other recording/call, retry.
- Interrupted/backgrounded without Live Activity → reconnect and deliberately start a new call; it is not silently restarted.
- If the waveform is missing, the build has live calls hidden (base portable build hides Voice settings) or the server doesn't offer the model; check the exact public build.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Voice: unbound://settings/voice
- Connections: Models: unbound://settings/connections/models

## Agent notes

Check first (read-only): `GET /api/info`/model catalog and `/api/config` for an `openai-live`/WebRTC-capable model in the directory; `GET /api/provider` for OpenAI; `GET /api/plugin` not relevant. App-local Voice visibility/mic cannot be verified remotely. Don't initiate a paid call as a check.

Who does what: Person adds the OpenAI API key/credit, grants microphone permission, and starts/ends the call; agent can inspect model availability.

Data and state: OpenAI receives call audio; the app discards call audio. Local captions may be saved in the project under `History/Voice` if project writes are allowed. A separate text model also receives the resulting work request/context.

Not verified: A real microphone/audio call on a signed Mac/iPhone; exact public-release availability. The current Mac build includes the WebRTC framework, notices and code; a portable build may hide voice surfaces. Confirm on the exact signed public build with a real OpenAI API key.
