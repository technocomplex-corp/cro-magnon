# cro-magnon

`cro-magnon` is the **ai-factory** repository of the AI Factory: a self-hosted software
factory where AI agents build, run and maintain projects on Kubernetes, under human control.

## What the factory is

- **Ops** is the operator agent. It watches the cluster and monitoring, diagnoses incidents,
  opens issues, including the fixes and tuning it proposes, and reviews the pull requests of Dev.
  It never writes code.
- **Dev** is the builder agent. It works on issues, including those of Ops, in isolated
  worktrees, and opens pull requests.
- **The owner** is the human who states needs, reviews and merges.
- **Argo CD is the only deployer.** No agent writes to the cluster outside its own work
  namespaces: every change goes through a pull request, and Argo CD applies what is merged.
- **Git is the source of truth**, and the forge is **GitHub** in v1.

## Repositories

The factory uses two repositories:

| Repository | Role | Visibility |
| --- | --- | --- |
| `cro-magnon` (this one) | **ai-factory**: the generic factory (bootstrap, Argo CD applications, charts, default values, policies, shared presets, project template, docs) | Public |
| `prehistoric-automated-code-factory` | **infra**: everything specific to one installation (cluster creation, instance Helm values, encrypted secrets, domains, internal addresses) | Private |

Nothing instance-specific ever goes into this repository. The infra repository pins this one
by version tag.

## Installation target

A new factory instance installs on an existing Kubernetes cluster in two steps:

1. `helm install argocd`: the only manual installation.
2. `kubectl apply -f bootstrap/root-app.yaml`: Argo CD then deploys everything else,
   including itself.

See [docs/bootstrap.md](docs/bootstrap.md) for the full procedure and the local test.

## The factory command

The owner operates an instance with the `factory` command of its infra repository. Install it
on your machine (bash, git and Docker needed) with the one-line installer, giving your infra
repository:

```sh
curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
  | bash -s -- git@github.com:<org>/<instance-repo>.git
```

Run it again to update. See [docs/factory-command.md](docs/factory-command.md).

## Layout

| Directory | Contents |
| --- | --- |
| [`bootstrap/`](bootstrap/) | The Argo CD root application (app of apps) |
| [`apps/`](apps/) | One Argo CD application per component |
| [`charts/`](charts/) | In-house Helm charts for the factory's own components |
| [`values/`](values/) | Default Helm values, free of instance-specific data |
| [`policies/`](policies/) | Cluster policies that enforce the factory's guardrails |
| [`presets/`](presets/) | Shared presets (Renovate, semantic-release, commitlint) |
| [`template/`](template/) | The Copier template every project is generated from |
| [`install/`](install/) | The one-line installer of the owner's `factory` command |
| [`docs/`](docs/) | Factory documentation, starting with the [product specification](docs/product-spec.md) |
| [`test/`](test/) | Tests of the factory itself (for example the bootstrap) |

## Contributing and security

- [CONTRIBUTING.md](CONTRIBUTING.md): branches, commits and pull requests.
- [AGENTS.md](AGENTS.md): instructions for coding agents.
- [SECURITY.md](SECURITY.md): how to report a vulnerability.

## License

[MIT](LICENSE)
