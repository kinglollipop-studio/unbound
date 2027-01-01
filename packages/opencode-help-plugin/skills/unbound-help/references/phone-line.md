# Call by phone

Lets an allowlisted mobile phone call a private Twilio number and talk to one fixed OpenCode conversation. It is separate from in-app live voice.

Status: Advanced — Advanced; operator setup only, not in-app Connections or generally enabled.

Devices: Any telephone handset that can dial; setup is server/operator side.

You need: Private plugin/bridge deployment, Twilio Voice number/account + signed webhook, OpenAI Realtime API, dedicated HTTPS ingress (for example a Cloudflare Tunnel hostname), and private enrollment of caller/PIN. Estimate hours to provision. Twilio bills the number/usage and OpenAI bills Realtime API usage; exact rates not verified. No live install or public availability verified; an offline fixture exists.

## Steps

### operator

- Follow the phone plugin's split-deployment guide; don't use the old prototype.
- Configure Twilio webhook/allowlist, OpenAI Realtime credential, ingress, and the existing conversation.
- Then dial the allowed number, enter the private keypad PIN only if prompted, listen for the greeting, ask a benign distinctive question, and confirm it appears both on the call and in the configured chat.

## Check that it worked
The allowlisted caller reaches the configured chat; unrecognized numbers are denied; wrong PIN locks after attempts.

## If something goes wrong

- Unrecognized number denied → add the caller privately; no greeting/audio → operator checks the WebSocket/private bridge, budget, and provider state; missing carrier verification → operator checks ingress/PIN policy.
- Ownership input cards stay in the app; SMS is not supported by this pilot; audio is not saved by the transport.

## Links

This feature has no dedicated page link. Use the exact path in the steps above.

## Agent notes

Check first (read-only): No clean app/server API check is established; operator checks the plugin/bridge/gateway service status directly (read-only) on the server. Don't place a call as a check.

Who does what: Person/operator owns Twilio/OpenAI accounts, allows the number, sets the PIN, and deploys the bridge; agent can check service status if permitted.

Data and state: Call audio goes through Twilio/OpenAI/your bridge to the configured chat; it is not saved by the transport. The fixed conversation model receives the request.

Not verified: Live phone call, public install path, provider pricing, and fresh deployment; confirm with an isolated number and allowlisted test handset.
