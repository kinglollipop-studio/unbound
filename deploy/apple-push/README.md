# Apple push notification relay

OpenCode chooses notification recipients and encrypts each message box for the device. This relay carries the box unchanged to Apple Push Notification service (APNs) for the app bundle ID (topic) you configure. It adds a generic Unbound banner and marks each alert as mutable. The app's Notification Service extension opens the box on the device and shows the conversation title and preview; Apple and the relay never see that text. Silent clears use the APNs background delivery type.

For building the iPhone or iPad app yourself and getting alerts with your own Apple accounts, see [Push alerts for your own build](../../docs/push-alerts.md). That guide also covers what works on the Mac app without a relay.

## Service

Run `node deploy/apple-push/relay.mjs` with Node.js 22. By default, the relay listens on `127.0.0.1:17428`. TCP accepts only loopback IP addresses; for a private Unix socket, see `APPLE_DELIVERY_SOCKET` below. Expose the relay only through your own HTTPS reverse proxy at the paired OpenCode server origin under `/apple-delivery/`. The app builds relay requests from the paired server address, so keep the base path at the default `/apple-delivery` for the stock app (a different path works only when the proxy rewrites it or another client follows the configuration). The relay also accepts requests sent with that base path already stripped by the proxy.

The relay reports its configured topic and environment at `GET /apple-delivery/info`. OpenCode's app requires the production environment and a topic equal to the app's bundle ID (`UnboundPushTopic` in the app's Info.plist). Set `APPLE_PUSH_TOPIC` to that bundle ID.

Keep request URLs and headers out of proxy access logs. The relay journal records Apple acceptance by delivery type, rejected status codes and transport failures; it does not log route URLs, tokens or headers. Startup checks fail closed with a clear message when required configuration is missing or invalid.

### Configuration

Set these environment variables for the service:

| Variable | Required | Default | Meaning |
| --- | --- | --- | --- |
| `APPLE_PUSH_TOPIC` | Yes | | APNs topic and app bundle ID, for example `org.example.unbound`. Must match the app's bundle ID and `UnboundPushTopic`. |
| `APPLE_PUSH_ENVIRONMENT` | No | `production` | `production` uses `https://api.push.apple.com`; `sandbox` uses `https://api.sandbox.push.apple.com` and advertises `sandbox` in `/info`. The current Unbound app expects `production`. |
| `APPLE_TEAM_ID` | Yes | | 10-character Apple Developer team ID for the APNs token signing key. |
| `APPLE_KEY_ID` | Yes | | 10-character APNs auth key ID. |
| `APPLE_APNS_KEY_PATH` | Yes* | | Path to the Apple APNs auth key (`.p8`, ES256). |
| `APPLE_ROUTE_KEY_PATH` | Yes* | | Path to a persistent random 32-byte binary route key. |
| `APPLE_PROXY_IDENTITY_HEADER` | No | `Tailscale-User-Login` | Exact HTTP header your proxy adds to authenticate enrollment. |
| `APPLE_PROXY_IDENTITY` | Yes | | Exact single header value the relay accepts for `POST /register`. Use a TLS-authenticated identity from your proxy or a high-entropy token your proxy adds after authenticating the user. Values are compared in constant time. `TAILSCALE_LOGIN` is accepted as a fallback for older service files. |
| `APPLE_DELIVERY_HOST` | No | `127.0.0.1` | A literal IPv4 address in `127.0.0.0/8` or IPv6 `::1`. Hostnames and other addresses are rejected. Must be unset when `APPLE_DELIVERY_SOCKET` is set. |
| `APPLE_DELIVERY_PORT` | No | `17428` | TCP port from `1` to `65535`. Must be unset when `APPLE_DELIVERY_SOCKET` is set. |
| `APPLE_DELIVERY_SOCKET` | No | | Absolute Unix socket path instead of a TCP listener. Requires a real parent directory owned by the relay UID with mode `0700` and a private umask. |
| `APPLE_DELIVERY_BASE_PATH` | No | `/apple-delivery` | URL path prefix accepted by the relay (and stripped by it). Use a path without a trailing slash. |
| `APPLE_DELIVERY_LOG` | No | `stderr` | `stderr`, `stdout`, or `off` for APNs delivery result logs. |

\* If `APPLE_APNS_KEY_PATH` or `APPLE_ROUTE_KEY_PATH` is unset, the relay looks for `apns.p8` or `route-key` inside `CREDENTIALS_DIRECTORY`, which systemd sets for `LoadCredential=`. If neither the variable nor `CREDENTIALS_DIRECTORY` is present, startup fails.

Supply the production Apple ES256 signing key as `apns.p8` (a `.p8` key created in the Apple Developer account with Apple Push Notifications service enabled) and a persistent random 32-byte binary file as `route-key`, for example:

```sh
openssl rand 32 > route-key
chmod 600 route-key apns.p8
```

Keep both keys in protected storage outside the checkout. If the route key changes, enrolled devices need new callback routes: turn notifications off and on again in the app on each device.

### Proxy trust and authentication

The loopback listener trusts the configured identity header because only the reverse proxy should reach it. Other local processes can connect to a loopback TCP port, so the proxy must overwrite or strip any incoming copy of `APPLE_PROXY_IDENTITY_HEADER` before forwarding, and must only route `/apple-delivery/` after it has authenticated the request as your user. If you need to exclude other local accounts, use a private Unix socket (`APPLE_DELIVERY_SOCKET`) reachable only by the proxy.

The relay rejects an `Authorization` header on requests unless you configured `Authorization` itself as `APPLE_PROXY_IDENTITY_HEADER`. This prevents an OpenCode API credential from being forwarded into a relay request by mistake. OpenCode callback requests and app requests must not carry that authorization header.

Only `POST /apple-delivery/register` requires the identity header. `GET /info` is public read-only discovery and `POST /v2/notify/<route>` is authorized by the unguessable route capability. Keep callback URLs and route keys out of logs and public places. Use a private HTTPS endpoint for your proxy; Tailscale Serve is one option (it supplies `Tailscale-User-Login`, removes incoming identity headers, and can mount a loopback listener or private Unix socket under `/apple-delivery`), and any other reverse proxy that authenticates the user and injects the configured header works too.

### Upgrading an existing relay

Before restarting, set `APPLE_PUSH_TOPIC` to the bundle ID the installed relay already uses. Keep its APNs credential path, persistent route key, proxy identity, and service sandbox. The units below are examples, not replacements for existing customized units.

### Upgrading an existing relay

Before restarting, set `APPLE_PUSH_TOPIC` to the bundle ID the installed relay already uses. Keep its APNs credential path, persistent route key, proxy identity, and service sandbox. The units below are examples, not replacements for existing customized units.

### Service examples

The [systemd unit](unbound-apple-delivery.service) is an example for a single service. Put the configuration in the referenced environment file, supply the two credentials with `LoadCredential=` or explicit path variables, and adapt paths to your host. The unit runs as a dynamic user with a restricted filesystem and network sandbox; `APPLE_DELIVERY_LOG` defaults to `stderr`, which goes to the journal.

## Two OpenCode services on one host

Run each OpenCode service with its own relay listener, its own 32-byte route key and its own environment file. Pair clients to distinct HTTPS origins (different HTTPS ports or hostnames are distinct origins). A different path on one origin is not enough: the app stores its push identity by HTTPS origin and builds the callback under that origin's `/apple-delivery/` path. See the [second unit example](unbound-apple-delivery-second.service.example) for a separate sandboxed instance.

| Setting | First service | Second service |
| --- | --- | --- |
| Private HTTPS origin | Existing paired origin | `https://<private-host>:<second-https-port>` |
| `/apple-delivery/` backend | First relay, default `127.0.0.1:17428` | Private Unix socket as below, or a separate loopback TCP port (set `APPLE_DELIVERY_PORT`) only if the host already isolates that listener |
| `APPLE_PROXY_IDENTITY` | Identity the first proxy adds | Exact identity the second proxy adds |
| `APPLE_ROUTE_KEY_PATH` | First protected 32-byte file | Independently generated persistent 32-byte file |
| `APPLE_TEAM_ID`, `APPLE_KEY_ID`, APNs key | First APNs identity | Same APNs topic/app. Point the second unit's credential at the same key source if reusing the key; do not copy it. |

Do not pass the APNs key into OpenCode or change access to the first service's credential source. Systemd loads a service credential from the host before applying the service's filesystem sandbox, so the relay reads its own `$CREDENTIALS_DIRECTORY/apns.p8` even when the source directory is hidden inside the unit. A running relay keeps credentials loaded at startup. After a key change restart the affected relay with the matching `APPLE_KEY_ID`. If the source path changes, update the affected `LoadCredential=` settings and reload systemd before restarting. If the source is missing or the key cannot be loaded, the next start fails rather than falling back to another key. If Apple revokes the old key, a still-running relay cannot keep delivering with it. This is independent of the relay's route key.

A phone enrolls afresh against the second origin; the matching OpenCode stores the returned HTTPS callback in its own push state. Do not copy subscriptions, route URLs or credentials between OpenCode states. Routes last 60 days from enrollment and survive a restart with the same route key. A route sent to the other relay returns `404`; an expired route sent to the issuing relay returns `410`. OpenCode removes a matching callback on either status, so do not use installed subscriptions as routing probes. Re-enroll against the correct origin when a route expires or the route key changes.

### Required trust boundary

- Before enrolling, check which identity your proxy adds for the client and set `APPLE_PROXY_IDENTITY` to that exact value. Pairing with OpenCode is separate from proxy authentication: a paired device can open chats while its enrollment request is still refused if the proxy supplies a different or missing identity. Don't loosen the relay's identity check.
- If two people intentionally share one proxy identity, the relays cannot tell them apart by that header. Each device still needs its own pairing with the right OpenCode server; the enrollment receipt alone does not register it for that server's notifications. Use distinct identities if enrollment must distinguish the two people.
- Enrollment requires an authenticated proxy that overwrites incoming identity headers. For example, [Tailscale Serve](https://tailscale.com/kb/1312/serve#identity-headers) removes incoming identity headers and supplies its own; tagged tailnet clients do not get user identity headers. With another proxy, strip the configured header from client requests and add it only after authentication. Use a private Unix socket for a second relay so ordinary local accounts cannot reach its raw listener, which trusts the proxy's header. Loopback alone does **not** exclude other local processes. Moving only the second relay to a socket does not harden the first relay's TCP listener.
- OpenCode posts to the enrolled HTTPS callback without a relay identity header or a separate credential. The opaque route is a bearer capability, not proof of source: anyone who obtains a valid unexpired route can use it on the relay that minted it. Separate origins, independent route keys and unshared, unlogged callback URLs prevent accidental mixing. They do not impose per-process HTTPS reachability or isolate administrators from either workspace. Keep your private network rules in place; never expose the relay through a public route unless you accept that others can reach the enrollment endpoint (subject to your proxy authentication) and rely on route secrecy for delivery.
- Before enrolling a real device, verify both ordinary accounts are refused at the second raw listener, the proxy can reach it over the approved private origin, a different identity is rejected, and the matching OpenCode can reach its HTTPS callback. Test crossed routes with synthetic fixtures, never installed subscriptions. After a designated device is approved, verify enrollment with the intended identity and that the notification opens the matching workspace. If these checks or APNs authorization cannot be established, leave notifications disabled for that service; do not fall back to the first relay or share a route key.

### Optional Unix socket for the second relay

1. **Prepare the second unit without ingress.** Use a separate copy of the relay code and unit so the first service does not change. The [example second unit](unbound-apple-delivery-second.service.example) keeps `DynamicUser=yes`, separate route key and environment files, and its own APNs credential path. Adapt its paths and distinct unit name to your deployment. Before starting, verify other local accounts cannot write the new code, unit, environment file or their containing directories. The startup check requires the configured socket path and an unset TCP port and host; keep it aligned with `RuntimeDirectory`. The socket settings are:

   ```ini
   [Service]
   RuntimeDirectory=apple-delivery-second
   RuntimeDirectoryMode=0700
   RuntimeDirectoryPreserve=no
   UMask=0177
   ```

   Set `APPLE_DELIVERY_SOCKET=/run/apple-delivery-second/relay.sock` in the second unit's environment file and leave `APPLE_DELIVERY_PORT` and `APPLE_DELIVERY_HOST` unset. The relay binds only the configured socket. It requires an absolute socket path of at most 103 bytes, a real parent directory owned by its effective UID with mode `0700`, and a private umask. The example creates the socket with mode `0600`; systemd removes only this unit's runtime directory when it stops. The relay never unlinks a pre-existing path to start. Do not share the runtime directory, serve it as files or grant another shell the relay identity.

   Before exposing it, check directory/socket type, owner and mode. From the authorized proxy context, a direct HTTP request on the Unix socket to `/apple-delivery/info` should return `200`; from other local shell accounts it must fail to connect. A system proxy with the necessary filesystem access can open the private socket; a different unprivileged UID cannot. If the proxy cannot open it, stop rather than relaxing the modes. A local account with host administrator rights is not confined by these permissions.

2. **Separately add private ingress only after authorization and the boundary checks.** Use the HTTPS port on your second paired origin. Set `SECOND_HTTPS_PORT` below to that port after confirming the origin is private, its `/apple-delivery` mount is unused, and the matching OpenCode can reach it. The routing change for that mount alone when using Tailscale Serve is:

   ```sh
   read -r -p "Second paired origin’s HTTPS port: " SECOND_HTTPS_PORT
   tailscale serve --bg --https="$SECOND_HTTPS_PORT" --set-path=/apple-delivery unix:/run/apple-delivery-second/relay.sock
   ```

   Leave the existing root mount, other ports, tailnet rules and Funnel unchanged. Verify the real private HTTPS `/apple-delivery/info` is routed to the socket. Verify registration with only a designated test device and the approved identity, rejection of a different identity, and HTTPS callback access from OpenCode. A callback request does not need enrollment credentials; if OpenCode reaches the proxy under the allowed identity, Serve can also authorize its requests to the separate enrollment endpoint. Do not use installed callback URLs as probes or log them. If a required check fails, remove only the new mount (`tailscale serve --bg --https="$SECOND_HTTPS_PORT" --set-path=/apple-delivery off`) and leave notifications disabled. If an approved test device enrolled, turn off notifications for that second connection to remove its subscription while the OpenCode API is available. Disable and stop only the second relay unit and verify the existing root mount and first relay remain in place.

## HTTP contract

| Method and path | Behavior |
| --- | --- |
| `GET /apple-delivery/info` | Returns `{"version":1,"topic":"<APPLE_PUSH_TOPIC>","environment":"<APPLE_PUSH_ENVIRONMENT>"}`. |
| `POST /apple-delivery/register` | Requires exactly one configured identity header equal to `APPLE_PROXY_IDENTITY` (default header: `Tailscale-User-Login`). Accepts JSON with the lowercase UUID `deviceID`, lowercase hex APNs `token`, configured `topic` and configured `environment`. Returns `{route,expiresAt}`, with a base64url capability and a 60-day expiry in Unix milliseconds. |
| `POST /apple-delivery/v2/notify/<route>` | Accepts OpenCode's JSON `{box}` or `{box,silent:true}`. Returns 204 after Apple accepts it, 404 for an unknown capability, or 410 for an expired capability or a confirmed APNs `Unregistered` response. Other Apple failures return 502 so OpenCode can retry without removing the device. |

The listener also accepts paths with the base path stripped. Send JSON as `application/json`. Treat callback URLs as secrets. Use a dedicated relay request without the OpenCode authorization header unless `Authorization` is your configured identity header.

## Tests

```sh
node --test deploy/apple-push/relay.test.mjs
```

Tests use generated keys and loopback HTTP/2, without talking to Apple or a proxy. They cover configuration defaults and failure messages, the APNs payload, provider signature and refresh, configurable topic/environment, enrollment, capability expiry, and delivery failure codes. A TCP relay and a private Unix relay behind a stand-in HTTP proxy refuse crossed identities and routes and deliver each accepted box only to its registered synthetic device. The tests check socket modes and, as an unprivileged Linux user, permission denial with owner write access removed. The proxy fixture is not proof of real reverse-proxy routing, private network policy or cross-UID access; verify those before enabling a deployment.
