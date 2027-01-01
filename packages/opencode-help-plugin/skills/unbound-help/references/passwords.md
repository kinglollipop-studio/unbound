# Fill passwords and codes

Fills passwords and one-time codes into a form without putting the value in the chat, using a private card or a vault.

Status: A few taps, Needs a server, Advanced — Needs a server; Advanced to set up; once provisioned, A few taps per card.

Devices: Request/response on Mac, iPhone, iPad; browser must be supported; Mac password prompt requires the Mac helper.

You need: Compatible server-side `@unbound/opencode-secret` installed/configured. Vault automation additionally needs the separate service, a 1Password vault/service-account grant, and scope approval. 1Password is paid (official US page showed Individual from $2.99/mo billed annually on 2026-12-31). Private card itself doesn't need 1Password. Under 2 minutes per card; 30–90 minutes for a new vault service.

## Steps
- Ask the agent to fill a field already open.
- In the conversation where it asks, check the service/account, enter the value privately on the card, and choose **Fill in** or **Not now**.
- For 1Password, ask to connect it; the tool presents **Connect 1Password** → **Service account key** → **Connect**.
- This is not a verified permanent **Settings** → **Connections** → 1Password button.
- On a new-password card, **Make a strong password** is available; only say a password was saved if the result confirms it.
- For a Mac window, the person answers privately; if the window closes/times out, reopen it and **Try again**.

## Check that it worked
The intended field fills and the site signs in after you submit; a wrong/expired code prompts a fresh card.

## If something goes wrong

- Wrong/expired value → get a new one in the card.
- Hidden/ambiguous/wrong-origin field → have the agent reopen the correct form and inspect it.
- No vault/code service → use the private card (OTP may wait up to 45 seconds before asking) or fix the service.
- Configured Gmail/Mac Messages can provide OTPs, but this isn't a universal inbox.

## Links

This feature has no dedicated page link. Use the exact path in the steps above.

## Agent notes

Check first (read-only): `GET /api/plugin` for `unbound.secret`; native secret status tool if exposed. Never read or echo a filled value. A harmless test form confirms.

Who does what: Person enters the secret/code or service-account key privately and approves the fill; agent can open the form and request the card.

Data and state: The vault key stays in the server's vault service; chats can use every login allowed in that vault. A filled page is still sensitive; don't claim the model can never read it. No shipped Apple Passwords or Bitwarden connector was established.

Not verified: Mac password helper, browser combinations, and fresh vault deployment; confirm on a disposable site/password field and a Mac dialog.
