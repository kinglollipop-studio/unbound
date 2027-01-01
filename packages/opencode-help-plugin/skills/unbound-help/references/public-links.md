# Share a page

Publishes a reviewed snapshot of an artifact at a web link, optionally limited to named email recipients, with optional visitor comments.

Status: A few taps, Needs a server, Advanced — Needs a server; Advanced to set up for setup; then A few taps per artifact. Named sharing and visitor comments are further operator deployments.

Devices: Owner on Mac/iPhone/iPad; visitors in a web browser.

You need: Optional public hosting plugin (`@unbound/opencode-public-links`; named sharing uses `@unbound/opencode-named-links`) configured on the server, a Cloudflare account/credentials, and hosting setup. The app says a free Cloudflare account is needed; Cloudflare Workers free plan is 100k requests/day and paid usage/domain/DNS may cost. Public links: ~30–90 min operator setup, 1–3 minutes per artifact. Named sharing/visitor route: initial setup hours; each invite 1–3 minutes. Not verified for public rollout.

## Steps

### public link

- **Artifacts** → artifact → **Share** → **Public link** → **Create public link** → **Copy** (or **Send link**).
- Review the snapshot before publishing.
- Check in a signed-out browser; create a new link after selecting another version with **Show them version [number]** / **Show them this version**.
- Stop with **Stop sharing**; if closure is incomplete, use **Retry cleanup**.

### specific people, where offered/configured

- **Share** → choose the option for **Specific people** (or change **Who can open** to **Specific people**) → **Add person** → **Email address** → **Add person** → **Send link**.
- Recipients open the link and use an email code.
- **Remove access** removes only that person; switching **Who can open** modes asks **Create new link** and stops the old link.
- A cap of 40 named recipients across artifacts is enforced; removing access does not free a place immediately.

### visitor comments, guarded/named links

- **Share** → **Allow comments**; guests leave private-to-owner notes.
- Owner opens **Visitor comments** → **Open** / **Done**, selects notes, then **Send to chat** / **Send [count] comments to chat**.
- Visitor names on public links are unverified; named email can be verified.

## Check that it worked
A signed-out browser opens the intended snapshot; people not on the named list cannot open a named link; stopping sharing makes a fresh open fail; a harmless visitor comment appears only in the owner panel and transfers to the intended chat. Already-open/downloaded copies cannot be revoked.

## If something goes wrong

- “Public links aren’t set up on this server yet” → operator configures hosting, not an OAuth connection.
- Uncertain link state → **Try again** and inspect before recreating; **Retry cleanup** if closure was unfinished.
- Legacy external publication can be delete-only; don't confuse it with guarded publish/stop controls.
- Wrong recipient/no email code → check exact address, resend only if offered; **Specific people** isn’t offered → named sharing isn’t available; don’t make the link public as a fallback.
- At the 40-recipient cap, removing access may not free a slot immediately.

## Links

This feature has no dedicated page link. Use the exact path in the steps above.

## Agent notes

Check first (read-only): `GET /api/plugin` for public/named links active; native artifact publication metadata via artifact read; `GET /api/info` server state. Do not create/stop links or send invites as a check.

Who does what: Person reviews the snapshot, chooses public vs named, shares the link, and approves Cloudflare setup/admin; agent can prepare the artifact and explain state. Operator provisions the extra named-sharing authority/visitor route.

Data and state: Public link uploads a static subset of referenced files to Cloudflare/hosting; visitors don't access the server. Named-link content goes to the configured authority; guest email goes only to the applicable Access/authority, not the chat unless the owner sends feedback to chat. Once published/downloaded, it is outside app control.

Not verified: Live Cloudflare publishing, named guest flow, email-code delivery, visitor comments, and exact public/visitor labels; confirm on a disposable server with a harmless page and clean browsers.
