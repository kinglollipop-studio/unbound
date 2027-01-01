# Working on Unbound

Use stock OpenCode's own feature first, then a supported OpenCode plugin, then the app. Do not replace OpenCode's runtime, APIs or permissions. Read [the product boundaries](docs/opencode-ownership.md). For the Apple client, start in `apple/UnboundApp/Direct` and `apple/OpenCodeKit`.

## Before sharing a change

- Start with a clean clone of this repository and branch from `main`. Never retarget an old checkout, import its Git refs, merge unrelated history or push a mirror. If borrowing an existing change, review the diff privately, reapply only public-safe changes and write new commit messages.
- Use your GitHub-provided noreply address for both author and committer (`git config --local user.email`). Review every outgoing commit, including merge messages, names and email addresses. Use descriptive branch names and PR titles; review links, body, comments and logs as material you are publishing, not private notes.
- Use invented fixture data and reserved example domains. Keep personal server addresses, account and device identifiers, work logs, private repository and conversation links, build profiles, credentials, release keys, signing and rollback material, screenshots, transcripts and evidence out of Git and public PRs. Report vulnerabilities through [private security reporting](SECURITY.md#report-a-vulnerability-privately).
- Use focused tests and the relevant hosted checks. Report what ran and what was not tested. Never send PR code to a personal runner or use production accounts or devices as fixtures. Run signing, distribution and privileged end-to-end checks separately, only from reviewed revisions with authorization.
- Follow [the contribution rules](CONTRIBUTING.md). Do not push directly to `main`, bypass required checks or merge outside contributions without the required rights.

## Review guidance

Flag disclosures in code, commit and PR text, unsafe event handling, new actions not pinned to a full commit, privileged jobs, or attempts to run public code on personal infrastructure. Reviews must not paste private details or full secret matches. Require a maintainer to review changes to workflow permissions, runner labels, scanning policy, signing, distribution or update feeds.
