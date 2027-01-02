# Contributing

Bug reports, feature suggestions and discussion are welcome. Please do not open a code pull request until maintainers have agreed to review it and the written contribution terms are in place.

1. Look for an existing issue before opening a new one. Explain the task you were trying to do or the problem you can reproduce.
2. Use a disposable workspace and invented data. Redact credentials, pairing links, transcripts, device or account identifiers, and private server addresses and file paths. Use [private security reporting](SECURITY.md#report-a-vulnerability-privately) for vulnerabilities.
3. If a maintainer invites a patch, keep it small. Add a focused test or explain how to verify it. Disclose the origin of any material you did not create and preserve its notices. Do not include generated builds, signing material, captures of real sessions, or third-party assets without a documented grant.

## Contribution rights

The public project code stays under [AGPL-3.0-only](LICENSE). Before an outside code contribution can be merged, maintainers must obtain and record written permission from the contributor and any other necessary rightsholders for both Apple App Store distribution (including TestFlight) and sublicensing or relicensing the contribution. An AGPL contribution, a sign-off or a DCO is not a substitute for those separate permissions. Maintainers will provide the terms after legal review. Until then, outside code is not merged. This is not an announcement of App Store availability or approval.

## Checks

Use the [source build instructions](docs/build-the-app.md) and [bundled plugin checks](docs/build-the-app.md#check-the-bundled-plugins-and-notices). Report the checks you ran, what passed and what you could not verify. Public GitHub Actions run unsigned Apple builds, the Mac unit suite, offline Linux tests and a privacy check. No submission runs on personal infrastructure. Workflows from outside contributors need a maintainer’s approval before they can run. Approval to run checks is not approval to merge. Use your GitHub noreply address in this repository (see [GitHub email privacy](https://docs.github.com/en/account-and-profile/how-tos/email-preferences/blocking-command-line-pushes-that-expose-your-personal-email-address)). Review names, branch names, commit messages and pull request text before pushing: a failing check cannot make already public information private. Maintainers review the exact source before running release checks in an isolated environment.

**Contribution contact:** [Project contact](SECURITY.md#project-contact)

See the [code of conduct](CODE_OF_CONDUCT.md) for how to participate and report conduct concerns.
