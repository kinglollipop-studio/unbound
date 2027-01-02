# See jobs and terminals

Shows the server’s computers and jobs and lets you open an SSH terminal from the Computer tab.

Status: A few taps, Needs a server — Needs a server; A few taps if an SSH/MCP target is preconfigured.

Devices: Mac, iPhone, iPad as clients; SSH runs on the OpenCode server/host.

You need: Configured OpenCode/SSH host, SSH account/auth on the server, or a server-configured MCP SSH command. About 1–3 minutes if preconfigured; operator setup longer. No separate Unbound fee shown; host/network provider may bill.

## Steps
- Open the dock **Computer** (laptop icon) and inspect the inventory/jobs.
- For SSH, open a terminal and choose **Connect with SSH…**, fill in **Host alias** and, if needed, **User name (optional)**, then choose **Connect**.
- Confirm the hostname with a harmless directory listing.
- If no shortcut exists, ask the server admin to configure an SSH target/MCP command.
- Stop your own running job with **Stop**/**Stop command** if needed.

## Check that it worked
The Computer tab lists the intended host/resources; SSH shows the expected hostname and a harmless `pwd`/`ls`; running jobs show correct state and can be stopped.

## If something goes wrong

- Unreachable → check private network route, known-host key, SSH account, and server connectivity.
- No Terminal shortcut → configure an SSH target; a plain MCP SSH command may not expose a shell.
- Configured MCP but no shell → arbitrary command/script replay is intentionally not added.
- Wrong host → check the selected server and destination.

## Links

This feature has no dedicated page link. Use the exact path in the steps above.

## Agent notes

Check first (read-only): `GET /api/info`, computer inventory via app API, and server-side `ssh`/native terminal availability; read-only hostname/`pwd` if authorized. Don't run destructive commands.

Who does what: Person configures SSH/credentials on the server and approves; agent can inspect resources and run commands within permissions.

Data and state: SSH runs on/from the OpenCode host, not from the phone; shell commands can change files on that host within permissions. Jobs/output stay in the server/conversation.

Not verified: Live SSH destination UI and terminal control on public builds; confirm with a disposable host and harmless command.
