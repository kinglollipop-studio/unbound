# Handle a lost device

Stops server alerts to a lost device and points to the controls for removing its network access or resetting all sign-ins.

Status: A few taps, Advanced — A few taps if reachable; server-wide sign-out is Advanced admin.

Devices: Mac, iPhone, iPad settings; works with a reachable server and eligible remote push.

You need: Paired server reachable, eligible device enrollment. No fee shown; about 1–3 minutes.

## Steps
- **Settings** → **Lost device** → [device] → **Stop alerts to this [device]**; use **Refresh devices** and confirm the device no longer gets server alerts.
- For network access: in the Tailscale admin console open Machines → the lost device's menu → Remove → Remove machine; open **Find My** for Apple-side lost mode or erase. Removing the machine from Tailscale blocks the network route but doesn't clear OpenCode sign-in.
- If sign-in may be exposed: **How to reset all sign-ins** / run `sudo unbound-server reset-sign-ins` on the server (it restarts OpenCode and signs out every paired device), then run `sudo unbound-server pair` for each device you still have.

## Check that it worked
The lost device disappears/stops receiving alerts after refresh; removed Tailscale device can't reach the server; reset-sign-ins invalidates old pairing tokens.

## If something goes wrong

- No device listed → check the paired server and **Refresh devices**.
- Still has network access → remove it in Tailscale and rotate server sign-ins; use Find My for Apple controls.
- Remember a paired device previously had full server access; reset sign-ins if you suspect exposure.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Lost device: unbound://settings/lost-device
- Server: unbound://settings/server

## Agent notes

Check first (read-only): Server admin can list paired/session tokens or run reset-sign-ins only when the person asks; app's Lost device page is app-local. Read-only checks must not revoke anything without consent.

Who does what: Person opens Lost device/Tailscale/Find My and confirms removal; admin runs `reset-sign-ins`.

Data and state: Revoking alerts does not wipe the phone or its local app data; reset-sign-ins restarts OpenCode and invalidates all paired tokens. Chats remain on the server.

Not verified: Live lost-device list/push unregistration and reset on the public server; confirm with a disposable paired device.
