# Renovate preset

Shared [Renovate](https://docs.renovatebot.com/) preset of the factory:
[`default.json`](default.json). Every repository extends it:

```json
{
  "extends": ["github>technocomplex-corp/cro-magnon//presets/renovate/default"]
}
```

The rules it applies, how a project extends it, and how Dependabot is limited to security
alerts are described in [docs/renovate.md](../../docs/renovate.md).

## Validate it locally

[`package.json`](package.json) pins the Renovate CLI used by the `renovate-config` workflow.
Renovate updates it like any other dependency.

```sh
npm ci --prefix presets/renovate --ignore-scripts
npm rebuild --prefix presets/renovate re2   # Renovate's regular expression engine
presets/renovate/node_modules/.bin/renovate-config-validator --strict --no-global \
  presets/renovate/default.json renovate.json
```

## Dry run

To see what Renovate detects in a checkout, without the preset being on `main` yet, inline
the preset in a scratch copy of the repository and run Renovate on the local platform:

```sh
LOG_LEVEL=debug presets/renovate/node_modules/.bin/renovate --platform=local --dry-run=lookup
```

The `packageFiles with updates` entry of the log lists every dependency found, with its
current version and proposed updates. Set `GITHUB_COM_TOKEN` to a read-only GitHub token to
avoid GitHub API rate limits.
