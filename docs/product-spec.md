# AI Factory: technical architecture (product specification)

A context brief for building a self-hosted AI factory: a Kubernetes cluster where an Ops agent
watches, a Dev agent builds, a GitOps tool deploys, and where the factory and some projects are
published on a public Git host. Nothing is frozen: this brief will be reworked. It stays
generic: anything specific to one installation (hypervisor, cluster creation, network, keys,
accounts) belongs in the instance specification, which lives in the private instance
repository.

This document is the product specification, and its only source (**Decided**, owner,
2026-12-22): change it through a pull request. In this repository, `ai-factory` is the role of
`cro-magnon`, and `instance` is the role of the private repository that configures one
installation (see [Architecture: three layers](#architecture-three-layers)). The instance
repository used to be called the `infra` repository, and other documents still use that name
until they are updated: both names mean the same repository.

## Contents

- [How to read this brief](#how-to-read-this-brief)
- [Goal and principles](#goal-and-principles)
- [Overview](#overview)
- [Technical foundation](#technical-foundation)
- [Architecture: three layers](#architecture-three-layers)
- [The factory command](#the-factory-command)
- [Install and recovery](#install-and-recovery)
- [Forge](#forge)
- [Components](#components)
- [Ops and Dev agents](#ops-and-dev-agents)
- [Workflows](#workflows)
- [Repository template and factory.yaml](#repository-template-and-factoryyaml)
- [Repository standard and releases](#repository-standard-and-releases)
- [Public publication and backup](#public-publication-and-backup)
- [v1 and target](#v1-and-target)
- [Prerequisites and success criteria](#prerequisites-and-success-criteria)
- [Build plan](#build-plan)
- [Migration to the three layers](#migration-to-the-three-layers)
- [Open questions](#open-questions)
- [Sources](#sources)

## How to read this brief

This brief describes a direction, not a contract. Every choice carries a status:

| Status | Meaning | What a coding agent does |
| --- | --- | --- |
| **Decided** | Direction chosen by the owner, open to revision | Apply it; report it if it causes a problem instead of working around it |
| **Proposed** | Suggestion not yet validated | Use it as the default, but say so and propose an alternative if a better one exists |
| **Open** | Not decided yet | Ask the owner before building on it |

Working rules:

- **v1 first**: build clean but simple; a shortcut is acceptable if it is reversible (see
  [v1 and target](#v1-and-target)).
- **Everything in Git**: no configuration is applied by hand on the cluster; everything goes
  through the repository and Argo CD.
- **Public versus private**: never write a secret, an internal address or a value specific to
  one installation in the public `ai-factory` repository.
- **English in repositories**: everything written in a repository is in English (code, comments,
  commit messages, pull request titles, docs, `AGENTS.md`, incident reports). Conversations with the
  agents may be in any language.
- **Small steps**: one phase of the plan at a time, each deployable and testable on its own.
- **Keep this brief up to date** when a decision changes, or propose to the owner to do so.

Names: **Ops** is the operator agent (Hermes Agent), **Dev** is the builder agent (Orca
server), and **the owner** is the human who states needs, validates and merges.

## Goal and principles

Goal: a self-hosted software factory where agents develop, watch and maintain projects, under
human control, ready to scale later. The factory itself is an open source project published on
a public Git host, like the projects it produces (repositories, images, games, websites).

Principles (**Decided**):

1. **Git is the source of truth**: every change goes through a pull request, including a
   parameter change in production.
2. **Only the GitOps tool deploys**: no agent has write access to the cluster outside its own
   work namespaces, except the Ops emergency mode, validated by the owner (see
   [Workflows](#workflows)).
3. **Separation of roles**: Ops observes and proposes, Dev builds, the owner validates.
4. **Standardized repositories**: every repository follows a template and declares its contract
   in `factory.yaml`.
5. **Publication from the start**: it is a building block of phase 1, not an option. Backup is
   part of the target, but not a priority in v1 (**Decided**, owner, 2026-12-22), with one
   exception since the forge moved into the cluster: the forge is backed up daily from v1
   (**Decided**, owner, 2026-12-23). See
   [Public publication and backup](#public-publication-and-backup).
6. **Clean, with reversible shortcuts**: redundancy, advanced security and heavy tooling come
   after v1, without a rewrite.

## Overview

Agents write only through pull requests on the forge, a Forgejo package of the factory that
runs in the cluster (**Decided**, owner, 2026-12-23, see [Forge](#forge)); Argo CD is the only
deployer. What leaves the cluster takes two paths: the mirror to GitHub, where public
repositories are simply public, and the daily encrypted dump of the forge to off-site object
storage.

```mermaid
flowchart LR
    owner(["Owner"])

    subgraph cluster["Kubernetes cluster"]
        subgraph forge["Forge (Forgejo package)"]
            repos["Repositories: ai-factory, instance, cluster, projects"]
            prs["Issues and pull requests"]
        end
        ops["Ops agent (Hermes Agent)"]
        dev["Dev agent (Orca server)"]
        argocd["Argo CD (only deployer)"]
        monitoring["Monitoring (VictoriaMetrics, VictoriaLogs, Grafana)"]
        workloads["Workloads: dev and prod namespaces"]
    end

    subgraph outside["Outside the cluster"]
        mirror["GitHub mirror: private and public repositories"]
        backup[("Daily encrypted forge dump (off-site object storage)")]
    end

    owner -- "needs, reviews, merges" --> prs
    ops -- "issues only" --> prs
    dev -- "issues and pull requests only" --> prs
    prs -- "merge" --> repos
    repos -- "Argo CD reads Git" --> argocd
    argocd -- "deploys" --> workloads
    workloads -- "metrics and logs" --> monitoring
    monitoring -- "alerts" --> ops
    ops -- "notifications" --> owner
    repos -- "mirror" --> mirror
    forge -- "daily dump" --> backup
```

Dev runs outside the cluster in v1 (see [Build plan](#build-plan)); the diagram shows the
target.

## Technical foundation

The factory runs on Kubernetes (**Decided**): a single declarative API, native GitOps and
fine-grained permissions per agent. It installs on any existing Kubernetes cluster and knows
nothing about how that cluster was created (**Decided**, owner, 2026-12-23).

| Layer | Choice | Status |
| --- | --- | --- |
| Cluster | Any Kubernetes cluster that answers; Talos Linux recommended (immutable, driven by API), created outside the factory (see [Architecture: three layers](#architecture-three-layers)) | **Decided** |
| Deployment | Argo CD as "app of apps", one Application per package | **Decided** (owner, 2026-12-23) |
| Packaging | Official charts for third-party tools plus our own values; in-house Helm charts only for our own building blocks (Ops and Dev) | **Proposed** |
| Policies | Kyverno (or OPA Gatekeeper) to enforce the guardrails on the cluster side | **Proposed** |

**No single umbrella Helm chart** (**Decided**, owner, 2026-12-23): the factory assembles tools
that already have their chart. An umbrella chart nests the values, handles CRDs and installation
order poorly, and ties the fate of all components together. Argo CD deploys one Application per
package, ordered by sync waves (CRDs and cert-manager, then the factory tools, then the agents).

`ai-factory` is a monorepo (**Decided**): the factory code, the factory command (`technocomplex`),
shared presets (`presets/`) and the project template (`template/`, generated with Copier, which can
also update existing projects). It carries a single version for the whole factory.

## Architecture: three layers

The factory is split into three layers, each in its own repository, each knowing only the layer
below it through a small contract (**Decided**, owner, 2026-12-23, for all three layers). This
replaces the former `infra` repository, which held everything about one installation, from the
hypervisor to the Helm values.

```mermaid
flowchart TB
    subgraph cluster_layer["1. Cluster layer: outside the factory, each user's own"]
        ansible["Owner's installation: cluster repository (private), Ansible through a justfile"]
        k8s["A Kubernetes API that answers, and its kubeconfig"]
    end
    subgraph factory_layer["2. Factory layer: ai-factory (public)"]
        cmd["technocomplex command: install, status, upgrade, backup, restore"]
        packages["Helm packages: Argo CD, forge, monitoring, secret stores, Ops, Dev, ..."]
    end
    subgraph instance_layer["3. Instance layer: instance repository (private)"]
        config["factory.yaml: the configuration of one installation"]
    end
    subgraph projects_layer["Projects (forge repositories with a chart)"]
        project["Each project declares itself"]
    end
    ansible --> k8s
    k8s -- "kubeconfig" --> cmd
    config -- "read and validated by" --> cmd
    cmd -- "installs External Secrets, Argo CD and the forge" --> packages
    config -- "Argo CD renders the packages from it" --> packages
    project -- "found by an ApplicationSet" --> packages
```

| Layer | What it does | Where | Tool | Status |
| --- | --- | --- | --- | --- |
| 1. Cluster | Creates the machines and the Kubernetes cluster, up to a Kubernetes API that answers; upgrades the node OS and Kubernetes | Outside the factory: each user brings their own cluster, created however they like. For the owner's installation, a private **cluster repository**, specific to the owner's infrastructure | For the owner's installation: Ansible, stateless, run from the owner's desktop or laptop on the LAN or the VPN through a justfile, whose recipes run the playbooks in a pinned toolbox container; Docker and just as the only prerequisites; no command of its own | **Decided** (owner, 2026-12-23; justfile and no command, owner, 2026-12-26) |
| 2. Factory | An aggregation of Helm packages (Argo CD, the forge, monitoring, secret stores, Ops, Dev, ...) plus the cluster configuration the factory manages (namespaces, policies, storage class, ingress); installs on any existing Kubernetes cluster | `ai-factory` (public): charts, Argo CD applications, default values, the `technocomplex` command | The `technocomplex` command for what must exist before Argo CD; Argo CD for everything else | **Decided** (owner, 2026-12-23; name `technocomplex`, owner, 2026-12-26) |
| 3. Instance | The configuration of one installation, in a single file, `factory.yaml`: what is the installation's own, everything else from the factory's defaults | A private **instance repository** per installation | Git, read and validated by the `technocomplex` command, read by Argo CD | **Decided** (owner, 2026-12-23; name `technocomplex`, owner, 2026-12-26) |

**Contract between the cluster and the factory** (**Proposed**): the cluster layer hands over a
kubeconfig with cluster-admin rights and a cluster whose nodes are Ready with a working network
(CNI). Everything above that (storage class, ingress controller, cert-manager, policies) is a
factory package. A setting that only the cluster can provide, such as the Pod Security level of
the node OS or an extra disk for media, is the cluster layer's job and is named in the instance
specification. The factory never calls the hypervisor or the node OS API.

**Contract between the factory and the instance** (**Decided**, owner, 2026-12-23): the
instance is a single file, `factory.yaml`, at the root of the instance repository, with a schema
that `ai-factory` ships and the `technocomplex` command validates. The factory ships sensible
defaults for every package; the instance sets only what is its own. There are no long Helm values
files in the instance repository. The instance does not list the projects: they declare themselves
(see [Projects declare themselves](#projects-declare-themselves)). It replaces the [values
contract](values-contract.md), which applies until the [migration](#migration-to-the-three-layers).

### Instance configuration: factory.yaml

What the file holds (**Decided**, owner, 2026-12-23): the domain, the `ai-factory` version, the
enabled packages, the sizes, the Infisical project of each scope, the mirror target and the off-site backup
bucket. The exact field names and the schema are **Proposed**. It is not the project contract of
the same name ([factory.yaml of a project](#repository-template-and-factoryyaml)): `kind` tells
them apart.

```yaml
# factory.yaml at the root of an instance repository (format Proposed)
apiVersion: ai-factory/v1
kind: Instance
factory:
  version: v1.4.0            # ai-factory tag; Renovate opens the pull request that moves it
domain: example.com          # each service gets a flat subdomain of it, e.g. argocd-factory.example.com
size: small                  # default size of every package: small, medium or large
packages:                    # enabled packages, on the factory's defaults; absent means off
  forge: {}
  monitoring: {size: medium} # a size per package overrides the default
  grafana-mcp: {}
  renovate: {}
secrets:
  infisical:
    host: https://eu.infisical.com
    projects:                # Infisical project slug per scope the cluster reads; no slug, no store
      platform: platform-abc123
      projects: projects-abc123
mirror:
  github: example-org        # GitHub organization that receives the mirrors
backup:
  bucket: example-forge-backup   # off-site bucket of the forge dump (R2 by default)
sso:                         # single sign-on through Cloudflare Access (Proposed fields); each
                             # tool turns it on in its package, its client in Infisical
  cloudflareAccess:
    teamDomain: example.cloudflareaccess.com   # Zero Trust team domain
  admin: <subject>           # Cloudflare Access user ID of the owner, given the admin role in each tool
```

Rules (**Proposed**):

- **Validation**: the schema is a JSON Schema in `ai-factory`, versioned with it. `technocomplex
  doctor` and `technocomplex install` validate the file against the schema of the pinned version,
  the pull request check of the instance repository runs the same validation, and the root chart
  carries the schema as its `values.schema.json`, so Argo CD refuses an invalid file too.
- **Defaults and sizes**: each package has its defaults in `ai-factory`, with one preset per
  size (requests, limits, retention, volume sizes); the instance picks a size, not numbers.
- **How Argo CD reads it**: `technocomplex install` applies one ApplicationSet whose Git files
  generator reads `factory.yaml` from the instance repository. It renders the root application
  of `ai-factory` at the tag `factory.version`, with `factory.yaml` as its only values file; the
  root application renders one Application per enabled package. So merging a change to
  `factory.yaml`, the version included, is the deployment, and nothing else in the instance
  repository is read by Argo CD.
- **Escape hatch**: a package may take a few inline Helm values under
  `packages.<name>.values` for what the schema does not cover yet. A value that more than one
  instance needs, or that stays, becomes a schema field in `ai-factory` instead.
- **Secrets are not in it**: `factory.yaml` holds only names and references; every value that
  is a secret, and the single sign-on client of each tool, lives in Infisical
  (see [Secrets](#secrets)).
- **What depends on the cluster**: a package setting that depends on the node OS (the host path
  of local volumes, for example) is a schema field whose default suits the recommended node OS
  (Talos); what only the cluster can provide (an extra disk, the Pod Security level) stays in the
  cluster repository.

### Projects declare themselves

The instance does not list projects (**Decided**, owner, 2026-12-23). A forge repository that
contains a chart is a project, and Argo CD deploys it: an ApplicationSet of `ai-factory`, with
the SCM provider generator on the forge, finds every repository of the organization that
contains a chart and creates its Applications. Adding a project is creating its repository from
the template; removing it is archiving or deleting the repository.

Details (**Proposed**):

- **Filter**: a repository is a project when it has `chart/Chart.yaml` and a `factory.yaml` of
  `kind: Project` at its root: the SCM provider generator keeps the repositories with both files,
  and a Git files generator combined with it reads `factory.yaml` and keeps only
  `kind: Project`, so the instance and cluster repositories are never deployed. The SCM provider
  generator of Argo CD for Gitea also serves Forgejo, whose API is compatible: to check at
  implementation.
- **Applications**: one per environment listed in the project's `factory.yaml`, in the
  namespace `<project>-<environment>` unless the project's `factory.yaml` names its namespace
  (so that a project that already runs keeps its namespace and its data), with the chart of the repository and its
  `chart/values-<environment>.yaml`. The ApplicationSet passes `global.domain` and
  `global.environment` from the instance, so a project names no instance detail and may be
  public.
- **Production pin**: `dev` follows `main`; `prod` follows the version pinned in the project
  repository (`deploy/prod.yaml`), which a Renovate pull request moves after a release and the
  owner merges. This replaces the Renovate pull request in the instance repository.
- **Guardrails**: the project Applications run in an Argo CD project that allows namespaced
  resources only, in the project's own namespaces; Kyverno enforces the same. Only the owner can
  create a repository in the organization (the agents' accounts have a repository limit of 0),
  so a project is deployed only once the owner has created it.
- **Secrets of a project**: its chart declares its `ExternalSecret` manifests, read from the
  store of the projects' scope ([Secrets](#secrets)); the instance holds nothing for it.

### Repositories

| Repository | Role | Visibility | Hosted on | Status |
| --- | --- | --- | --- | --- |
| `ai-factory` (`cro-magnon`) | Factory layer: charts, Argo CD applications (`apps/`), root application (`bootstrap/`), default values (`values/`), Kyverno policies (`policies/`), shared presets (`presets/`), Copier template (`template/`), the `technocomplex` command, docs | Public | The forge, mirrored to GitHub, where it stays publicly visible | **Decided** (owner, 2026-12-23; name `technocomplex`, owner, 2026-12-26) |
| Instance repository | Instance layer: `factory.yaml`, its docs (instance specification, runbooks) and its issues (incidents, Ops findings) | Private | The forge, mirrored to a private GitHub repository | **Decided** (owner, 2026-12-23) |
| Cluster repository | Cluster layer of the owner's installation: hypervisor and node OS automation (for example Proxmox and Talos), specific to the owner's infrastructure and never generic, run through a justfile; its credentials (node OS secrets, kubeconfig) live in the secret store, not in Git | Private | The forge, mirrored to a private GitHub repository | **Decided** (owner, 2026-12-23) |
| Projects | One repository per project, from the template | Private or public | The forge, mirrored to GitHub (public once published) | **Decided** (owner, 2026-12-23) |

All repositories, the factory's own included, live on the forge in the cluster (**Decided**,
owner, 2026-12-23). The chicken-and-egg problem this raises (the forge holds the configuration
that installs the forge) is solved by the [recovery sequence](#recovery): the `technocomplex`
command reads the instance configuration from a local clone or from the GitHub mirror, never from
the forge it is about to install.

**Agents do not merge on the factory** (**Decided**): `ai-factory`, the instance repository and
the cluster repository define their own guardrails, so only the owner merges there. Ops may open
issues there, and Dev issues and pull requests (**Decided**), for example a factory fix after a
production incident. Ops findings about an instance go to the instance repository (see
[Ops and Dev agents](#ops-and-dev-agents)).

Superseded (owner, 2026-12-23): the factory "has 2 fixed repositories, hosted outside the
cluster so that Argo CD reads them directly"; GitHub as the forge of v1; Forgejo "for projects
only, never the factory"; the instance repository holding cluster creation (Proxmox, Talos), Helm
values files per package, Kubernetes manifests, the list of projects and SOPS-encrypted secrets.
The cluster creation code moves to the cluster repository, the `factory` command (renamed
`technocomplex`) and the generic pieces move from the instance repository to `ai-factory`, and
the rest becomes `factory.yaml` or is removed (see [Migration](#migration-to-the-three-layers)).

## The factory command

The factory command is `technocomplex` (**Decided**, owner, 2026-12-26; it replaces the name
`factory`). It is the single entry point of the owner for the factory layer (**Decided**, owner,
2026-12-23): it installs, inspects, upgrades, backs up and restores a factory on any existing
Kubernetes cluster. It manages the factory only (**Decided**, owner, 2026-12-26): it does **not**
create, upgrade or destroy the cluster, and has no subcommand for it.

**The cluster layer has no command** (**Decided**, owner, 2026-12-26): each user of the factory
brings their own cluster, created however they like. The owner's cluster repository is Ansible
specific to the owner's infrastructure, run through a justfile whose recipes run the playbooks
in a pinned toolbox container, with Docker and just as the only prerequisites. The cluster code
never becomes generic, and `ai-factory` ships nothing for it.

It is generic and lives in `ai-factory` (**Decided**, owner, 2026-12-23 and 2026-12-26),
versioned with the factory: nothing in it is specific to one installation, which is described
only by its `factory.yaml`. It keeps today's constraints (**Decided**): runs from the owner's
desktop or laptop, on the LAN or the VPN only; Docker is the only prerequisite besides bash and
git, every tool (kubectl, helm, restic, yq, the Infisical CLI) runs in a toolbox image built
locally; stateless: it reads the real state from the cluster and the configuration on every run.
There are no user-defined custom commands, and no extension point for them (**Decided**, owner,
2026-12-26).

**Configuration** (**Decided**, owner, 2026-12-26: a config file, `--config`, every parameter
overridable as an argument; location, keys and argument names **Proposed**): the command reads
a config file of its own, `${XDG_CONFIG_HOME:-$HOME/.config}/technocomplex/config.yaml` by
default, or the file given with `--config <path>`. `--config` names this file, not
`factory.yaml`, which the file points at. It holds nothing secret:

```yaml
instance:
  file: ~/src/instance/factory.yaml           # in a local clone of the instance repository
  repositories:                               # when there is no local clone
    - https://forge.example.com/org/instance.git
    - https://github.com/example/instance.git  # GitHub mirror, when the forge is down
kubeconfig: ~/.kube/config
context: example
```

Every parameter of the file can be overridden by a matching argument
(`--instance-file`, `--kubeconfig`, `--context`, ...); an argument wins over the file, and the
file over the command's defaults. So the command runs with no config file at all when every
parameter it needs is given as an argument. The one-line installer writes a first config file
when none exists.

Inputs (**Proposed**, except the Infisical credentials, **Decided**, owner, 2026-12-23, and the
configuration above): a
kubeconfig (from the cluster layer, whatever created it); the instance's `factory.yaml`, from
the local clone the configuration names, or cloned on the fly from the forge or, when the forge
is down, from its GitHub mirror; and, for `install` and `restore-forge` only, the credentials of
the cluster's Infisical machine identity, which the command asks for at a prompt that does not
echo them (the owner pastes them from the password manager) and never writes to disk. Which
`ai-factory` version runs is the one `factory.yaml` pins: the command checks out that tag before
it acts, so that the installed packages and the command agree.

Subcommands (**Proposed**; the scope, the factory only, is **Decided**, owner, 2026-12-26):

| Subcommand | What it does |
| --- | --- |
| `technocomplex doctor` | Checks the machine (bash, git, Docker) and the configuration, validates `factory.yaml` against its schema, checks whether the Kubernetes API and Infisical answer; changes nothing |
| `technocomplex validate` | Validates `factory.yaml` against the schema of the pinned version; the same check runs on the instance repository's pull requests |
| `technocomplex install` | Installs the factory on a cluster: the Infisical credentials Secret, External Secrets, Argo CD, then the forge, restored when a dump exists, then hands everything else to Argo CD ([sequence](#install)). Idempotent: a second run changes only what is missing |
| `technocomplex status` | Health of the factory: Argo CD Applications, forge, mirrors, age of the last backup of each service, pinned and latest `ai-factory` versions |
| `technocomplex upgrade` | Runs the steps of a new `ai-factory` version that Argo CD cannot do alone (a migration named in the release notes), after the pull request that moves the pin is merged; does nothing when the version has none. The version itself changes only through that pull request: a merged pull request is the deployment |
| `technocomplex backup` | Starts a forge backup now and lists the last snapshots |
| `technocomplex rollback <service>` | Puts back a stateful service's copy taken before its last upgrade, then its previous version, Argo CD's automatic sync held; `--dry-run`; refuses without that copy ([an upgrade that goes wrong](#recovery); **Decided**, owner, 2026-12-28, and implemented) |
| `technocomplex restore-forge` | Restores the forge from a snapshot of its dump (the latest by default), then reconciles it with the GitHub mirror ([recovery](#recovery)); `--from-mirror` recreates the repositories from the GitHub mirror instead |
| `technocomplex restore-test` | Runs the full restore drill on a throwaway cluster (`--full`, [restore test](#restore-test)) |
| `technocomplex forge-rescue` | Brings a broken forge back from the GitHub mirrors while the cluster runs ([recovery](#recovery)) |
| `technocomplex update` | Updates the command itself, as today's `factory update` does; `upgrade` is for the factory |
| `technocomplex shell` | Debugging shell in the toolbox |

`factory secret set`, which encrypted a bootstrap secret with SOPS, is dropped with SOPS
(**Decided**, owner, 2026-12-23): a secret is created in Infisical, never in Git. The former
`vm` and `cluster` commands of `factory` are not carried over: they belong to the cluster
layer, which has no command (**Decided**, owner, 2026-12-26).

The one-line installer of the command stays in `ai-factory` ([`install/`](../install/)) and
installs `technocomplex` (**Decided**, owner, 2026-12-26): it clones `ai-factory` (public)
instead of the instance repository, and writes the default config file when none exists
(**Proposed**).

## Install and recovery

### Install

A first install, on a new cluster with no forge yet (**Proposed**, order **Decided**, owner,
2026-12-23):

1. **Cluster layer**: the cluster exists and its kubeconfig is at hand; it was created outside
   the factory, by whatever means its owner chose (for the owner's installation, the justfile
   recipes of the cluster repository). No factory command is involved.
2. **`technocomplex install`** reads its configuration (config file and arguments), reads and
   validates `factory.yaml` from a local clone (or the GitHub mirror), asks for the cluster's
   Infisical machine identity credentials, and:
   1. creates the Infisical credentials Secret, in the External Secrets namespace: the only
      secret the owner provides;
   2. installs External Secrets and the platform `ClusterSecretStore` with `helm install`, from
      the same charts, versions and values as their Argo CD Applications, so that Argo CD adopts
      them later; from then on every other secret, the forge's and Argo CD's included, comes
      from Infisical through an `ExternalSecret`;
   3. installs Argo CD with `helm install` in the same way (same chart, version and values as
      its Application);
   4. installs the forge with `helm install` in the same way, once its secrets (secret key,
      admin credentials, backup bucket credentials, restic password) are synced from Infisical;
   5. when no dump exists (a first install), creates the organization and Argo CD's read-only
      account, and pushes the repositories into the forge from their GitHub copies; when a dump
      exists, restores it (see [Recovery](#recovery)). Every other account, team, protection and
      mirror is left to the Job of the forge package, once Argo CD runs (see [Forge](#forge));
   6. creates a token for Argo CD's account with the forge's admin credentials and applies it
      as Argo CD's repository credentials for the forge (**Proposed**): a generated secret,
      stored nowhere else, that every run of `install` can replace; then applies the
      ApplicationSet that renders the root application from `factory.yaml` on the forge,
      through its in-cluster address ([factory.yaml](#instance-configuration-factoryyaml));
   7. waits until every Application is Synced and Healthy. On a first install, the Job of the
      forge package creates the mirrors once External Secrets has synced the mirror token.
3. **Argo CD** syncs everything else from the instance repository on the forge: from then on, a
   merged pull request is the deployment.

The step-by-step procedure that `technocomplex install` automates stays in
[bootstrap.md](bootstrap.md), as the reference and the fallback.

### Recovery

When the cluster or the forge is lost (**Decided**, owner, 2026-12-23):

1. **Cluster layer**: the cluster is recreated outside the factory (for the owner's
   installation, by the justfile recipes of the cluster repository, from a local clone or from
   its GitHub mirror). No factory command is involved.
2. **`technocomplex install`** runs the [install](#install) sequence: the store credentials,
   External Secrets, Argo CD, then the forge, and **restores the forge from its latest dump**
   (`technocomplex restore-forge`, called by `install` when a dump exists).
3. **Reconcile with the mirror** (**Proposed**): the dump is up to a day old, while the GitHub
   mirror may hold newer commits pushed before the loss. Before mirroring is turned back
   on, `restore-forge` fetches each repository from its mirror and fast-forwards every branch and
   tag that is strictly ahead on the mirror; it reports any branch that diverged and changes
   nothing on it. Mirroring stays off until this step is done: turned on earlier, it would push
   the older refs of the dump over the newer ones on GitHub. Since the dump brings its push
   mirrors back already configured, `restore-forge` starts the restored forge with mirroring
   and Actions turned off through a Helm override of
   its own, while Argo CD does not manage the forge yet (the root ApplicationSet is applied only
   at step 2.6 of the install). After the reconcile, `install` upgrades the forge to exactly the
   values of its Argo CD Application, which keep both on, and only then applies the root
   ApplicationSet, pointed at the forge: Argo CD adopts a forge that already matches Git,
   self-heal has nothing to undo, and Argo CD syncs the rest.

**Fallback when the dump is unusable** (**Decided**, owner, 2026-12-23):
`technocomplex restore-forge --from-mirror` recreates every repository from its GitHub mirror (the
reconcile and this fallback read the private mirrors with the read-only GitHub token of the
secret store, like `forge-rescue`). The code
and its full history are kept; the issues, pull requests, comments, wikis and forge settings
held only by the forge are lost. Accounts, teams, branch protections and mirrors are
recreated by the Job of the forge package, from its defaults and `factory.yaml`
(**Proposed**).

**Forge down while the cluster runs** (**Proposed**): if a merged change breaks the forge (a
chart upgrade that crashes it, for example), Argo CD can no longer read Git and no pull request
can be opened to revert it. `technocomplex forge-rescue` then follows the pattern of the Ops
emergency mode: it turns off the automatic sync of the forge Application, points its sources at the
GitHub mirrors, read with a read-only GitHub token kept in the secret store for this purpose
(**Proposed**; the private mirrors need one, and the mirror's push token is not used for reading),
and syncs it at the last revision under which the forge was healthy. Once the forge answers, the
revert goes through a pull request as usual, and the Application returns to the forge and to
automatic sync.

**An upgrade that goes wrong** (**Decided**, owner, 2026-12-28, transformation 002; issues #112
and #113): for every stateful factory service, the forge being only the first, an upgrade stays a
merge. Before Argo CD applies a new version of the service, and only then (not at every sync), a
copy of its data is taken automatically; if the copy fails, the upgrade is not applied, an alert
fires and the running version keeps running. Going back is **not automatic**, since a restore
erases what was written since the copy: the owner runs one command, `technocomplex rollback
<service>`, which puts back the copy taken before the upgrade, then the previous version, with
Argo CD's automatic sync held meanwhile (the instance's own Application included), with a dry run;
it refuses without a pre-upgrade copy and says what is lost; the owner then reverts the version in
Git. No end-to-end test in CI: render and unit tests, the command's tests with stubs, and a
documented manual end-to-end test ([backup.md](backup.md#the-copy-before-an-upgrade),
[rollback](backup.md#rollback)).

What a recovery needs from outside the cluster (**Decided**, owner, 2026-12-23, following the
[secret rule](#secrets)): Infisical reachable, and the cluster's Infisical machine identity
credentials, which the owner pastes from the password manager when `technocomplex install` asks for
them. Everything else comes from Infisical: the credentials of the off-site bucket, the restic
repository password (without it, no snapshot can be read), the forge's secret key (it decrypts
the credentials stored in its database, such as the push mirror tokens) and its admin
credentials. Each of these cannot be recreated at its source, so each has a copy in the owner's
password manager too, for the day Infisical itself is lost.

### Restore test

A backup counts only once a restore has worked (**Decided** on the principle, owner,
2026-12-23):

- **No monthly automated test** (**Decided**, owner, 2026-12-28, transformation 002): each
  service's restore procedure is documented and tried once when its backups are turned on
  ([backup.md](backup.md#restore); the forge's: [forge.md](forge.md#restore)). The common K8up
  alerts raise a backup older than 36 hours or failed ([backup.md](backup.md#alerts)).
- **Full drill, twice a year, by the owner**: the [recovery](#recovery) sequence end to end on a
  throwaway cluster (kind, or a test VM of the cluster layer), with `technocomplex restore-test
  --full`; its result is recorded in an issue of the instance repository.

## Forge

The forge is a package of the factory, installed in the cluster (**Decided**, owner,
2026-12-23). It hosts every repository, the factory's own included, with its issues, pull
requests, CI (Actions), branch and tag protections and container registry.

| Topic | Choice | Status |
| --- | --- | --- |
| Software | [Forgejo](https://forgejo.org/), official Helm chart; Gitea only if Orca did not work with Forgejo, which it does (see below) | **Decided** (owner, 2026-12-23) |
| Database | SQLite in v1 (one file, included in the dump); PostgreSQL with the target | **Proposed** |
| Storage | One volume on the factory's storage class | **Proposed** |
| GitHub | A mirror of every repository: public repositories stay public there, private ones stay private; GitHub is no longer the forge | **Decided** (owner, 2026-12-23); every branch and tag of each, public or private, **Decided** (owner, 2026-12-28, below) |
| Backup | Nightly `forgejo dump` to off-site object storage, Cloudflare R2 by default (free tier, 10 GB), encrypted with restic; retention 7 daily and 4 weekly snapshots. With K8up, the factory's backup tool, as any service: its own bucket and token, the dump as its consistent copy ([backup.md](backup.md)) | **Decided** (owner, 2026-12-23); K8up **Decided** (owner, 2026-12-28, transformation 002); retention **Proposed** |
| Restore | `technocomplex restore-forge`; fallback from the GitHub mirror; a restore procedure tried once when the backups are turned on, no monthly test | **Decided** (owner, 2026-12-23, 2026-12-28); details **Proposed** |
| CI | Forgejo Actions, in the cluster with Docker-in-Docker: warm runners for the checks, a fresh pod per job that reads a secret or publishes; rootless BuildKit optional ([runner](#actions-runner)) | **Decided** (owner, 2026-12-28) |
| Registry | Forgejo's built-in container registry for private images; public images copied to GHCR on a version tag | **Proposed** |
| Exposure | Web and API behind the instance's access path; Git over SSH on the LAN or the VPN only | **Proposed** |

**Orca and Forgejo** (checked 2026-12-23 against the Orca source,
[stablyai/orca](https://github.com/stablyai/orca)): Orca handles Gitea and Forgejo with one
provider, whose settings say "Gitea/Forgejo server URL" and whose client carries
Forgejo-specific handling. Git itself is plain git, so worktrees and pushes work with any forge.
Orca finds, reads and opens the pull request of a branch on Forgejo (through
`ORCA_GITEA_API_BASE_URL` and `ORCA_GITEA_TOKEN`). Two gaps, the same for Gitea and Forgejo, so
they do not favour Gitea: Orca's issue integration covers GitHub and GitLab only, and its event
triggers (wakes on an issue, a pull request, a failed CI) come from GitHub, Slack, Linear, a
schedule or a generic webhook. Workarounds (**Proposed**): Dev reads and writes issues through
the Forgejo API or its CLI, and a Forgejo webhook calls the generic webhook of an Orca
automation to wake Dev on a new issue or a review; until then, a scheduled automation polls the
forge.

**Mirror to GitHub** (**Decided**, owner, 2026-12-28): Forgejo's built-in push mirror, synced
on every push and at least hourly, copies every branch and tag to the GitHub repository, whether
it is public or private. Public repositories (`ai-factory` and the published projects) are simply
public, as they were on GitHub: no branch filter, no publication job that would push only `main`.

It uses a GitHub token limited to the mirror repositories, kept in the secret store (`technocomplex forge
migrate` sets the mirrors up, [forge.md](forge.md#repositories-move)). Nobody pushes to the mirrors
directly: a GitHub ruleset limits pushes to the mirror's identity on the public ones, and the
mirror token is the only write access to the private ones. External pull requests on a public
GitHub mirror are brought to the forge by the owner (see
[Public publication and backup](#public-publication-and-backup)).

**Forge identities** (**Proposed**): Dev and Ops each get their own forge account; the GitHub
identities of the agents (Apps, machine account) are no longer needed, and the limits that a free
GitHub organization does not enforce on private repositories (branch protection, rulesets) are
enforced by the forge on every repository, private included.

| Account | Repository permissions | Token scopes | Limits enforced by the forge |
| --- | --- | --- | --- |
| Owner | Admin | Personal | The only one allowed to merge to `main` of the factory's repositories; with the release identity, the only one allowed to push tags |
| Dev | Write on every repository: `ai-factory`, the instance and cluster repositories, the projects | Repository and issue read and write; no admin, no organization, no package write | Cannot push to `main` or create a tag (branch and tag protection), cannot merge on the factory's repositories; works on its branches, one prefix per Conventional Commits type and `tune/*` (see below) |
| Ops | Through a team with per-unit access on every repository: code read, issues write, pull requests none (**Proposed**: Forgejo lets any reader comment on pull requests, so the pull request unit is turned off for Ops; to check at implementation) | Repository read, issue read and write | Cannot push any branch, see, comment on or approve a pull request: it has no write permission and no pull request unit; its account may create no repository (limit of 0), so it cannot open a pull request from a fork either |
| Renovate | Write on every repository | Repository and issue read and write | Its branches `renovate/*` only |
| Mirror | None on the forge; push on the GitHub mirrors only | GitHub token, contents write on the mirrors | Only identity allowed to push to GitHub |
| Argo CD | Read on every repository of the organization, through a team with access to all repositories, which new repositories join on creation, so that the projects ApplicationSet finds them | Repository read | Reads only; created by `technocomplex install`, which also generates its token ([install](#install)) |
| Release | Write on the repositories that release | Repository write, package write | With the owner, the only identity allowed to push tags `v*` and the release commit on `main`; used only by the release job of the forge's CI |

Accounts, teams, branch and tag protections and push mirrors are described as code in the forge
package, the same for every instance, and applied through the Forgejo API by a Job of the
package; the instance gives only what is its own in `factory.yaml` (the owner's account, the
mirror target), so that a merged pull request changes them (**Proposed**), never by hand: `main` protected with required checks and
the owner's approval, tags `v*` protected for the owner and the release job. While mode B stays
disabled ([Workflows](#workflows)), the owner's approval is required on every repository; when it
is enabled, the protection of the projects gains its path (for example a merge by Dev allowed
when the mode B check is green), the factory's repositories keep the owner's approval. Limiting Dev to its
own branch prefixes was checked on Forgejo 15 (2026-12-27, issue #71): Forgejo forbids deleting
or force-pushing any protected branch, whitelist or not, so the agents' prefixes stay unprotected
and every other branch is protected by glob rules that match their complement; no agent can push
the default branch, a tag or a branch outside its prefixes, and each agent keeps to its own
prefixes by its instructions (**Decided**, owner, 2026-12-27; details in
[forge.md](forge.md#how-the-protections-work)). Dev's prefixes are every Conventional Commits
type of the commitlint preset (`build/`, `chore/`, `ci/`, `docs/`, `feat/`, `fix/`, `perf/`,
`refactor/`, `revert/`, `style/`, `test/`) and `tune/`, the same list as the preset's, which a
test checks; Renovate's is `renovate/` (**Decided**, owner, 2027-01-01, issue #152, superseding
the prefixes `feat/`, `fix/`, `tune/` of 2026-12-27: a branch refused to Dev drove it to AGit
pull requests, whose checks wait for the owner's approval at each push; Dev never opens one,
[forge.md](forge.md#agit-pull-requests); an owner's branch of these types is unprotected, like
`feat/` and `fix/` before). The pull request unit turned off for Ops hides
the pull requests of a private repository from it, which the same tests check. The Dev and Ops tokens live in
Infisical; they need no copy in the owner's password manager, since the forge's admin can issue
them again ([Secrets](#secrets)).

On a public repository, Forgejo lets any signed-in account see and comment on pull requests,
whatever its team units say, so the pull request unit alone does not keep Ops off the public
repositories' pull requests (**Proposed**): a webhook check reports any comment or review by the
Ops account on a pull request to the owner as an incident, and Ops's instructions forbid it. To
check at implementation, with the forge's moderation settings.

### Actions runner

Runner mode (**Decided**, owner, 2026-12-28, replacing the decision of 2026-12-25 for host mode
and rootless BuildKit): the CI of the forge runs in the cluster with Docker-in-Docker, "simple, a
bit less secure, we are not a bank".

- **Runner**: one [Forgejo runner](https://forgejo.org/docs/latest/admin/actions/runner-installation/)
  in its own namespace, with a Docker daemon in a privileged Docker-in-Docker sidecar of its pod.
  The namespace is labelled Pod Security `privileged`, the only one of the forge; the daemon is
  its only privileged container, and every other container there stays at `restricted`. The
  daemon listens only on a Unix socket shared with the runner. Labels: `docker`, the default for
  workflows, runs each job in a container of that daemon; `host` runs the steps directly in the
  runner's container, from a pinned tools image that carries what the factory's workflows need
  (node, helm, gitleaks, commitlint, lychee, semantic-release, the `docker` client with buildx,
  ...), and reaches the same daemon. Two tiers (**Decided**, owner, 2026-12-28, replacing that
  day's "a fresh pod per job"; measurements in issue #100): **warm runners** for every check, runner
  pods that take one job after another and keep their Docker images, cloned actions and tools
  between jobs, the daemon's data on a volume of their own, started by KEDA from 0 to a cap with
  the queue and stopped after a quiet period; and **fresh pods** for any job that reads a secret or
  publishes (releases, pushes), under the label `fresh`: one pod per job, which exits with its
  daemon, so nothing a previous job wrote, pulled or built reaches it (a CronJob, one job at a
  time in a fresh pod for every label, stays as the fallback without KEDA). The runners take a
  bounded share of the node (a quota on their namespace, every container with requests and
  limits), raised when the node grows. Accepted risk: a check can leave a poisoned image or cache
  for the next check, since only the factory's own code runs there; releases and secrets stay
  in fresh pods. A job can take root on the node through the privileged daemon: accepted, since
  the runner takes jobs only from the forge's own repositories, whose pull requests come from the
  owner and the agents: external pull requests arrive on GitHub and are brought over by the owner
  after review, so no untrusted code runs on it unreviewed.
- **Workflow rule**: workflows may use `container:`, `services:`, actions of the Docker type,
  and `docker build`, `docker run` and `docker compose` on `runs-on: docker`. A tool a workflow
  needs comes from its container image, from the tools image (`runs-on: host`), or is installed by
  a step. A job that reads a secret or publishes says `runs-on: fresh`.
- **Image builds**: with the pod's Docker daemon by default, pushing to the forge's registry.
  The rootless [BuildKit](https://github.com/moby/buildkit) service stays available, but is no
  longer required: jobs reach it through the buildx `remote` driver, only from the runner's
  namespace, through mutual TLS, with build caches kept per repository in the registry rather
  than shared in the service (**Proposed**). Images are built for the node's architecture; a
  multi-architecture build needs QEMU emulation set up by the node OS in the cluster layer, or
  one BuildKit service per architecture (**Proposed**, to decide when a project needs it).
- **Kept on GitHub**: only the macOS run of the installer test, which needs a runner the forge
  does not have; it runs on the GitHub mirror of `ai-factory` with GitHub Actions, reports there
  and blocks nothing on the forge. The hand-run end-to-end test of the bootstrap, which starts a
  kind cluster, can run on the forge now that jobs have a Docker daemon.
- **Nodes**: Talos admits privileged pods in a namespace labelled `privileged` and the rootful
  daemon needs no user namespace, so the nodes need nothing for the runner (from Talos's
  defaults, 2026-12-27; to confirm when the forge is turned on).

While the BuildKit service is on, the exact security settings of its pod are to check at
implementation against the cluster's Pod Security level (**Proposed**): BuildKit's rootless mode
documents unconfined seccomp and AppArmor profiles, which the `baseline` level forbids; the
fallbacks that keep the pod unprivileged are user namespaces (`hostUsers: false`) where the
cluster supports them, or `--oci-worker-no-process-sandbox`, which weakens the isolation between
build steps and BuildKit only.

The runner and its image builds take memory: the instance checks the size of its nodes before
turning it on.

## Components

| Component | Role | Choice | Status |
| --- | --- | --- | --- |
| Ops | Operator: watches, diagnoses, opens fix or tuning issues that Dev implements, reviews the pull requests of Dev from an operations angle; never writes code | [Hermes Agent](https://hermes-agent.nousresearch.com/docs) (Nous Research, MIT); LLM and notification channel chosen by the instance | **Decided** |
| Dev | Builder: handles issues and needs, including the fix and tuning issues of Ops, codes in isolated worktrees, opens pull requests | [Orca server](https://github.com/stablyai/orca) headless (`orca serve`), compatible with self-hosted Git; Claude Code agents | **Decided** |
| Git server | Sources, issues, pull requests, branch protections, CI, image registry | Forgejo, a package of the factory in the cluster, with Forgejo Actions and its built-in registry; GitHub as a push mirror ([Forge](#forge)); supersedes GitHub as the forge of v1 | **Decided** (owner, 2026-12-23) |
| Incidents and lessons | What Git lacks about the running systems: what happened, what worked, how to recognize a recurrence; no separate memory, since the repositories and the cluster are the truth and a copy would drift ([rules](incidents.md)) | One issue per incident in the private instance repository, post-mortem included; durable lessons go into the project's `docs/runbook.md` through a pull request | **Decided** (owner, 2026-12-22) |
| Monitoring | Metrics, logs, alerts, SLOs; alerts pushed to Ops | victoria-metrics-k8s-stack, VictoriaLogs, Grafana; Grafana MCP server for the agents, read-only (Viewer service account) and reachable inside the cluster only; Grafana keeps its database on a volume for that service account (**Decided**, owner, 2026-12-22); default alerts in the project template ([monitoring](monitoring.md)) | **Decided** |
| GitOps | The only actor that deploys | Argo CD | **Decided** |
| Renovate | Update pull requests: Renovate everywhere, same preset, self-hosted on the forge, since the hosted app works only on GitHub; nothing on the GitHub mirrors, where Dependabot security alerts may stay on as information | Self-hosted Renovate as a CronJob, a package of the factory | **Decided** (owner, 2026-12-23, follows from the forge); Dependabot on the mirrors **Proposed** |
| Secrets | Agent tokens, publication keys, application credentials | An external secret store read by External Secrets Operator, Infisical (Cloud) as the default provider, for every secret; no SOPS; Vault / OpenBao (target) ([details](#secrets)) | **Decided** (owner, 2026-12-23) |
| Single sign-on | Owner login to the factory's tools (Argo CD, Grafana, Forgejo and the other factory UIs); not the projects, not the agents | Cloudflare Access as the OIDC provider of each tool, one Cloudflare Access SaaS (OIDC) application per tool; no broker (Dex dropped); each tool keeps its local admin login for break-glass ([details](#single-sign-on)) | **Decided** (owner, 2026-12-28; replaces Dex, decided 2026-12-23) |
| Exposure | Ingress, TLS, remote access | Ingress + cert-manager; access through VPN or tunnel; every factory host name gets a publicly trusted Let's Encrypt certificate from cert-manager, with the DNS-01 challenge through Cloudflare's API, so that clients inside the network trust it with no private CA ([certificates](certificates.md)) | **Proposed**; Let's Encrypt with DNS-01 Cloudflare **Decided** (owner, 2026-12-28) |
| Storage | Volumes for monitoring | `local-path` (v1); Longhorn or Ceph (target) | **Proposed** |
| Backup | Repositories, volumes, cluster | v1: the forge only, with a daily dump to off-site object storage and the GitHub mirror ([Forge](#forge), **Decided**, owner, 2026-12-23); no backup of the other volumes (**Decided**, owner, 2026-12-22); copies of key secrets in the owner's password manager ([Secrets](#secrets), **Decided**, owner, 2026-12-22, #63); K8up, one standard tool to R2 for every service that keeps data, each declaring its own backup ([backup.md](backup.md), **Decided**, owner, 2026-12-28; the forge first, the other volumes at the owner's choice); Velero set aside (transformation 002) | **Decided** (v1); **Proposed** (after v1) |

### Single sign-on

Each factory tool logs the owner in through Cloudflare Access, used directly as its OIDC
provider, with **one Cloudflare Access application of type SaaS (OIDC) per tool** (**Decided**,
owner, 2026-12-28). There is no identity broker: Dex, decided on 2026-12-23, is dropped. How to
turn it on: [single-sign-on.md](single-sign-on.md).

- **Scope**: the factory's own tools only: Argo CD, Grafana, Forgejo, and later factory web
  interfaces the same way. Projects (a public site, a game) are out of scope and handle their
  own users. The agents do not use single sign-on: they authenticate with their own tokens.
- **Clients**: in Cloudflare Zero Trust, each tool has its own Access application of type SaaS
  with the OIDC protocol, whose redirect URL is the tool's callback. Each gives an issuer
  (`https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client-id>`), a client ID and a
  client secret. The client ID and secret live in the secret store, where `technocomplex
  secrets` writes them, and reach the cluster through External Secrets ([Secrets](#secrets)); the
  issuer is built from the instance's team domain and the client ID. The free plan of Zero Trust
  includes it (checked 2026-12-23 on Cloudflare's plan page: "Protect self-hosted, SaaS, and
  non-web apps" and identity providers are included, with a limit of 50 users). Another provider
  would be a change of each tool's client settings.
- **Who gets in**: the Access policy of each application admits the owner only; each tool then
  gives its admin role to the owner's identity, their Cloudflare Access user ID (the `sub`
  claim, `sso.admin` of `factory.yaml`), and no role to anyone else (**Proposed**). Forgejo,
  whose registration stays off, links the identity to an existing account at the first login.
- **Break-glass**: each tool keeps its local admin login for when Cloudflare Access or the store
  is down (**Decided**, owner, 2026-12-28; how, per tool, **Proposed**), documented in
  [single-sign-on.md](single-sign-on.md#break-glass): Argo CD's `argocd admin dashboard` with the
  cluster's kubeconfig, Forgejo's local admin, whose credentials are in the secret store with a
  copy in the owner's password manager, and, for Grafana, which has no local account, the
  built-in UIs of VictoriaMetrics and VictoriaLogs through the kubeconfig. Each use is recorded
  in an incident issue.
- **Where it stands**: Argo CD and Grafana already have their Cloudflare Access applications,
  configured in the instance's values, their client secrets in SOPS until step 5 of the
  [migration](#migration-to-the-three-layers) moves them to the store; Forgejo's comes from the
  factory (`applications.forgejo.sso`), its client in the store.

Superseded (owner, 2026-12-28): [Dex](https://dexidp.io/) as a broker between the tools and
Cloudflare Access, with one Cloudflare application for Dex (decided 2026-12-23, which had itself
superseded each tool's client secret in SOPS).

### Secrets

**The rule** (**Decided**, owner, 2026-12-23; supersedes the SOPS rule of 2026-12-22,
[#63](https://github.com/technocomplex-corp/cro-magnon/issues/63)): every secret lives in the
external secret store, Infisical by default, and reaches the cluster through
[External Secrets Operator](https://external-secrets.io/). No secret goes into Git, even
encrypted: no SOPS, no age key, no ksops.

- **One bootstrap secret**: the credentials of the cluster's machine identity for the store,
  which External Secrets uses to read it. `technocomplex install` asks the owner for them (pasted
  from the password manager) and creates their Secret, the only secret the owner provides; they are
  never written to disk or to Git.
- **Everything else**, the secrets that used to be bootstrap secrets included, is in the store:
  the forge's own secrets (secret key, admin credentials, off-site bucket credentials, restic
  password), the single sign-on client of each tool ([Single sign-on](#single-sign-on)) and the local admin
  credentials of the tools, the agents' and Renovate's forge tokens,
  the mirror token, image pull secrets and the projects' secrets. `technocomplex install` installs
  External Secrets first, so that each of them is synced before the component that needs it.
  Argo CD's forge token is the one exception: `technocomplex install` generates it and applies it
  directly, and can generate it again at any time ([install](#install)).
- **The cluster layer's credentials** (node OS secrets, kubeconfig) are in the store too, in a
  project of their own that the cluster's machine identity cannot read; the cluster
  repository's justfile recipes read them with the owner's own login to the store
  (**Proposed**).
- **Repairing without the store**: the rule that kept the single sign-on of Argo CD in SOPS, so
  that the owner could repair External Secrets, is superseded. If the store or External Secrets
  is down, the Secrets already synced stay in the cluster, single sign-on included; if single
  sign-on itself is down, the local admin accounts are the way in
  ([break-glass](#single-sign-on)); and the kubeconfig of the cluster layer always is.
- **Backup copies** go in the owner's password manager: the cluster's machine identity
  credentials, which unlock everything else, and each value in the store that cannot be
  recreated at its source (the restic password, the forge's secret key, for example). Working
  copies, such as the Kubernetes Secrets in the cluster, are not backups.

Where the manifests live (**Proposed**): each package of `ai-factory` declares the
`ExternalSecret` manifests it needs, with fixed key names in the store documented by the
package, and each project declares its own in its chart. The store definitions
(`ClusterSecretStore`) are rendered by the secret stores package from `factory.yaml`. The
instance repository holds no manifest and no value. Secret values are the one exception to
**Everything in Git**: they change in the store, whose audit log, when the provider's plan has
one, is their trace.

Default provider (**Decided**): [Infisical](https://infisical.com/), Cloud free tier, read with
universal auth (a machine identity's client ID and client secret). Layout (**Proposed**): one
Infisical project per scope (platform, agents, projects), the environments `dev` and `prod` where
the difference matters, and one machine identity per consumer (the cluster, Ops, Dev) with read
access limited to its scope. Dev reads only `dev` environments, never `prod` (see
**Isolation**); Ops reads only what it needs to run. Inside the cluster, one store per scope,
each limited to the namespaces of that scope (`conditions` of the `ClusterSecretStore`), so that
a project's `ExternalSecret` cannot read a platform or agent secret. The free tier caps the
number of identities, humans and machines counted together; the instance specification records
the limits it checked, with their date.

Failure mode: if the store is down, running pods keep their Secrets, since the Kubernetes Secrets
already synced stay in the cluster; only new or changed secrets wait until it is back. Each
`ExternalSecret` refreshes on its `refreshInterval` (one hour by default, **Proposed**). Rebuilding
the cluster or deploying a new application needs the store reachable, since the values have no
copy in Git.

Target (Vault / OpenBao, after v1): only the store changes. The secrets are copied into the new
store and the instance's `ClusterSecretStore` definitions point to it; the `ExternalSecret` manifests and the
applications stay as they are.

Renovate (**Decided**): a shared preset in `presets/renovate/` of `ai-factory`, with no separate
repository; patch and minor
updates grouped every week; majors one by one; images and charts pinned by digest; Dependency
Dashboard readable by the agents.

## Ops and Dev agents

Each agent has its own identity on the forge, an account of the self-hosted forge (see
[Forge identities](#forge), **Proposed**, owner, 2026-12-23; the GitHub Apps and machine account
of the agents are superseded), and its own Kubernetes ServiceAccount, with minimal permissions
(**Decided**). No agent deploys: Argo CD applies what
is merged. The only exception is the Ops emergency mode when a service is down, always
validated by the owner. Ops notifies the owner by instant messaging, through the Hermes gateway
(**Decided**; channel chosen by the instance).

**Ops never writes code** (**Decided**, owner, 2026-12-22): its forge identity only reads and
opens or comments on issues; it has no branch, opens no pull request and approves none. Every fix,
tuning or revert that Ops finds becomes an issue that Dev implements. This keeps the agent that
reads untrusted logs and alerts away from the code, and splits the roles cleanly: Ops diagnoses
and proposes, Dev writes, the owner validates.

An Ops issue about an instance lives in the private `infra` repository, while the pull request
that implements it is often in a project or in `ai-factory`, possibly public. The link goes one
way (**Proposed**): Dev posts the link of its pull request, its branch and a compare link in the
`infra` issue (Ops reads the branch, since its account has no pull request unit); the pull request
names no instance detail and does not refer to the private issue. Ops closes the `infra` issue
once the change is deployed and checked.

**Ops findings** (**Decided**, owner, 2026-12-22): everything Ops finds about an instance
(incidents, optimizations, security anomalies) becomes an issue in the private `infra`
repository, never in `ai-factory`, which is public. Labels: the generic `ops` label plus one type
label, `incident`, `optimization` or `security`. A fix to the factory itself still goes to
`ai-factory`, as an issue from Ops or a pull request from Dev, naming no instance detail.

| Action | Ops | Dev | Renovate | Owner | Argo CD |
| --- | --- | --- | --- | --- | --- |
| Read code and issues | Yes | Yes | Yes | Yes | Code only |
| Read cluster state | Yes, the whole cluster | `dev` namespaces | No | Yes | Yes |
| Write to the cluster | No, except emergency mode validated by the owner | `dev` namespaces (previews) | No | Yes | Yes (the only one in prod) |
| Create an issue | Yes | Yes | Yes (dashboard) | Yes | No |
| Comment on an issue | Yes | Yes | No | Yes | No |
| Push a branch | No | One prefix per Conventional Commits type, and `tune/*` | `renovate/*` | Yes | No |
| Open a pull request | No | Yes | Yes | Yes | No |
| Approve a pull request | No | Those of Renovate | No | Yes | No |
| Merge to `main` | No | Depending on the validation mode | No | Yes | No |
| Change agents, protections, policies | No | No | No | Yes | No |

**Validation flow (Decided: mode B from the start, with a rollback process).** Two modes: B for
low-risk categories, A for everything else:

- **Mode A, default (Decided)**: Ops reviews, then the owner validates. Dev writes every pull
  request; Ops reads it from an operations angle (alerts, SLOs, `factory.yaml` bounds) and gives
  its verdict as a comment on the issue the pull request implements (for an Ops issue, in
  `infra`), since it cannot comment on or approve a pull request (**Decided**, owner,
  2026-12-22). The owner merges a pull request that implements an issue only after that verdict;
  no CI check enforces it in v1 (**Proposed**). A Renovate pull request needs no Ops
  review: CI and the preview already cover the essentials, and Ops opens an issue if something
  breaks after it. The pull request then waits for the owner's approval, the only approver that
  counts for merging to `main`. The former `agents-approved` CI step, which turned green when
  the required agent had approved, is dropped: no agent approves a pull request any more, and
  the owner's approval is the only gate.
- **Mode B, low-risk categories (Decided, list Proposed)**: Dev merges some categories alone,
  without the owner: Renovate patch and minor updates, fixes and tuning that Ops proposed in an
  issue, within the `factory.yaml` bounds, its own non-production pull requests and the docs, in
  the projects only: a change to the factory's repositories, the instance's `factory.yaml`
  included, always needs the owner.
  The scope is checked by CI (labels, changed paths, bounds), not by the agent's instructions.
  Mode B used to require an Ops approval; what replaces that second check (for example a CI
  check that the linked Ops issue carries an approval label set by Ops) is **Open**, and mode B
  stays disabled until it is decided.
- **Mode B rollback (Decided, details Proposed)**: every pull request merged without the owner
  must be quick to revert. Squash merge gives a single commit to revert. After the deployment,
  Ops watches the SLOs during `health.observe_after_deploy`; if they degrade, Ops opens an issue
  asking for the revert and notifies the owner by instant messaging; Dev opens the revert pull
  request, which itself falls under mode B. If the service is down, the emergency mode applies
  (Argo CD rollback). Mode B is enabled only once this rollback has been tested end to end.

Models (**Proposed**): Ops and Dev may run on different models, which limits shared errors
between the diagnosis and the fix; the choice is specific to the instance.

Guardrails (**Proposed**):

- **Untrusted content**: Ops reads logs and issues, which may contain planted instructions; it
  acts only through issues, never through code, which bounds the impact. Dev treats an Ops issue
  as a proposal to check, not as an instruction.
- **Isolation**: Dev runs code in worktrees and pods without access to production secrets.
- **Cluster policies**: Kyverno reports (`audit`, v1) then rejects (`enforce`, target) any
  resource outside the `factory.yaml` bounds, even merged, whoever wrote the change.
- **Traceability**: every agent action leaves a trace in Git.
- **Circuit breaker**: a single switch (for example scaling both agent deployments to zero
  replicas) suspends Ops and Dev without touching the workloads.
- **Bounded emergency mode**: actions limited to the emergency list, owner validation required,
  every action logged and attached to an issue.

## Workflows

Every workflow ends with a pull request merged according to the validation mode, then applied by
Argo CD.

**Need → delivery**

1. The owner submits a need: either a direct issue, or a refinement session with Dev through
   Orca, which splits the need into issues and plans the work.
2. Dev reads the repository, its `AGENTS.md` and its runbook, then works on a `feat/*` branch in an
   isolated worktree.
3. Dev opens the pull request; CI builds the image and Argo CD deploys a preview in the `dev`
   namespace.
4. Ops reviews the pull request from an operations angle, reading its branch and its compare
   view with its code access (its forge account has no pull request unit, see [Forge](#forge)),
   and gives its verdict as a comment on the issue it closes.
5. The owner validates; Argo CD deploys to production.

**Incident → fix**

1. Alertmanager pushes an alert to Ops, which notifies the owner by instant messaging.
2. Ops correlates metrics, logs and recent deployments, checks the runbook of the project and
   searches the closed incident issues of the same service.
3. Ops writes its diagnosis and the fix it proposes in the incident issue; Dev implements it in
   a `fix/*` pull request. The incident itself stays in its issue in `infra` (see Ops findings in
   [Ops and Dev agents](#ops-and-dev-agents)); a pull request in a project or in `ai-factory`
   names no instance detail.
4. Ops review, validation, deployment; Ops checks the return to normal and writes a short
   post-mortem in the incident issue before closing it (see [Incidents and lessons](incidents.md)).

**Service down → emergency mode (Decided, details Proposed)**

When a service is down, waiting for a pull request to be merged takes too long. Ops can then act
directly in production, but with the owner in the loop, because the diagnosis may be a
hallucination.

1. **Trigger**: only on a critical availability alert, confirmed by at least two signals (for
   example an HTTP probe and the error rate).
2. **Proposal**: Ops sends its diagnosis, the exact action and the expected diff by instant
   messaging.
3. **Validation**: the owner approves or refuses by instant messaging; without an answer, Ops
   does not act.
4. **Action**: Ops applies an action from the emergency list, through a dedicated and logged
   tool, never with admin access to the cluster: Argo CD rollback to the last healthy version,
   scale, restart, turning off a feature flag.
5. **Trace**: Ops immediately opens an incident issue and comments on it as it finds things
   out.
6. **Back to Git**: Dev pushes the fix through a pull request; once merged, Argo CD
   automatic sync is turned back on and Git becomes the only truth again. Post-mortem in the
   incident issue.

The Argo CD rollback suspends automatic sync of the affected application: this is intended,
otherwise Argo CD would reapply the broken version. Turning it back on is part of closing the
incident. Ops detects an automatic sync left disabled and raises an alert; the incident is then
handled according to its urgency.

**Degraded deployment, service still available → tuning through an issue, then a pull request**

1. After a deployment, the SLOs degrade.
2. Ops opens an `optimization` issue in `infra`, since it describes the instance: the parameter
   from the allowlist to change (replicas, resources, feature flag, timeout) and its new value,
   or the revert of the last deployment, and why.
3. Dev implements it in a `tune/*` pull request in the repository that holds the value: the
   project repository for a project's value (`chart/values-<environment>.yaml`; replicas,
   resources, a flag or a timeout name no instance detail, so this holds for a public project
   too); `factory.yaml` in the instance repository for a factory package's size, or its
   escape hatch; `ai-factory` for a default. A value that would name an instance detail goes
   in the secret store, never in a project repository. Ops reviews, the owner validates, Argo CD
   applies; Ops checks the SLOs.

**Dependency updates**

1. Renovate opens its pull requests according to the shared preset.
2. CI and the preview validate; Ops opens an issue if something breaks.
3. The owner validates (in mode B, Dev merges green patch and minor updates).

## Repository template and factory.yaml

Every project is born from a single template (**Decided** on the principle, structure
**Proposed**). `factory.yaml` is the contract read by the agents, CI, Argo CD and the policies.

```text
my-project/
├── factory.yaml          # contract: identity, health, SLOs, allowed tuning, publication
├── AGENTS.md             # instructions for Ops and Dev: branches, commits, tests
├── README.md
├── CHANGELOG.md          # generated by semantic-release
├── renovate.json         # extends the ai-factory Renovate preset
├── .releaserc.json       # extends the ai-factory semantic-release preset
├── commitlint.config.js  # extends the ai-factory commitlint preset
├── CODEOWNERS
├── src/
├── tests/
├── chart/                # the project's Helm chart (or values for a generic chart)
│   ├── templates/alerts.yaml  # default alert rules (VMRule), thresholds in the values
│   └── values-*.yaml     # one per environment
├── monitoring/
│   └── dashboards/
├── docs/runbook.md       # single source: how to operate it, and the lessons of its incidents
└── .forgejo/             # Forgejo Actions (Proposed; Forgejo also reads .github/ when .forgejo/ is absent)
    ├── workflows/
    │   ├── pr.yaml       # light CI: lint, unit tests, commitlint, secret scan
    │   ├── main.yaml     # build of the sha-<short> image, deployed to dev
    │   └── release.yaml  # semantic-release + heavy pipeline + publication
    ├── PULL_REQUEST_TEMPLATE.md
    └── ISSUE_TEMPLATE/
```

Example `factory.yaml` (format **Proposed**, to refine):

```yaml
name: my-game
owner: my-account
environments: [dev, prod]
health:
  readiness: /healthz
  observe_after_deploy: 10m
slo:
  error_rate: 1%
  latency_p95: 300ms
tunables:            # what Ops may propose in an issue, and Dev change, within bounds
  replicas: { min: 1, max: 4 }
  feature_flags: [new_ui]
revert:
  ops_can_propose: true
publish:
  code: github.com/my-account/my-game   # public GitHub mirror
  image: ghcr.io/my-account/my-game     # on every version tag
  site: pages                           # pages | tunnel | none
```

## Repository standard and releases

All repositories follow the same standard, built on existing conventions: trunk-based
development, Conventional Commits, SemVer 2.0.0 and semantic-release (**Decided**). The rules
live in `ai-factory/presets` and are checked by CI, not only by the agents' instructions.

**Branches (Decided)**

- `main` is the only permanent branch: protected, green CI required.
- Short-lived branches named `<type>/<issue number>-<topic>`: `feat/` (Dev), `fix/` (Dev),
  `tune/` (Dev, on an Ops issue), the other Conventional Commits types of the commitlint preset
  (`chore/`, `docs/`, `ci/`, `test/`, `perf/`...) when they describe the change better, and
  `renovate/`. Dev may push every one but `renovate/` ([Forge](#forge)). [CONTRIBUTING.md](../CONTRIBUTING.md) is the reference.
- No `develop` branch; a `release/X.Y` branch only to fix an older version still in production
  when `main` has moved too far ahead.
- Squash merge: the pull request title becomes the commit message.

**Commits (Decided)**

- Conventional Commits: `feat:`, `fix:`, `perf:`, `chore:`, `docs:`, `test:`, `ci:`, and `!`
  for a breaking change.
- commitlint checks the title of every pull request in CI.
- Renovate writes `chore(deps):` for development tools and `fix(deps):` for dependencies
  shipped to production.

**Versions (Decided)**

- SemVer 2.0.0: `feat` gives a minor version, `fix` and `perf` a patch, `!` a major; `chore`,
  `docs`, `test` and `ci` do not produce a version.
- Projects stay in `0.x` in v1: a breaking change (`!`) gives a minor version there, through a
  semantic-release `releaseRules` rule (by default, it would go to `1.0.0`).
- Pre-releases `-beta.N` then `-rc.N` (SemVer order: `1.0.0-beta.2 < 1.0.0-rc.1 < 1.0.0`).
- Never deploy `latest`.

**Releases decoupled from merges (Decided)**: a release does not start on every merge, so as
not to multiply versions or rerun the heavy pipeline. semantic-release computes the version
from all commits since the last tag: a release groups every pull request merged in the
meantime.

| Event | Pipeline | Artifact | Environment |
| --- | --- | --- | --- |
| Pull request opened or updated | Light CI: lint, unit tests, commitlint, secret scan | None | None |
| Merge to `main` | Build | Image `sha-<short>` | `dev`, automatically |
| Pre-release, on demand | semantic-release + heavy pipeline | Image and chart `X.Y.Z-rc.N` | `dev` (no staging in v1) |
| Release, scheduled or on demand | semantic-release + heavy pipeline (multi-architecture, end-to-end tests; target: cosign and SBOM) | Image `X.Y.Z`, `X.Y`, `X`; chart `X.Y.Z` | `prod`, through a Renovate pull request in the project merged by the owner |

Going to production remains a pull request: Renovate detects the new version and moves the
production pin of the project (**Proposed**, since the instance no longer lists the projects,
see [Projects declare themselves](#projects-declare-themselves)), the owner reviews and merges,
Argo CD deploys. A new version of the factory itself is the same, in `factory.yaml` of the
instance repository.

**Merging pull requests (Proposed)**

- Forgejo: automatic merge once the required checks pass and the owner has approved the pull
  request (mode A).
- Merge queue only if pull requests pile up: gitea-mq on Forgejo.
- Fewer pull requests at the source: Dev delivers one pull request per issue, Renovate groups
  its updates every week.

**Identical everywhere (Decided)**

- A single template for every new repository.
- Shared presets in `ai-factory/presets`: Renovate, semantic-release, commitlint; changing them
  updates every repository.
- semantic-release is forge-agnostic: the Gitea plugin on Forgejo.
- Branch and tag protections applied by code through the Forgejo API, from the instance
  configuration (**Proposed**), never by hand; on the GitHub mirrors, a ruleset that lets only
  the mirror identity push.

## Public publication and backup

Publishing the factory and some projects is a phase 1 priority (**Decided**). A single
mechanism, driven by the `publish` section of `factory.yaml`, covers everything: repositories,
Docker images, games, websites.

Publication chain (**Proposed**, updated for the forge, owner, 2026-12-23):

1. **Secret scan** (gitleaks): in the pre-commit hook, on every pull request of the forge and on
   `main`, where it is a required check of the merge. A public repository's mirror gets every
   branch, as on GitHub before the forge (owner, 2026-12-28).
2. **Code**: every repository is mirrored to GitHub, every branch and tag ([Forge](#forge));
   publishing a project means making its GitHub mirror public, after a secret scan of its whole
   history.
3. **Images**: on a version tag, build on the forge's runner with its Docker daemon
   ([runner](#actions-runner)) and push to the forge's registry;
   public images are then copied to GHCR. Target: cosign signature and SBOM.
4. **Websites and web games**: GitHub Pages / Cloudflare Pages, or exposure from the cluster
   through Cloudflare Tunnel.
5. **Factory**: `ai-factory` is public through its GitHub mirror; its CI runs on the forge (secret
   scan, commitlint, rendering), and its release job publishes its charts as OCI artifacts.

The mirror is one-way: external contributions are accepted (**Decided**). An external
contributor opens a pull request on the public GitHub mirror, since the forge is not exposed to
the public; the owner reviews it there, then brings its commits to a branch of the forge and opens
the pull request there, keeping the author; the GitHub pull request is closed with a link
(**Proposed**). An external pull request is untrusted content: its CI runs without secrets, and Dev
reviews it without executing what it asks, before the owner validates; Ops does not review pull
requests.

Backup in v1 (**Decided**, owner, 2026-12-22, updated 2026-12-23): only the forge is backed up,
since it now holds the code, issues and pull requests: a daily `forgejo dump`, encrypted with
restic, to off-site object storage (Cloudflare R2 by default), plus the GitHub
mirror of every repository; see [Forge](#forge) and [Install and recovery](#install-and-recovery).
An instance may accept losing what its other volumes hold until backups exist. That includes the
production data of projects on `local-path` volumes, such as their Postgres: an instance that
keeps such data accepts its loss or covers it itself.

| What | How | Where | When |
| --- | --- | --- | --- |
| All repositories, issues, pull requests | Daily `forgejo dump`, encrypted with restic | Off-site object storage | v1 (**Decided**, owner, 2026-12-23) |
| Code of every repository | Push mirror | GitHub | v1 (**Decided**, owner, 2026-12-23) |
| Secrets that unlock the rest | Copies in the owner's password manager ([Secrets](#secrets)) | Outside the cluster and Git | v1 (**Decided**) |
| Other volumes (projects' data, Grafana) | K8up, each service's own declaration ([backup.md](backup.md)) | Off-site object storage | At the owner's choice (tool **Decided**, owner, 2026-12-28) |

## v1 and target

v1 takes shortcuts on redundancy, advanced security and heavy tooling (**Decided**). Every
shortcut must be removable by changing values or adding a component, without a rewrite.

| Topic | v1 | Target |
| --- | --- | --- |
| Cluster | 1 node, control plane + worker | 3 control plane nodes, workers per environment |
| Environments | `dev` / `prod` namespaces | Node pools or separate clusters |
| Storage | `local-path` | Longhorn or Ceph |
| Database | Postgres provided by the chart | CloudNativePG with replicas |
| Secrets | External store (Infisical by default) through External Secrets, for every secret; one bootstrap secret, the store credentials | Vault / OpenBao, same External Secrets manifests |
| Exposure | Ingress + cert-manager, VPN access | Dedicated load balancer, WAF if exposed |
| Monitoring | VictoriaMetrics and VictoriaLogs, short retention | Long retention, distributed storage |
| Forge | Forgejo in the cluster for every repository, SQLite, one runner with Docker-in-Docker; GitHub mirror | PostgreSQL |
| Policies | A few Kyverno rules in `audit` | Full policies in `enforce` |
| Images | Unsigned | cosign signature, SBOM |
| Backup | The forge: daily dump to off-site object storage with K8up, GitHub mirror, a restore tried once when turned on (**Decided**, owner, 2026-12-23, 2026-12-28); copies of secrets in the owner's password manager ([Secrets](#secrets)); nothing else | K8up for the other volumes, PBS |

Non-negotiable from v1: everything in Git and deployed by Argo CD; one account and minimal RBAC
per agent; Helm values separated per environment; separation between public and private
repositories; secret scan before any publication.

## Prerequisites and success criteria

Before the first commit of phase 1, a few points are settled once and for all; others can wait
for their phase.

**Blocking before the first commit**

- [ ] **Secret store credentials** (**Decided**, owner, 2026-12-23): the cluster's machine
  identity for the store, kept in the owner's password manager ([Secrets](#secrets)), outside the
  cluster and outside Git, reachable even if the factory is down.
- [ ] **Secret scan from day one**: gitleaks as a pre-commit hook and in CI on `ai-factory`,
  public from its creation.
- [ ] **`ai-factory` license** (MIT, **Decided**), with `README`, `CONTRIBUTING` and
  `SECURITY.md`.
- [ ] **Location of the briefs for Claude Code**: this product specification lives in
  `ai-factory`, the instance specification in the instance repository, both in English and
  nowhere else.

**To look at early, for the next phases**

- [ ] **LLM spending cap**: a limit at the LLM provider and a cost alert from the Ops phase.

**v1 success criteria (Proposed)**: v1 is validated when these two scenarios pass end to end.

1. Dev delivers a feature on a demo project, all the way to production through the Renovate
   pull request.
2. Ops detects a deliberately caused failure and proposes the fix in an issue; Dev implements
   it.

A full restore from the backups is no longer a v1 criterion (**Decided**, owner, 2026-12-22):
it comes with the backup, after v1.

## Build plan

Order **Proposed**; each phase is deployable and testable on its own. Phases 1 to 4 were built
on GitHub, with the former `infra` repository; the
[migration to the three layers](#migration-to-the-three-layers) moves them to the forge, and the
later phases build on the forge.

1. **Foundation**: repositories `ai-factory` (public), instance and cluster (private), a
   one-node Kubernetes cluster created by the cluster layer, Argo CD installed by
   `technocomplex install`, root application rendered from `factory.yaml`, External Secrets with the
   instance's secret store for every secret, single sign-on through Cloudflare Access.
2. **Forge and publication**: Forgejo in the cluster with its runner, the agents' forge
   accounts, branch and tag protections, mirrors to GitHub, daily dump to off-site object
   storage and the restore test, secret scan, publication by making the GitHub mirror public
   (**Decided**, owner, 2026-12-23; replaces GitHub organization, GitHub Apps, Actions and GHCR).
3. **Maintenance**: self-hosted Renovate on every repository of the forge (Argo CD manager
   configured on the Application files); shared presets in `ai-factory` (Renovate,
   semantic-release, commitlint), Copier template and `factory.yaml`.
4. **Observability**: VictoriaMetrics, VictoriaLogs, Grafana and its MCP server, default alerts
   from the template.
5. **Dev**: Orca server with Claude Code agents, console and multi-environment exposure sidecar
   adapted to the factory model (Helm chart, repository template, GitOps), needs refinement
   session, forge account, ServiceAccount limited to `dev`, previews.

   In v1, reduced scope (**Decided**): Orca stays outside the cluster and drives it from the
   outside; the Helm chart, the console and the multi-environment sidecar come after v1.
6. **Read-only Ops**: Hermes Agent, reading monitoring and the cluster, creating issues only
   (in the instance repository, see [Ops findings](#ops-and-dev-agents)), notifications by
   instant messaging.
7. **Active Ops** (**Decided**, owner, 2026-12-22: Ops proposes, Dev implements): fix, tuning
   and revert issues from Ops, implemented by Dev in `fix/*` and `tune/*` pull requests; Ops
   reviews as a comment on the issue; the check that replaces the Ops approval of mode B; Kyverno
   policies on the `factory.yaml` bounds, for every merged change.
8. **Incidents and lessons**: incident issue template, its checks (post-mortem before closing,
   dead links in runbooks), lessons merged into the runbooks.
9. **Evaluation**: v1 review, choice of the validation mode, shortcuts to remove first.

## Migration to the three layers

From the state of 2026-12-23 (forge on GitHub, an `infra` repository holding the cluster
creation, the `factory` command and the instance configuration) to the
[three layers](#architecture-three-layers) with the forge in the cluster. Order **Proposed**; each
step is a pull request or an owner action, and leaves a working factory. The running cluster is
kept: nothing here rebuilds it.

**Hand-over rule** (**Proposed**): nothing a step removes from Git is pruned while it is live.
Before a resource leaves the instance repository, it gets the sync option `Prune=false` (through
a kustomize patch, never by editing a SOPS file, whose MAC covers its metadata), the Application
that held it is deleted without cascade, and its new owner (a package, the projects
ApplicationSet, `technocomplex install`) adopts it.

1. **Cluster repository**: the owner creates it (private, on GitHub for now). The hypervisor and
   node OS code of the instance repository moves there as is: the Ansible playbooks, their
   toolbox, the node OS configuration and the cluster runbooks. Its credentials (node OS secrets,
   kubeconfig) move from SOPS to their own project in the secret store
   ([Secrets](#secrets)). It has no command of its own: a justfile whose recipes run the
   playbooks in the pinned toolbox container (prerequisites Docker and just) replaces the `vm`
   and `cluster` commands of `factory` (**Decided**, owner, 2026-12-26). The instance
   repository keeps a pointer to it.
2. **`technocomplex` in `ai-factory`**: the `factory` command moves from the instance
   repository, renamed `technocomplex` and made generic, without its `vm`, `cluster` and
   `secret set` commands; it gains its config file, `--config` and an argument for every
   parameter ([configuration](#the-factory-command)), and no longer assumes it runs from the
   instance repository; the installer installs `technocomplex` from `ai-factory` instead of
   cloning the instance repository. `install` first covers today's
   bootstrap (Argo CD, root application), still reading from GitHub.
3. **`factory.yaml`**: `ai-factory` ships the schema, the size presets and the root
   ApplicationSet that reads `factory.yaml`; the instance's values files shrink to the fields of
   `factory.yaml`, and what is generic in them (ingress, storage, Grafana and Argo CD settings)
   becomes a default of `ai-factory`. The root ApplicationSet replaces the instance's root
   application overlay (the old root Applications are deleted without cascade) and reads
   `factory.yaml` from GitHub until Argo CD switches to the forge. The Application of the
   instance's remaining manifests (its SOPS Secrets and project Applications) stays, applied by
   `technocomplex install`, until steps 5 and 12 empty it.
4. **Single sign-on**: Cloudflare Access as the OIDC provider of each tool, one Cloudflare
   Access SaaS (OIDC) application per tool, each tool keeping its local admin login for
   break-glass ([Single sign-on](#single-sign-on)). Argo CD and Grafana already have theirs;
   Forgejo gets its own: the owner creates its Cloudflare application, stores its client with
   `technocomplex secrets`, and the instance turns `applications.forgejo.sso` on.
5. **Secrets out of SOPS**: every SOPS-encrypted secret of the instance repository is created
   in the secret store, and each SOPS file is removed only once its replacement is live (an
   `ExternalSecret`, such as the single sign-on clients of Argo CD and Grafana, or nothing when
   its user is gone), since Argo CD prunes what leaves Git; the store credentials are kept from being
   pruned and from then on are owned by `technocomplex install`, and Argo CD's GitHub deploy key
   moves to the store until step 11. Then `.sops.yaml`, ksops in Argo CD and the `sops-age` Secret
   are removed, and the age key is retired from the password manager once no SOPS file is in use,
   the cluster repository's included.
6. **Forge package**: `ai-factory` ships the Forgejo Application (off by default), the runner
   and its tools image, the BuildKit service, the backup CronJob (dump, restic, off-site
   upload), the restore test, and the `backup`, `restore-forge` and `restore-test` commands;
   and self-hosted Renovate as a package.
7. **Forge on, empty**: the instance turns the forge on in `factory.yaml`, with its secrets in
   the store and its off-site bucket (created by the owner). Backups run, and a first restore
   test passes before any repository moves.
8. **Accounts and protections**: the Dev, Ops, Renovate and mirror accounts, their tokens in the
   secret store, branch and tag protections from the forge package.
9. **Repositories move**, one at a time, projects first, then `ai-factory`, the cluster
    repository, and the instance repository last: Forgejo's migration from GitHub imports the
    code, issues, pull requests, labels and milestones; the GitHub repository becomes its mirror
    (push mirror of every branch and tag, public or private), with a ruleset that lets only the
    mirror identity push. CI runs on the forge from then on (the workflows move to
    `.forgejo/workflows/`, or stay in `.github/workflows/`, which Forgejo reads too), once they
    run on the `docker` label (or `host`, for the tools image) and build images with the
    runner's Docker daemon ([runner](#actions-runner)); GitHub Actions stays only for what the
    forge cannot run, the macOS installer test.
10. **Agents switch**: Orca points at the forge (`ORCA_GITEA_API_BASE_URL`, Dev's forge token)
    and Ops at the forge's API; the wake of Dev moves to a forge webhook or a schedule
    ([Forge](#forge)).
11. **Argo CD switches**: `technocomplex install`, run again, points the root ApplicationSet and the
    repository credentials at the forge; the GitHub deploy key (in the secret store since step
    5) is deleted, and a read-only GitHub token stays in the secret store for
    `technocomplex forge-rescue`.
12. **Projects declare themselves**: `ai-factory` ships the projects ApplicationSet; each project
    repository gets its `chart/values-<environment>.yaml`, its production pin and its own
    `ExternalSecret` manifests; its old Application and namespace are handed over to the
    ApplicationSet ([hand-over rule](#migration-to-the-three-layers)), then removed from the
    instance repository with its values, which then holds only `factory.yaml`.
13. **Recovery drill**: the full [recovery](#recovery) on a throwaway cluster, from the dump and
    then from the mirror, with only the store credentials pasted from the password manager.
14. **Clean-up**: the GitHub Apps and machine account of the agents, the GitHub rulesets applied
    by code, the hosted Renovate app and the GitHub-specific docs and scripts are removed.

Reused as is: the charts, Argo CD applications, default values, policies, presets and template of
`ai-factory`; Infisical and External Secrets, which now carry every secret; the Ansible code and
toolbox, which only move; the one-line installer pattern.

Obsolete: SOPS, age, ksops and `factory secret set`; the rule that kept bootstrap secrets in
SOPS, single sign-on included; the [values contract](values-contract.md) and the per-package
values files of the instance; the instance's list of projects; the GitHub identities of the
agents (GitHub Apps, then the Dev machine account with a fine-grained token) and their keys in
the secret store; the GitHub rulesets applied by code for the agents; the accepted risk of no
branch limits on private GitHub repositories; the hosted Renovate app; GHCR for private images;
"Forgejo for projects only, never the factory".

## Open questions

Points still to decide.

- [ ] Validation mode: exact list of the mode B categories, what replaces the Ops approval now
  that Ops cannot approve a pull request, and testing the rollback before enabling it.
- [ ] How Dev receives its work: how Orca concretely implements the refinement session and the
  pickup of issues on the forge (Orca has no Forgejo issue integration or trigger: Forgejo
  webhook to an Orca automation's webhook, or a schedule, see [Forge](#forge))?
- [ ] Default allowlist of the tuning allowed in `factory.yaml`.
- [ ] Release cadence: weekly, daily or on demand only?
- [ ] Pre-releases with semantic-release: exact mechanism to cut an `-rc.N` on demand from
  `main`, to validate with a test.
- [ ] Three layers and forge: the points below have a **Proposed** default in this brief and
  wait for the owner's confirmation:
  - `technocomplex` configuration: the default location of its config file, its keys and the
    names of the matching arguments ([The factory command](#the-factory-command));
  - cluster credentials: the cluster repository's justfile recipes read the cluster layer's
    credentials from the secret store with the owner's own login ([Secrets](#secrets));
  - `factory.yaml`: the field names and the escape hatch `packages.<name>.values`;
  - projects: the production pin in the project repository (`deploy/prod.yaml`), moved by a
    Renovate pull request the owner merges, now that the instance no longer lists projects;
  - single sign-on: the owner as the only admin, by subject, in each tool; the local admin
    accounts as break-glass;
  - Forgejo on SQLite in v1 (recommended), PostgreSQL with the target;
  - runner (Docker-in-Docker is decided): mutual TLS and per-repository caches for the optional
    BuildKit service, and its pod's security settings;
  - mirrors: decided (owner, 2026-12-28), the built-in push mirror of every branch and tag,
    public or private;
  - external pull requests: opened on the GitHub mirror, brought to the forge by the owner;
  - backup: K8up and restic encryption, 7 daily and 4 weekly snapshots; a restore tried once when
    the backups are turned on (no monthly test, owner, 2026-12-28) and full drill twice a year;
  - migration: import issues and pull requests from GitHub with Forgejo's migration (recommended),
    rather than code only;
  - forge identities and their protections as described in [Forge](#forge);
  - Dev's wake: Forgejo webhook to an Orca automation's webhook, with a schedule as the fallback.
- [ ] Orca in the cluster, after v1 (in v1, Orca stays outside the cluster): packaging the
  AppImage as a container (without a display), persistent volume for sessions and worktrees,
  exposing the console behind the VPN or the tunnel, Claude Code authentication stored in the secret
  store.

## Sources

- [Hermes Agent: documentation](https://hermes-agent.nousresearch.com/docs)
- [Orca: stablyai/orca](https://github.com/stablyai/orca)
- [Talos Linux](https://www.talos.dev/)
- [Renovate: Argo CD manager](https://docs.renovatebot.com/modules/manager/argocd/)
- [Semantic Versioning 2.0.0](https://semver.org/)
- [semantic-release: commit-analyzer](https://github.com/semantic-release/commit-analyzer)
- [semantic-release: Gitea plugin](https://www.npmjs.com/package/@saithodev/semantic-release-gitea)
- [Trunk-based development: short-lived feature branches](https://trunkbaseddevelopment.com/short-lived-feature-branches/)
- [gitea-mq: merge queue for Gitea and Forgejo](https://github.com/Mic92/gitea-mq/wiki)
- [Forgejo: documentation](https://forgejo.org/docs/latest/)
- [Forgejo: runner installation](https://forgejo.org/docs/latest/admin/actions/runner-installation/)
- [Forgejo: Helm chart](https://code.forgejo.org/forgejo-helm/forgejo-helm)
- [Kubernetes: Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/)
- [Cloudflare R2: pricing](https://developers.cloudflare.com/r2/pricing/)
- [restic](https://restic.net/)
