# Set up dictation

Pairing connects Unbound to an existing OpenCode server. It does not copy transcription settings from another server or provision a provider. An iPhone and a Mac paired to the same server share that server’s dictation setup.

Dictation can run on the device with Apple’s on-device speech recognition, with nothing to set up. In **Settings → Dictation**, choose **Apple** for that option. The first use may download a language model from Apple. The rest of this guide sets up a transcription model on your OpenCode server instead.

In the server’s base (global) OpenCode configuration, not in a project folder, enable exactly one **Cohere Transcribe 2** transcription model with no variant. Use an approved transcription package, such as `@opencode/ai/providers/openai-compatible/transcriptions`, and set the provider’s base URL to a loopback address on the OpenCode host or a private Tailscale IP address reachable from that host. Keep any upstream provider key on the server, not in the URL, on paired devices or in a pairing link.

For example, if you already run an OpenAI-compatible Cohere Transcribe 2 endpoint on the Linux host, add this entry under `providers` in `~/.config/opencode/opencode.json` for the account running OpenCode. Change the address and `modelID` to match that service. This entry does not download or start a speech model.

```json
{
  "providers": {
    "local-speech": {
      "name": "Local speech recognition",
      "settings": { "baseURL": "http://127.0.0.1:8080/v1" },
      "models": {
        "cohere-transcribe-2": {
          "name": "Cohere Transcribe 2",
          "type": "transcription",
          "package": "@opencode/ai/providers/openai-compatible/transcriptions",
          "modelID": "MODEL-ID-FROM-YOUR-SPEECH-SERVER",
          "capabilities": { "input": ["audio"], "output": ["text"] }
        }
      }
    }
  }
}
```

Check the setup with the same short synthetic speech clip in two different project locations on that server: one on the paired iPhone and one on the paired Mac. Use the microphone in each chat and confirm the words appear in the draft without sending. On a fresh server with a working chat provider but no transcription model, typed chat still works and the microphone reports that Cohere Transcribe 2 isn’t available on that OpenCode server. Dictation is optional.
