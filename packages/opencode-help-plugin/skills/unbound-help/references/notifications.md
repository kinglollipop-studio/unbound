# Get an alert

Sends iPhone and iPad alerts when replies finish or a conversation needs you; tapping an alert opens that conversation.

Status: A few taps, Needs a server, Advanced — Needs a server; Advanced to set up; after a relay is provisioned, A few taps per device.

Devices: iPhone and iPad receive; Mac can pair/use chats but does not get these push alerts.

You need: A supported private HTTPS-paired OpenCode server with native push configuration, a private Apple delivery relay with authorized APNs credential/signing topic and correct identity, matching signed APNs entitlement/topic, and iOS notification permission. No hosted relay is included. A self-built app needs the user/operator's own paid Apple Developer team and relay deployment (using the private relay setup), or a distributor's relay if one is offered. If this build or paired server can't deliver alerts, Notifications shows one plain sentence instead of a switch. Apple/host/network costs are separate; no separate Unbound per-alert fee is evidenced. About 1–3 minutes per device once deployed; 30–90+ minutes infrastructure.

## Steps
- On each device: **Settings** → **Notifications** → **On this device** and allow Apple's permission. When alerts aren't available for this build or server, that page shows one plain sentence instead of **On this device**.
- When delivery is available, the setup checklist may offer **Set up alerts**; an onboarding card may say **Turn on alerts**.
- Choose **Send me** → **Everything** or **Only what needs me**.
- Per project: open its name/icon → **Notifications** → **Notify me about this [project/channel]** → **Every reply** / **Only what needs me**.
- Optional **Unbound Quiet Alerts** suppresses alerts for the conversation already visible/some replies; **Proactive** → **Quiet hours** is separate.
- Test with a disposable project set to **Every reply**, send a prompt, lock the phone, confirm one alert, and tap it to open the same chat.

## Check that it worked
A real alert arrives while the chat is closed and opens the right conversation; toggling off suppresses it.

## If something goes wrong

- No secure connection → pair with correct private `https` URL.
- OS denied → use **Open Settings**, allow notifications, check Focus/preview.
- Device missing/relay failure → retry enrollment, check the selected HTTPS origin/network account, operator checks relay/APNs topic/environment; if this build or server can't deliver alerts, Notifications shows one plain sentence and no switch.
- No alert while expecting one → check both device and project levels, Quiet Alerts/visible chat, Focus, and Quiet hours.
- Lock screen defaults to generic encrypted payload; don't promise it always immediately clears old alerts.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Notifications: unbound://settings/notifications
- Project: Notifications: unbound://settings/project/notifications

## Agent notes

Check first (read-only): App-local permission/enrollment; server side can verify push configuration/paired device if an admin API exists, and `/api/info` shows server health. Agent cannot verify Apple banner delivery.

Who does what: Person taps allow notifications and approves Apple signing/relay provisioning (or distributor); agent/operator can check server/relay logs (without reading payloads).

Data and state: Stock OpenCode chooses recipients and encrypts content; the relay/Apple receive a generic notification plus encrypted data; the device extension decrypts title/preview. Apple never gets the plaintext from the app's encrypted payload in this design, but the relay/Apple still see metadata.

Not verified: Actual APNs delivery, background/force-quit behavior, and any hosted relay on the public release. A new server has no relay. Confirm on a physical iPhone with a disposable server + relay.
