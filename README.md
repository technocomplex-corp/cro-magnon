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
- **Git is the source of truth**. The forge is a self-hosted Forgejo installed by the factory
  itself; GitHub is its push mirror, where this repository is public (see the
  [product specification](docs/product-spec.md#forge)). Until the migration, the forge is still
  GitHub.

## Repositories

The factory is split into three layers, each in its own repository
([architecture](docs/product-spec.md#architecture-three-layers)):

| Repository | Layer and role | Visibility |
| --- | --- | --- |
| `cro-magnon` (this one) | **ai-factory**, the factory layer: Helm packages, Argo CD applications, default values, policies, shared presets, project template, the factory command (`technocomplex`), docs | Public |
| `prehistoric-automated-code-factory` | **instance**, the instance layer: one file, `factory.yaml`, with what is that installation's own (domain, version, enabled packages, sizes, secret store, mirror and backup targets); projects are not listed there, they declare themselves | Private |
| `lascaux-hq` | **cluster**, the cluster layer of the owner's installation: creates the VM and the Kubernetes cluster with Ansible, run through a justfile, up to a Kubernetes API that answers; specific to the owner's infrastructure, with no command of its own (every user brings their own cluster) | Private |

Nothing instance-specific ever goes into this repository. The instance repository pins this one
by version tag. Until the migration is done, the instance repository is still the former
`infra` repository, with its Helm values files and SOPS-encrypted secrets.
Secrets live in Infisical, read by External Secrets; none is in Git, even encrypted
([secrets](docs/product-spec.md#secrets)).

## Installation target

A new factory instance installs on an existing Kubernetes cluster in two steps:

1. `helm install argocd`: the only manual installation.
2. `kubectl apply -f bootstrap/root-app.yaml`: Argo CD then deploys everything else,
   including itself.

See [docs/bootstrap.md](docs/bootstrap.md) for the full procedure and the local test.
`technocomplex install` automates these steps today, idempotently (see below). With the next
steps of the migration, it asks for the secret store credentials and installs External Secrets,
Argo CD and then the forge, before Argo CD deploys the rest
([install and recovery](docs/product-spec.md#install-and-recovery)).

## The factory command

The owner operates an instance with `technocomplex`, the factory command, in
[`technocomplex/`](technocomplex/): generic, managing the factory only, on any Kubernetes cluster
([scope and subcommands](docs/product-spec.md#the-factory-command)). It replaces the `factory`
command of the instance repository. Install it on your machine (bash, git and Docker needed)
with the one-line installer, which clones this repository and writes the command's config file,
naming your instance and your cluster:

```sh
curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
  | bash -s -- --instance-file ~/src/<instance-repo>/factory.yaml --context <context>
technocomplex doctor
technocomplex install --dry-run
technocomplex status        # the factory and its forge in a few lines
technocomplex forge init    # the forge's secrets and tokens, once the forge is turned on
```

Run the installer again, or `technocomplex update`, to update it. See
[docs/factory-command.md](docs/factory-command.md).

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
| [`technocomplex/`](technocomplex/) | The factory command, `technocomplex`, and its toolbox image |
| [`install/`](install/) | The one-line installer of `technocomplex` |
| [`docs/`](docs/) | Factory documentation, starting with the [product specification](docs/product-spec.md) |
| [`test/`](test/) | Tests of the factory itself (for example the bootstrap) |

## Contributing and security

- [CONTRIBUTING.md](CONTRIBUTING.md): branches, commits and pull requests.
- [AGENTS.md](AGENTS.md): instructions for coding agents.
- [SECURITY.md](SECURITY.md): how to report a vulnerability.

## License

[MIT](LICENSE)
