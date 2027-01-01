# Named sharing deployment preflight

This is an offline review package, not an install. Neither template can be
passed to Wrangler as-is: it has no account, script name, hostname or resource
pins. The preflight only reads JSON and prints a config or a check result. It
does not contact Cloudflare, install anything, or attest to any deployed state.

| Worker | Only HTTP ingress | Internal bindings |
| --- | --- | --- |
| Named owner authority | One exact owner HTTPS hostname, restricted to the owner network, plus the runtime owner bearer. WSS on the same hostname must work. | Local SQLite Durable Object `NAMED_SHARES` / `NamedShareAuthority` (initial migration `v1`). Exports `NamedVisitorAuthority` for the named visitor service binding only. |
| Named visitor | One different exact custom hostname, protected by **All traffic** Access on this Worker only. | `NAMED_VISITOR_AUTHORITY` goes to the owner's named `NamedVisitorAuthority` entrypoint, never its default handler or DO namespace. |

Both configurations turn off `workers.dev` and version/preview URLs. Each
uses one exact HTTPS Worker Route on an already-proxied DNS zone, not
Cloudflare Custom Domains. Neither creates a DNS record or has assets, extra
routes, environments, or triggers.
The owner configuration explicitly turns off Workers observability, logs,
invocation logs, traces, real-time issues and Workers Logpush; there are no
tail consumers or export destinations. Keep the separate public Worker and
public hostname unchanged.

## Render and review locally

Use Node from this checkout. Supply an operator-reviewed JSON object on stdin
with exactly these fields. Do not guess unknown pins or paste secrets.

| Fields | Source to review |
| --- | --- |
| `accountId` | The approved Cloudflare account (32 lowercase hexadecimal characters). Both Workers must be in it. |
| `zoneId` | The approved existing proxied DNS zone (32 lowercase hexadecimal characters). Both exact routes must be in it; these templates never create DNS records. |
| `ownerWorker`, `visitorWorker`, `publicWorker` | Two dedicated script names and the existing public script name, all distinct. |
| `ownerOrigin`, `visitorOrigin`, `publicOrigin` | Three distinct canonical HTTPS origins, with no path, trailing slash, credentials, query, fragment, or port. The public origin and script name are comparison inputs only, never bindings. Verify approved zones and no overlapping routes. |
| `visitorWorkerId` | The actual Worker ID (32 lowercase hexadecimal characters), not the script name or a version ID. |
| `accessAppId`, `accessPolicyId`, `accessOtpId` | Read back the Access app, its reusable policy, and its only identity provider (One-time PIN); lowercase UUIDs. |
| `accessAudience`, `accessPolicyName`, `bootstrapEmail` | The exact app AUD (64 lowercase hexadecimal characters), exact policy name and canonical bootstrap email. The email is private operator input, not a credential or a visitor variable. |

For this draft, use only synthetic inputs such as those in `preflight.test.mjs`.
Run from this deployment folder. `$target` and `$scratch` below refer to a
private input JSON file and a private disposable directory, both outside Git.

```sh
umask 077
for role in owner visitor; do
  node preflight.mjs render "$role" < "$target" > "$scratch/$role.json" || exit 1
  jq -n --slurpfile target "$target" --slurpfile config "$scratch/$role.json" \
    '{target: $target[0], config: $config[0]}' | node preflight.mjs check "$role" || exit 1
done
node --test preflight.test.mjs
```

The rendered configs use absolute entrypoint paths so they work outside the
checkout. Do not commit or retain filled configs or put credentials into them.
Wrangler 4.177.0's `deploy --dry-run --config <rendered-json> --outdir <scratch>`
checks packaging with a synthetic target and no credentials; it does not check
network ingress, Access, role grants, secret presence in the live account,
or any deployment. Review the exact files without Wrangler environment,
route, name or variable overrides. Do not run a real deploy from this draft.

## Required readback after separate approval

1. Confirm the approved account, dedicated Workers and available hostnames.
   Keep both hostnames unattached to these Workers until their restrictions
   below are in place. If the visitor needs a Worker record to obtain its ID
   for Access, stage that record with **no routable surface** first. Stop if
   the provisioning method cannot guarantee a private stage. Recheck that
   no `workers.dev`, Preview or Version URL, asset handler, alternate route
   or alias can reach either Worker. Verify the visitor is the only service
   binding caller of the authority and it binds the named entrypoint.
   Use only the two [exact Worker Routes](https://developers.cloudflare.com/workers/configuration/routing/routes/)
   shown in the templates, with an existing proxied DNS record and
   `request_limit_fail_open: false` in the live route readback. Keep the
   routes absent during initial code and security setup. Before attaching
   either and during an empty-service rollback rehearsal, test both hostnames
   without their exact routes: neither the DNS fallback nor any overlapping
   public route may return a page, file, or private response. Never create or
   edit a DNS record as part of this rollout.
2. Set an owner-network ingress restriction on the **entire exact owner
   hostname**, outside Wrangler, before attaching it. For example, a
   [zone WAF custom rule](https://developers.cloudflare.com/waf/custom-rules/)
   blocking that `http.host` when `ip.src` is not in the approved owner egress
   set (IPv4 and IPv6 as applicable). Check rule order, no skip or exceptions
   for this host, and no path exceptions. Never enable Worker-level Access
   on the owner: Cloudflare documents that it rejects WebSocket upgrades.
3. In **Workers & Pages → named visitor → Access**, protect **this Worker,
   All traffic** before attaching its hostname. Never use **Protect all
   Workers** or the account-wide unmatched-traffic setting. Follow
   [Cloudflare's Worker Access documentation](https://developers.cloudflare.com/workers/configuration/cloudflare-access/).
   Read back the self-hosted app (`GET /accounts/{account_id}/access/apps/{app_id}`):
   one `worker` destination with the exact pinned `worker_id`, no overrides,
   alternate host or path; not `preview_worker`, `all_workers`, or a
   hostname-only application. Verify One-time PIN is the only configured IdP,
   HTTP-only cookie, hidden App Launcher, and no request bypass. Read back
   `GET /accounts/{account_id}/access/apps/{app_id}/policies` and
   `GET /accounts/{account_id}/access/policies/{policy_id}`: exactly one
   attached reusable Allow policy, dedicated to this app, initialized to one
   exact bootstrap owner email without excludes or other Include selectors.
   Confirm the API values match the pins before attaching the hostname.
4. Use separate administrator credentials for provisioning and readback,
   not the runtime tokens. For the runtime, use account-limited tokens with
   exactly one group each, per the
   [Cloudflare token permissions catalog](https://developers.cloudflare.com/fundamentals/api/reference/permissions/):
   `Access: Apps Read` → owner secret `NAMED_ACCESS_APP_READ_TOKEN`;
   `Access: Policies Write` → owner secret `NAMED_ACCESS_POLICY_ADMIN_TOKEN`.
   The latter covers policy reads, the attached-policy list and the pinned
   reusable-policy update; it can also change other policies in the account
   if misused. Confirm those exact selectable grants before issuing the
   tokens; do not broaden them. Upload credential values only as
   [Worker secrets](https://developers.cloudflare.com/workers/configuration/secrets/),
   not plaintext `vars`, CLI arguments, or build logs. The owner alone gets
   these Cloudflare credentials and `NAMED_OWNER_BEARER` (also held privately
   by its producer). The visitor gets only its own stable `NAMED_WORKSPACE_KEY`
   as a secret and the two public pin vars. Review deployed secret names and
   binding types without retrieving values. Existing secrets are preserved by
   a deploy; do not reuse Workers with unexpected credentials or bindings.
   **No `Access: Users Read`, `Zero Trust: Seats Write`, or `NAMED_SEAT_REVIEW`.**
   Without that separate proof and authorization, removal closes access but
   may leave the seat reservation held. See [the authority contract](../authority-contract.md).
5. With both runtime secrets in place and only the built-in owner in the
   policy, run the package's owner-only check from the restricted network:

   ```sh
   node /path/to/package/named/seat-admin.mjs /absolute/path/to/owner.json check-access
   ```

   This must succeed before the first invite. It uses the actual owner Worker
   secrets to read the exact app and **both** policy endpoints, checks that the
   entire visitor Worker is protected and that no guest is listed, and does
   not write anything to Access. A refusal is not permission to broaden
   either token. Record each token's name, permissions, and creation date,
   never its value; transfer each value directly into its owner Worker secret.
6. After the authorized deployment, read back owner logging settings and
   check that no separate edge/request logging or export captures sensitive
   owner requests. From an authorized owner network, test bearer-authenticated
   HTTPS and `GET /feedback/watch` over WSS (`101`, then `changed`). With no
   valid bearer or from outside the network, prove no upgrade or protected
   data. On the visitor, prove signed-out/non-invited access is denied and an
   invited test identity can load only its controlled share. Test grant removal
   and the unchanged public link path before any real invite.

If any ingress, Access, binding or logging check fails, keep the dedicated
hostnames closed and do not start sharing. Do not change the public Worker
or account-wide Access as a workaround. A local check cannot waive these gates.

## One server update, one Safari canary, and undo

Only after the readbacks pass and the app build is ready, install the exact
verified named package in one coordinated update to the server's plugin
settings. Do not use the withdrawn public `0.2.8` archive. If that update
includes the separately verified fix to the public plugin, verify its package
and undo path before changing only its public pin; no public Worker deployment
belongs in this rollout. Confirm the existing public link still returns the
same bytes.

Use one invented page made by a worker in a real OpenCode git worktree, with
one controlled test address distinct from the view-only bootstrap address.
Start with Safari in the iOS Simulator. Verify a
code sign-in, interaction, and a saved edit after reload; a verified, pinned
comment in the common inbox; and its draft destination in the verified main
chat without automatic sending. Verify notification delivery separately on
a physical iPhone, along with touch, keyboard and background/foreground
behavior on-device; do not claim simulator results cover them.
Check the signed-out/copied URL, and keep the tab idle past the typical
Durable Object eviction window before verifying another request. Remove the
guest and verify that its next page, document and comment requests are denied.
Re-invite that address only with approval to test a fresh code: the old
session must stay denied, and a genuinely new sign-in must work. Stop the
test link, verify closure, and recheck the existing public link. A test place
may remain held after Stop. Stop if there would be a charge. Passing the
canary does not authorize inviting other people or sharing a real page.

For undo before any publication, confirm the named authority is empty and
quiescent, restore only the previous server settings entry, then retire only
the newly created named resources. Once anything has been shared, first close
the named links with exact readback. If closure cannot be verified, block the
entire named visitor ingress and keep the private owner endpoint, authority and
journal available for recovery. Never remove Access to hide a fault or assume
removing the plugin closes a link. Do not downgrade or remove a nonempty
authority; keep it available for verified cleanup. Once a full retirement is
verified, revoke only the two newly created runtime tokens. Independently
recheck the unchanged public Worker and pre-existing public publication. See
[the offline package and undo rehearsal](../owner-package.md).
