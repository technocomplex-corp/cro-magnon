# template

The single [Copier](https://copier.readthedocs.io/) template every project is generated from.
The questions are in [`copier.yml`](../copier.yml), at the root because Copier looks for it
there; the generated files are in [`project/`](project/).

## Create a project

```sh
uvx copier copy gh:technocomplex-corp/cro-magnon my-project
```

Copier uses the latest release of this repository. The same command on an existing repository
adds the missing files, and asks before overwriting one.

## Update a project

```sh
cd my-project && uvx copier update
```

It applies what changed in the template since the version recorded in `.copier-answers.yml`,
and keeps the project's own changes. `README.md`, `LICENSE`, `docs/runbook.md`,
`.gitignore` and `chart/values.yaml` are written once and never touched again.

## What a project gets

| File | Role |
| --- | --- |
| `chart/` | Helm chart: Deployment, Service, optional Ingress and volume. Non-root, read-only filesystem, no ServiceAccount token |
| `chart/templates/alerts.yaml` | Default alert rules (VMRule): a container in CrashLoopBackOff, no available replica, too many HTTP 5xx through the ingress (with an ingress host), a volume almost full (with persistence). Thresholds under `alerts` in `chart/values.yaml`; see [docs/monitoring.md](../docs/monitoring.md) |
| `chart/templates/externalsecrets.yaml` | Secrets from the factory's secret store: one ExternalSecret per entry of `externalSecrets` in `chart/values.yaml`, none by default; see [docs/secrets.md](../docs/secrets.md#for-a-project) |
| `factory.yaml` | Contract of the project: identity, health, published artifacts |
| `.forgejo/workflows/checks.yaml` | Runs on the forge and calls [`project-checks`](../.forgejo/workflows/project-checks.yaml) from ai-factory's public GitHub mirror (the forge finds a reusable workflow of another repository only when it is public), at one commit given twice (`uses:` and `factory-ref`): title, secret scan, template, chart, image build |
| `.github/workflows/release.yaml` | Calls [`project-release`](../.github/workflows/project-release.yaml): refuses a commit whose checks have not passed; SemVer version, image and chart on GHCR, GitHub release. The Dockerfile receives the version as the build argument `VERSION`, if it declares it. Not run yet: Forgejo reads `.forgejo/workflows/` only, and on the GitHub mirror its gate finds no checks (they run on the forge). Releases wait for the release job on the forge, with a token that the workflows of a branch cannot read |
| `README.md`, `LICENSE` | Presentation, with a status badge; the license is chosen at creation, none by default |
| `.github/` (other files) | Contribution guide, security policy, issue and pull request templates |
| `AGENTS.md`, `docs/runbook.md` | Rules for agents, operation |
| `renovate.json` | Extends the shared preset |

The source code goes in `src/`, so that the root stays readable.

`project-checks` also runs [`check.sh`](check.sh), which fails when a required file is missing,
the template version is not recorded, a workflow does not call the shared one, or the names
differ. It warns when a newer template exists. It does not compare the chart: adapting it is
expected.

The workflows are called at a fixed commit, so a change here reaches a project only through a
pull request.

A project made of third-party images (`builds_image: false`) keeps the same workflows. Copier
asks for the image and its tag, written into `chart/values.yaml` with a Renovate comment: the
tag is always set, because the chart's own version is not a tag of that image. For several
images, replace the manifests of `chart/templates/` with your own.

Not generated yet, compared with the product specification: `CHANGELOG.md` (the notes are in
the GitHub releases), `monitoring/` (the default alerts are in the chart; no dashboards yet),
`CODEOWNERS`, and the `dev` environment with its `sha-<short>` images.

## Test

`test/template/render.sh` generates projects and validates them. It needs copier, helm and
kubeconform, and runs on every pull request that changes the template.
