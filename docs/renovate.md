# Dependency updates: Renovate and Dependabot

Every repository of the factory is kept up to date by **Renovate**, through the hosted
Renovate GitHub app, with **one shared preset**:
[`presets/renovate/default.json`](../presets/renovate/default.json). **Dependabot** is used
only for **security alerts**: it never opens pull requests.

## The rules

| Rule | How the preset applies it |
| --- | --- |
| One shared preset | Every repository extends `github>technocomplex-corp/cro-magnon//presets/renovate/default` |
| Patch and minor updates grouped weekly | Patch, minor, digest and pin updates go into one pull request, `all non-major dependencies` (branch `renovate/all-non-major`) |
| Majors one by one | Each major update gets its own pull request. Packages of one monorepo (for example `@commitlint/*`) stay together, as they must be updated together |
| Weekly schedule | `schedule:weekly`: Renovate opens and updates its pull requests on Monday before 04:00 UTC. Security fixes are not delayed (see below) |
| Images pinned by digest | Container images are pinned as `tag@sha256:...` (`docker:pinDigests`), and GitHub Actions by commit SHA (`helpers:pinGitHubActionDigests`) |
| Charts pinned | Helm charts are pinned to an exact version (see [Charts and digests](#charts-and-digests)) |
| Dependency Dashboard | Enabled: Renovate keeps one `Dependency Dashboard` issue per repository listing pending, scheduled and rate-limited updates. Agents read it |
| Commit prefixes | `fix(deps):` for shipped dependencies, `chore(deps):` for development tooling (see below) |

Renovate pull requests are validated by CI and the preview, then by the owner; Ops does not
review pull requests, and opens an issue if something breaks after a merge (see the product
specification). The preset does not enable automerge.

### Commit prefixes

Pull requests are squash merged, so the pull request title is the commit message, and
semantic-release turns `fix` into a patch release while `chore` releases nothing.

- `fix(deps):` for what ships to production:
  - Argo CD Applications, Helm charts and Helm values, kustomizations, Dockerfiles and
    Compose files (and Kubernetes manifests or Flux resources, where a project turns on
    those managers, which need file patterns);
  - versions annotated with `# renovate:` (for example the Talos and Kubernetes versions of
    the infra repository);
  - production dependencies of language package managers (for example npm `dependencies`,
    Go modules), as defined by Renovate's `config:recommended`.
- `chore(deps):` for everything else, including anything under `.github/`, `.devcontainer/`
  and `.pre-commit-config.yaml` (CI, GitHub Actions, pre-commit hooks), and development
  dependencies (for example npm `devDependencies`).

A grouped pull request that contains at least one shipped dependency is titled `fix(deps):`.

### Charts and digests

Container images are pinned by digest. Helm charts are pinned to an exact version but not by
digest: charts served from an HTTP Helm repository have no digest, and Renovate turns digest
pinning off for charts served from an OCI registry. An exact chart
version is immutable in practice; the images that the chart deploys are pinned by the chart
itself or by an explicit `tag@sha256:...` in the values.

## What Renovate tracks

Beyond the managers that Renovate enables by default (npm, Dockerfiles, Helm charts and
values, GitHub Actions, Terraform, and so on), the preset adds:

- **Argo CD Applications**: the `argocd` manager reads every YAML file under `apps/`
  (`apps/**/*.yaml`), so chart versions (`targetRevision`) of plain Application manifests
  are tracked.
- **pre-commit hooks**: `.pre-commit-config.yaml`.
- **Annotated versions**: any version preceded by a `# renovate:` comment, in YAML, Terraform
  (`.tf`, `.tfvars`, `.hcl`), shell (`.sh`), `.env`, Makefile and Dockerfile files.

### Annotated versions

Put the annotation on the line right above the version, with no blank line in between. The
version line is `<key>: <version>` or `<key> = <version>` (also `:=`, `?=` and `+=` in
Makefiles), quoted or not:

```yaml
# renovate: datasource=github-releases depName=siderolabs/talos
talosVersion: v1.12.0
# renovate: datasource=github-releases depName=kubernetes/kubernetes
kubernetesVersion: "v1.35.0"
```

```hcl
# renovate: datasource=github-releases depName=siderolabs/talos
talos_version = "v1.12.0"
```

`datasource` and `depName` are required. Optional fields follow, in this order:
`packageName`, `versioning`, `registryUrl`, `extractVersion`. See the
[datasource list](https://docs.renovatebot.com/modules/datasource/).

Do not annotate a version that is paired with a checksum (for example a binary downloaded
in CI and checked with `sha256sum`): Renovate would update the version and leave the
checksum stale. Update those by hand.

### In this repository

The Applications of the factory are rendered from a Helm template
([`apps/templates/applications.yaml`](../apps/templates/applications.yaml)), so the `argocd`
manager cannot read their chart versions. [`renovate.json`](../renovate.json) adds two
custom managers on top of the preset:

- the `chart` blocks of [`apps/values.yaml`](../apps/values.yaml) (keys in the order
  `repoURL`, `name`, `version`);
- the `helm install` command of [`docs/bootstrap.md`](bootstrap.md), which must use the same
  Argo CD chart version as `apps/values.yaml`. Both are updated in the same pull request.

It also leaves the gitleaks pre-commit hook to manual updates: it is bumped together with the
gitleaks version and checksum of the `secret-scan` workflow, so local hooks and CI run the
same rules.

The Renovate CLI that CI uses to validate the configuration is pinned in
[`presets/renovate/package.json`](../presets/renovate/package.json).

## Extend the preset in a project

A project generated from the template gets this `renovate.json`; any other repository adds
it at its root:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["github>technocomplex-corp/cro-magnon//presets/renovate/default"]
}
```

- **Follow the preset or pin it.** Without a ref, Renovate reads the preset from `main`, so
  a change to the preset applies everywhere on the next run. To pin a factory release
  instead, append a tag: `...//presets/renovate/default#v1.2.0`. Renovate then proposes
  preset upgrades like any other dependency.
- **Add, do not override.** Put project-specific rules after `extends`. Arrays such as
  `packageRules` and `customManagers` are appended to the preset's, and a later package
  rule wins over an earlier one:

  ```json
  {
    "extends": ["github>technocomplex-corp/cro-magnon//presets/renovate/default"],
    "packageRules": [
      {
        "description": "This tool is only used in tests.",
        "matchPackageNames": ["some-test-tool"],
        "semanticCommitType": "chore"
      }
    ]
  }
  ```

- **Keep the rules.** A project does not change the schedule, the grouping, digest pinning
  or the commit prefixes: change the preset instead, so every repository stays the same.
- **Validate** the result with `renovate-config-validator --strict --no-global renovate.json`
  (see [`presets/renovate/README.md`](../presets/renovate/README.md)).

## Self-hosted Renovate on the forge

Once the repositories live on the forge, the hosted Renovate app, which works only on GitHub, is
replaced by Renovate itself, as a package of the factory (product-spec: Renovate, **Decided**):
the `renovate` Application deploys Renovate's official chart as an hourly CronJob in the
namespace `renovate`, with the defaults in
[`values/renovate/values.yaml`](../values/renovate/values.yaml). It is off by default.

- **Platform**: `forgejo`, through Forgejo's in-cluster Service; `autodiscover` finds every
  repository Renovate's forge account can write to, and onboards it with the shared preset. The
  preset and its rules stay the same; the schedule of the preset decides when pull requests
  change, so the hourly run costs only reading.
- **Secrets**: the Secret `renovate` from the store (`RENOVATE_FORGE_TOKEN`: Renovate's forge
  token; `RENOVATE_GITHUB_COM_TOKEN`: a read-only GitHub token for release notes, and for the
  preset while it is read from GitHub). See [forge.md](forge.md#secrets).
- **Turn it on** once Renovate's forge account exists (step 8 of the
  [migration](product-spec.md#migration-to-the-three-layers)): its token in the store, then
  `applications.renovate.enabled=true`. Security alerts from Dependabot stay on the GitHub
  mirrors as information only.

## Dependabot: security alerts only

Dependabot is limited to **security alerts**, through repository (or organization) settings.
It does not open pull requests:

| Setting (Settings > Code security) | Value |
| --- | --- |
| Dependency graph | Enabled |
| Dependabot alerts | **Enabled** |
| Dependabot security updates | **Disabled**: Renovate opens the fix pull requests |
| Grouped security updates | Disabled |
| Dependabot version updates | Not configured: no repository contains `.github/dependabot.yml` |

Renovate reads the Dependabot alerts of each repository (`vulnerabilityAlerts`, on by
default) and opens a fix pull request for each vulnerable dependency **immediately, outside
the weekly schedule and the group**, with `[SECURITY]` at the end of its title. This needs
the Renovate app to be allowed to read Dependabot alerts, which the hosted app requests at
installation.
