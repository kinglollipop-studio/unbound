# Publish a tested server update

The Linux feed is separate from the Mac appcast. The Mac download's latest release must stay the latest release.

- `server-v<N>` contains the files for one tested set. `N` keeps increasing, including for security-only releases. Publish this as a **prerelease, not latest**, and never replace its files.
- `server-stable` is a **prerelease, not latest**. Its only two assets are `server-release.json` and `server-release.sig`, copied from the tested set. Replace these last. If a client reads across the replacement, the mismatched signature fails closed and the existing server keeps running. Never move the stable tag to make a different set appear tested.
- The `app_version` field is the oldest shipped Unbound app version verified with this set. The manifest also carries the engine and all starter add-on versions from the pins, short plain-text notes and whether the release contains a security fix. It contains no download or command supplied by a client.

## Test, then sign

1. Build from the reviewed public revision. Stage the exact upstream OpenCode Linux x86-64 and arm64 archives. The packager checks those files and all the in-tree starter add-ons and templates against `setup.sh`. Test actual installation, rollback to the previously published set with its existing database, cancellation and startup recovery on both supported Linux distributions. Don't promote an engine whose on-disk migrations prevent rollback.
2. On the signing machine, run `package_server_release.py --help` for the pinned inputs. Sign there with the **Linux server release key**, never the Mac Sparkle key. Keep the private key off CI and out of Git. The only canonical copy of the public trust root in Git is [`unbound-server-release-key.pem`](../../../apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-server-release-key.pem), bundled by the app and copied by the Git installer. A build without that file cannot offer a server update.
3. Review the notes, target versions, assets and signature, then run the checked-in publisher:

   ```sh
   python3 -IB deploy/opencode/first-server/publish-server-release.py <staging-directory>
   ```

   It verifies the staged signature and checksums against the shipped public key, and publishes the full set to `server-v<N>` with `--prerelease --latest=false`. It then puts only the signed index pair on `server-stable`, also as a non-latest prerelease. It checks that GitHub's latest release and its assets did not change. Never publish with a test key or test manifest.

   If publication fails after creating `server-v<N>`, don't move or overwrite it. Fix the cause, prepare and sign the reviewed set with sequence `N+1`, and run the publisher again. It can repair a partially uploaded `server-stable` by replacing the index pair; it refuses extra assets or incorrect release flags.

## Change or recover the signing key

On the signing machine, `create-server-release-key.sh` creates a private key in an existing owner-only directory and prints its public key. It refuses to overwrite. To rotate without an app or server reinstall, keep the shipped public root. Use `sign-server-release.sh rotate` on the current key to sign the successor public key for the next generation. The manifest carries the complete ordered chain in `key_chain`, and the **successor** signs the manifest. The updater refuses to go back to an older generation after installing a verified release with the new key. Keep every transition when producing later manifests.

If the current signing key is lost or revoked and a successor wasn't signed, it cannot be recovered through the feed. Ship the new public key in a freshly verified app build and a reviewed source checkout. Administrators verify that checkout and run this once from their original `unbound` clone, when OpenCode is idle:

```sh
git pull --ff-only && bash deploy/opencode/first-server/setup.sh update-pinned
```

This deliberately replaces the old trust root without lowering the installed release sequence. A network download cannot perform that replacement.
