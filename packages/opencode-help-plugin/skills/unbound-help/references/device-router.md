# Rent test phones

Rents hosted iOS simulators or Android emulators from a provider for testing; it is not a link to your own phone.

Status: Needs an account, Advanced — Needs an account and a server; Advanced to set up.

Devices: Mac, iPhone, iPad can sign in/request work through a compatible server; the simulator runs at the provider.

You need: Server with `@unbound/opencode-device-router`, optional pinned CLI via npm, and a DeviceRouter account. About 5–15 minutes to sign in/list; building a compatible project takes longer. Provider bills rentals; exact pricing not verified. Connection does not allow spending by itself.

## Steps
- After the operator enables the package: **Settings** → **Connections** → **Apps** → DeviceRouter → **Sign in**; use **Copy** for the short code and **Open sign-in**/**Continue sign-in**, approve in the browser.
- Check Signed in until the shown expiry; ask the agent for `device_router` status or list (no rental).
- Only with explicit owner agreement on time and dollar cap, rent a device, then check a screenshot and return/cost receipt.

## Check that it worked
Signed in with a visible expiry, status or list returns offers without spending, and a capped rental returns a screenshot and receipt.

## If something goes wrong

- `signed_out` → sign in again. `no_access`/`needs_account`/`no_balance` → resolve in the provider account; don't rent automatically.
- Wrong simulator/SDK, orientation, or foldable → consult offers/supported capabilities.
- Don't interpret an unconfirmed release as stopped.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: DeviceRouter: unbound://settings/connections/device-router
- Connections: unbound://settings/connections

## Agent notes

Check first (read-only): Native `device_router` status/list (no rental) is the read-only check; `GET /api/plugin` confirms package active.

Who does what: Person approves provider account, spend cap, and any rental; agent can list offers and run within the cap.

Data and state: Credentials/receipts stay on the server; app builds go to the rented provider.

Not verified: Live sign-in/rental and exact price; confirm with a zero-spend list and one explicitly capped test.
