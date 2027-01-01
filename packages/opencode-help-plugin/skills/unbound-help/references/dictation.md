# Dictate a message

Turns speech into an editable draft that you can review and send yourself, using Apple dictation, a server model or a cloud provider.

Status: A few taps, Needs an account, Needs a server — A few taps for Apple dictation (after microphone permission/language assets); Needs a server for private transcription; Needs an account for cloud.

Devices: Mac, iPhone, iPad.

You need: Paired online workspace to change settings; microphone permission; supported Apple language/assets. Apple on-device: free, nothing to set up. Private transcription: server admin configures Cohere Transcribe 2 in OpenCode's base/global configuration (not per project); compute/hosting is yours. Cloud: OpenAI API key and a selected transcription model; OpenAI bills the API account. About 1–3 minutes for Apple, ~5 after the private endpoint exists, ~3–10 with a cloud key.

## Steps
- Tap the house → **Dictation**.
- Under **On this iPhone** / **On this iPad** / **On this Mac**, choose **Apple**; or select a configured model under **Your server**.
- Under **Cloud**, choose **OpenAI** (the row says **Needs an API key** when missing) → **Use an API key** → **API key** → **Save API key**, then pick the available transcription model.
- **Add another model** opens Connections.
- Tap **Try it**, speak, tap **Stop**, and see text without sending.
- In chat, tap the mic (**Start dictation**), speak, and tap again to finish; **Send** while recording finishes first and withholds sending if recovery is incomplete.
- Drafts support up to 30 minutes; interrupted/failed transcription can leave audio for **Try again**.

## Check that it worked
**Try it** produces the known words without sending, and a chat dictation becomes an editable draft that sends when you choose.

## If something goes wrong

- Mic/speech permission denied → allow in device settings.
- Apple language assets missing → get online and tap **Try it**, or pick another supported language/model.
- Model unavailable/loading or mic busy → reconnect/check provider, end an active Live voice call if it holds the mic, select the model explicitly, then **Try again**.
- Apple is not an automatic fallback when a server/cloud model fails.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Dictation: unbound://settings/dictation

## Agent notes

Check first (read-only): Server transcription model can be checked in `/api/config`/model catalog; dictation choice and microphone permission are app-local (not in the server API). A harmless transcription test requires audio; ask the person.

Who does what: Person grants microphone/speech permission, chooses Apple/server/cloud, and enters any API key; agent can inspect server model config and explain choices.

Data and state: Apple audio stays on device (language assets may download). Private/cloud audio goes through OpenCode transcription to the selected processor; OpenAI/private host handles it accordingly. Protected retry recordings are local temporarily.

Not verified: Long/locked-screen Apple on-device dictation, physical microphone permission, and private Cohere setup on a fresh server; confirm with a known phrase on a real device and a 30-minute draft.
