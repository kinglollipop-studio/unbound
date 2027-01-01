# Unbound help skill

`@unbound/opencode-help` registers one native OpenCode skill, `unbound-help`. It answers questions about installing, setting up and using Unbound on Mac, iPhone and iPad from the same feature guides used by the app and the web tutorial.

The skill is small at the top: `skills/unbound-help/SKILL.md` holds the rules, the `unbound://settings/...` page links, and an index of the 48 features. Each feature's steps, success check, fixes and read-only agent notes live in `skills/unbound-help/references/<feature-id>.md`, loaded only when that feature is needed.

All guides and links come from one structured dataset, `data/features.json`. `generate.py` writes `SKILL.md`, every reference, `manifest.json` (package version, OpenCode version pin, facts date and a content hash) and the app's bundled copy at `apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-help-features.json`. `generate.py --check` and the package tests verify the generated files and bundled copy match the dataset; `pack.py` refuses to build when the generated files are out of date.

## Install and remove

Add the exact private tarball path to the server's OpenCode configuration:

```json
{
  "plugins": ["file:/absolute/server/path/unbound-opencode-help-0.1.15.tgz"]
}
```

Reload configuration and check for the active plugin `unbound.help` and skill `unbound-help`. Remove the declaration and reload to remove the skill. The package has no credentials, tools, provider calls, commands or background work. Its settings links only open pages in the Unbound app; they never change a setting.

## Checks

```sh
python3 -IB packages/opencode-help-plugin/generate.py --check
python3 -IB packages/opencode-help-plugin/test_help_package.py
python3 -IB packages/opencode-help-plugin/pack.py --output /path/to/scratch/unbound-opencode-help-0.1.15.tgz
python3 -IB packages/opencode-help-plugin/test_stock_opencode_2_7_0.py \
  --opencode /path/to/stock-opencode-2.7.0 \
  --scratch-dir /path/to/scratch \
  --tarball /path/to/scratch/unbound-opencode-help-0.1.15.tgz
```

The package test validates the dataset, regenerated skill files, tarball determinism, and that every button or label written in bold in the guides still exists in the app's Swift source or resources. The stock test runs OpenCode 2.7.0 in an isolated profile to check discovery, native invocation, reference reads, removal, and ordinary-chat overhead.