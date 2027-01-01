# Named owner plugin: local package and undo rehearsal

This is not an activation, upgrade or rollout procedure. It uses a private
scratch tree, a stock OpenCode fixture and invented authority state. There are
no live settings, credentials, domains, provider changes or Cloudflare calls.

## Build and verify an exact revision

Set `TREE` to the exact local checkout and `REV` to the **full, integrated
commit ID approved for this rehearsal**. Do not use the initial draft revision
for a final receipt. Set `STOCK` to the verified stock 2.6.7 Linux binary
(`e92f7128630d206bd32ae5a8e9adfed106b1c97082ffdc591e742ae6a396d34f`);
never use the paired server executable or profile.

```bash
set -euo pipefail
umask 077
: "${TREE:?absolute checkout path}" "${REV:?full exact commit}" "${STOCK:?verified stock binary}"
P="$TREE/packages/opencode-public-links-plugin/named"
W="$(mktemp -d /tmp/opencode/named-package.XXXXXX)"
D="$W/disposable"
mkdir -p "$D"/{source,extract,home}
touch "$D/user.npmrc" "$D/global.npmrc"
CACHE="${NPM_FIXTURE_CACHE:-$HOME/.npm}"  # Must already contain the locked packages.
npm_fixture() {
  env -i PATH="$PATH" HOME="$D/home" npm_config_cache="$CACHE" \
    npm_config_userconfig="$D/user.npmrc" npm_config_globalconfig="$D/global.npmrc" \
    npm_config_logs_max=0 npm_config_update_notifier=false \
    npm --prefix "$1" ci --offline --ignore-scripts --omit=dev --no-audit --no-fund
}

git -C "$TREE" archive "$REV" packages/opencode-public-links-plugin | tar -x -C "$D/source"
S="$D/source/packages/opencode-public-links-plugin/named"
npm_fixture "$S"
# The baseline fixture must pass from the nested directory, before testing the archive.
python3 -IB "$S/test_named_2_6_7.py" "$STOCK"
# Verify both publish paths resolve the same verified main chat, and that
# unshared edits do not change either release's original-source witness.
python3 -IB "$S/test_named_2_6_7.py" "$STOCK" --also-public
python3 -IB "$S/test_named_2_6_7.py" "$STOCK" --also-public --worktree

ARCHIVE="$D/named-owner-$REV.tgz"  # Or choose another exact new scratch path.
python3 -IB "$P/owner-package.py" build --source-tree "$TREE" --revision "$REV" \
  --archive "$ARCHIVE" > "$D/named-owner-receipt.json"
python3 -IB "$P/owner-package.py" verify --source-tree "$TREE" --revision "$REV" \
  --archive "$ARCHIVE" | cmp "$D/named-owner-receipt.json" -
tar -xzf "$ARCHIVE" -C "$D/extract"
A="$D/extract/package"
npm_fixture "$A"
python3 -IB "$P/owner-package.py" verify --source-tree "$TREE" --revision "$REV" \
  --archive "$ARCHIVE" --installed-dir "$A" | cmp "$D/named-owner-receipt.json" -

# Same stock test against the installed archive's declared server export.
python3 -IB "$S/test_named_2_6_7.py" "$STOCK" --plugin-dir "$A"
```

Run the stock fixture in its isolated loopback-only environment; do not let it
inherit any live server configuration or credentials. Use the extracted
directory, **not** the `.tgz` URI. The fixture observes stock push submission
through an instrumented wrapper around the exact declared server export. An offline
cache miss or native esbuild failure stops the check. Do not resolve a new lock
or fall back to an unverified engine.

The archive is built from allowlisted regular Git blobs at `REV`, not from
whatever happens to be in the worktree. It changes only the manifest's export
paths so `named/` is inside the new package root; the two shared modules stay
adjacent above it, byte-for-byte. The original `package-lock.json` is copied
unchanged. The archive is deterministic with the same Python/zlib toolchain.
The receipt contains the exact commit, archive SHA-256 and per-file hashes; it
contains no config, sidecar, credential, dependency cache, or working-tree data.
The authority/visitor Workers and test tools are not part of this owner plugin.
`verify --installed-dir` checks the shipped source files; the separate offline
lockfile install and the stock test check dependencies.

## Reclaim a held place as the owner

Remove the last invitation or Stop sharing first. Access ends at once, but
the place stays held. After confirming the address is no longer in the named
Access policy, check the exact Cloudflare user in the dashboard. Leave a seat
alone if it predates this service, has another use, or a sign-in may still be
pending. Manually free only the confirmed seat and read back that it is
inactive. The runtime has no Users Read or Seats Write, and cannot attest to
those dashboard checks on your behalf.

From a private operator terminal using the same existing owner-only sidecar:

```bash
node /path/to/package/named/seat-admin.mjs /absolute/path/to/owner.json held
node /path/to/package/named/seat-admin.mjs /absolute/path/to/owner.json \
  release 'person@example.org' 'CURRENT-HELD-TOKEN' --confirmed-seat-freed
```

Use the exact address and token returned by `held`. The release is an owner
attestation, not a Cloudflare seat edit. Unbound still independently checks
that the invitation is absent, there are no other grants or unresolved
policy writes, and the held token is unchanged. If the result is uncertain,
read the held places again; do not blindly retry, force a release, or clear
the database. The list is private and must not be added to logs or evidence.

## Rehearse the config change and undo offline

```bash
python3 -IB "$P/test_owner_package.py"
```

This test constructs an invented SQLite authority with the source's ledger
schema and exercises the real draft `rehearse-owner-config.py` CLI. The CLI
accepts only a private mode-0700 fixture root under `/tmp/opencode`, a package
directory inside it, and a bounded loopback port. Given a known fixture with a
mode-0600 `opencode.jsonc`, an existing top-level `plugins` array, the already
verified extracted package, and a quiescent mode-0600
`authority-fixture.sqlite`, its exact operations are:

```bash
C=(--fixture-root "$FIXTURE" --package-dir "$FIXTURE/package" --port "$FIXTURE_PORT")
python3 -IB "$P/rehearse-owner-config.py" stage "${C[@]}" --exclusive-fixture-writer
python3 -IB "$P/rehearse-owner-config.py" verify "${C[@]}"
python3 -IB "$P/rehearse-owner-config.py" undo "${C[@]}" --exclusive-fixture-writer
```

Pause every other fixture writer for stage/undo. Stage adds only the named entry
for that exact archive directory and fixture options. Verify is a read-only
config check, not a service probe. Undo removes only the exact staged entry,
is repeatable, and does not need the staged package to still exist. Other
plugin entries, unrelated config bytes and comments, external credentials,
the authority DB, and any local state are not changed. An ambiguous or edited
named entry is not overwritten. The named owner-file option is a **path**
outside the package. This script never reads or writes the owner file.

Undo refuses when authority identity/schema is missing or unknown, a journal
is present, or any named shares, generations, releases, grants, seats, policy
writes, cleanup or feedback/history remain. A stopped link or an empty local
list is not an empty authority. Do not clear or replace a ledger to make undo
pass. The fixture database is evidence only for this rehearsal. On any future
authorized rollout, independently verify the actual named authority is
quiescent and empty before any downgrade; there is no live proof or live
config-edit mode in this draft. If actual authority is nonempty or cannot be
verified, retain the named version, credentials and recovery path and block
the downgrade. Neither the public plugin/version nor the live service should
be changed by these commands.
