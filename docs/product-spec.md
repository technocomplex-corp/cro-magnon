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
repositories are published after a secret scan, and the daily encrypted dump of the forge to off-site object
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
        mirror["GitHub mirror: private repositories, and public ones after a secret scan"]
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

`ai-factory` is a monorepo (**Decided**): the factory code, the `factory` command, shared
presets (`presets/`) and the project template (`template/`, generated with Copier, which can
also update existing projects). It carries a single version for the whole factory.

## Architecture: three layers

The factory is split into three layers, each in its own repository, each knowing only the layer
below it through a small contract (**Decided**, owner, 2026-12-23, for the cluster and factory
layers; the instance layer is **Proposed** until the owner decides its scope). This replaces the former
`infra` repository, which held everything about one installation, from the hypervisor to the
Helm values.

```mermaid
flowchart TB
    subgraph cluster_layer["1. Cluster layer: cluster repository (private)"]
        ansible["Ansible, run from the owner's machine in Docker"]
        k8s["A Kubernetes API that answers, and its kubeconfig"]
    end
    subgraph factory_layer["2. Factory layer: ai-factory (public)"]
        cmd["factory command: install, status, upgrade, backup, restore"]
        packages["Helm packages: Argo CD, forge, monitoring, secret stores, Ops, Dev, ..."]
    end
    subgraph instance_layer["3. Instance layer: instance repository (private)"]
        config["Configuration of one installation (scope Proposed)"]
    end
    ansible --> k8s
    k8s -- "kubeconfig" --> cmd
    config -- "read by" --> cmd
    cmd -- "installs Argo CD and the forge" --> packages
    config -- "Argo CD syncs from it" --> packages
```

| Layer | What it does | Where | Tool | Status |
| --- | --- | --- | --- | --- |
| 1. Cluster | Creates the machines and the Kubernetes cluster, up to a Kubernetes API that answers; upgrades the node OS and Kubernetes | A private **cluster repository** per installation | Ansible, stateless, run from the owner's desktop or laptop on the LAN or the VPN, Docker as the only prerequisite | **Decided** (owner, 2026-12-23) |
| 2. Factory | An aggregation of Helm packages (Argo CD, the forge, monitoring, secret stores, Ops, Dev, ...) plus the cluster configuration the factory manages (namespaces, policies, storage class, ingress); installs on any existing Kubernetes cluster | `ai-factory` (public): charts, Argo CD applications, default values, the `factory` command | The `factory` command for what must exist before Argo CD; Argo CD for everything else | **Decided** (owner, 2026-12-23) |
| 3. Instance | The configuration of one installation; what it holds exactly is not settled | A private **instance repository** per installation | Git, read by the `factory` command and by Argo CD | **Proposed** (pending the owner's decision) |

**Contract between the cluster and the factory** (**Proposed**): the cluster layer hands over a
kubeconfig with cluster-admin rights and a cluster whose nodes are Ready with a working network
(CNI). Everything above that (storage class, ingress controller, cert-manager, policies) is a
factory package. A setting that only the cluster can provide, such as the Pod Security level of
the node OS or an extra disk for media, is the cluster layer's job and is named in the instance
specification. The factory never calls the hypervisor or the node OS API.

**Contract between the factory and the instance** (**Proposed**, pending the owner's decision
on the instance layer): until it is settled, the [values contract](values-contract.md) applies as
it is: the instance repository pins `ai-factory` by version tag and layers its values on the
defaults of each package.

### Repositories

| Repository | Role | Visibility | Hosted on | Status |
| --- | --- | --- | --- | --- |
| `ai-factory` (`cro-magnon`) | Factory layer: charts, Argo CD applications (`apps/`), root application (`bootstrap/`), default values (`values/`), Kyverno policies (`policies/`), shared presets (`presets/`), Copier template (`template/`), the `factory` command, docs | Public | The forge, mirrored to GitHub, where it stays publicly visible | **Decided** (owner, 2026-12-23) |
| Instance repository | Instance layer: the configuration of one installation (scope **Proposed**) | Private | The forge, mirrored to a private GitHub repository | **Proposed** |
| Cluster repository | Cluster layer: hypervisor and node OS automation (for example Proxmox and Talos), the cluster's own encrypted credentials (node OS secrets, kubeconfig) | Private | The forge, mirrored to a private GitHub repository | **Decided** (owner, 2026-12-23) |
| Projects | One repository per project, from the template | Private or public | The forge, mirrored to GitHub (public once published) | **Decided** (owner, 2026-12-23) |

All repositories, the factory's own included, live on the forge in the cluster (**Decided**,
owner, 2026-12-23). The chicken-and-egg problem this raises (the forge holds the configuration
that installs the forge) is solved by the [recovery sequence](#recovery): the `factory` command
reads the instance configuration from a local clone or from the GitHub mirror, never from the
forge it is about to install.

**Agents do not merge on the factory** (**Decided**): `ai-factory`, the instance repository and
the cluster repository define their own guardrails, so only the owner merges there. Ops may open
issues there, and Dev issues and pull requests (**Decided**), for example a factory fix after a
production incident. Ops findings about an instance go to the instance repository (see
[Ops and Dev agents](#ops-and-dev-agents)).

Superseded (owner, 2026-12-23): the factory "has 2 fixed repositories, hosted outside the
cluster so that Argo CD reads them directly"; GitHub as the forge of v1; Forgejo "for projects
only, never the factory"; the instance repository holding cluster creation (Proxmox, Talos). The
cluster creation code moves to the cluster repository, and the `factory` command moves from the
instance repository to `ai-factory` (see [Migration](#migration-to-the-three-layers)).

## The factory command

`factory` is the single entry point of the owner for the factory layer (**Decided**, owner,
2026-12-23): it installs, inspects, upgrades, backs up and restores a factory on an existing
cluster. It does **not** create, upgrade or destroy the cluster: that is the cluster layer, with
its own entry point in the cluster repository.

It lives in `ai-factory` (**Decided**, owner, 2026-12-23), versioned with the factory, and keeps
today's constraints (**Decided**): runs from the owner's desktop or laptop, on the LAN or the VPN
only; Docker is the only prerequisite besides bash and git, every tool (kubectl, helm, sops, age,
restic, yq) runs in a toolbox image built locally; stateless: it reads the real state from the
cluster and the configuration on every run.

Inputs (**Proposed**): a kubeconfig (from the cluster layer), the age private key of the instance
(`~/.config/sops/age/keys.txt`, mounted read-only only for the commands that decrypt), and the
instance configuration, from a local clone of the instance repository (`--config <path>`), or
cloned on the fly from the forge or, when the forge is down, from its GitHub mirror. Which
`ai-factory` version runs is the one the instance pins: the command checks out that tag before
it acts, so that the installed packages and the command agree.

Subcommands (**Proposed**):

| Subcommand | What it does |
| --- | --- |
| `factory doctor` | Checks the machine (bash, git, Docker), the age key, the instance configuration, whether the Kubernetes API answers; changes nothing |
| `factory install` | Installs the factory on a cluster: Argo CD and the out-of-band secrets, then the forge, restored when a dump exists, then hands everything else to Argo CD ([sequence](#install)). Idempotent: a second run changes only what is missing |
| `factory status` | Health of the factory: Argo CD Applications, forge, mirrors, age of the last forge backup and of the last restore test, pinned and latest `ai-factory` versions |
| `factory upgrade` | Runs the steps of a new `ai-factory` version that Argo CD cannot do alone (a migration named in the release notes), after the pull request that moves the pin is merged; does nothing when the version has none. The version itself changes only through that pull request: a merged pull request is the deployment |
| `factory backup` | Starts a forge backup now and lists the last snapshots |
| `factory restore-forge` | Restores the forge from a snapshot of its dump (the latest by default), then reconciles it with the GitHub mirror ([recovery](#recovery)); `--from-mirror` recreates the repositories from the GitHub mirror instead |
| `factory restore-test` | Runs the [restore test](#restore-test) now |
| `factory forge-rescue` | Brings a broken forge back from the GitHub mirrors while the cluster runs ([recovery](#recovery)) |
| `factory secret set` | Encrypts a bootstrap secret with SOPS into the instance repository, to commit through a pull request |
| `factory self-update` | Updates the command (today's `factory update`) |
| `factory shell` | Debugging shell in the toolbox |

The one-line installer of the command stays in `ai-factory` ([`install/`](../install/)); once the
command moves, it clones `ai-factory` (public) and records where the instance configuration is,
instead of cloning the instance repository (**Proposed**).

## Install and recovery

### Install

A first install, on a new cluster with no forge yet (**Proposed**, order **Decided**, owner,
2026-12-23):

1. **Cluster layer**: the cluster repository creates the cluster and hands over its kubeconfig.
2. **`factory install`** reads the instance configuration from a local clone (or the GitHub
   mirror) and:
   1. creates the out-of-band Secrets that must exist before Argo CD can read and decrypt Git:
      the age key (`sops-age`) and the forge's bootstrap secrets, decrypted locally from the
      instance configuration;
   2. installs Argo CD with `helm install` (same chart, version and values as its Application,
      so that Argo CD adopts it, as today);
   3. installs the forge with `helm install`, from the same chart, version and values as the
      forge's Argo CD Application, which adopts it later in the same way;
   4. when no dump exists (a first install), creates the organization and Argo CD's read-only
      account, and pushes the repositories into the forge from their GitHub copies; when a dump
      exists, restores it (see [Recovery](#recovery)). Every other account, team, protection and
      mirror is left to the Job of the forge package, once Argo CD runs (see [Forge](#forge));
   5. creates Argo CD's repository credentials for the forge and applies the root application,
      which points at the instance repository **on the forge**, through its in-cluster address;
   6. waits until every Application is Synced and Healthy, then turns mirroring on.
3. **Argo CD** syncs everything else from the instance repository on the forge: from then on, a
   merged pull request is the deployment.

The step-by-step procedure that `factory install` automates stays in
[bootstrap.md](bootstrap.md), as the reference and the fallback.

### Recovery

When the cluster or the forge is lost (**Decided**, owner, 2026-12-23):

1. **Cluster layer**: the cluster repository recreates the cluster (from a local clone, or from
   its GitHub mirror).
2. **`factory install`** reads the instance configuration from a local clone or the GitHub
   mirror, installs Argo CD and the forge, and **restores the forge from its latest dump**
   (`factory restore-forge`, called by `install` when a dump exists).
3. **Reconcile with the mirror** (**Proposed**): the dump is up to a day old, while the GitHub
   mirror may hold newer commits pushed before the loss. Before mirroring is turned back
   on, `restore-forge` fetches each repository from its mirror and fast-forwards every branch and
   tag that is strictly ahead on the mirror; it reports any branch that diverged and changes
   nothing on it. Mirroring stays off until this step is done: turned on earlier, it would push
   the older refs of the dump over the newer ones on GitHub. Since the dump brings its push
   mirrors back already configured, `restore-forge` starts the restored forge with mirroring
   turned off in its configuration and Actions turned off (so that no publication job runs
   either), and `install` turns both on only after the reconcile.
4. **Argo CD** is pointed at the forge and syncs the rest.

**Fallback when the dump is unusable** (**Decided**, owner, 2026-12-23):
`factory restore-forge --from-mirror` recreates every repository from its GitHub mirror. The code
and its full history are kept; the issues, pull requests, comments, wikis and forge settings
held only by the forge are lost. Accounts, teams, branch protections and mirrors are
recreated from the instance configuration, which therefore describes them as code
(**Proposed**).

**Forge down while the cluster runs** (**Proposed**): if a merged change breaks the forge (a
chart upgrade that crashes it, for example), Argo CD can no longer read Git and no pull request
can be opened to revert it. `factory forge-rescue` then follows the pattern of the Ops emergency
mode: it turns off the automatic sync of the forge Application, points its sources at the GitHub
mirrors and syncs it at the last revision under which the forge was healthy. Once the forge
answers, the revert goes through a pull request as usual, and the Application returns to the
forge and to automatic sync.

What to keep outside the cluster for a recovery (**Proposed**, following the
[secret rule](#secrets)): the age private key, the credentials of the off-site bucket and the
restic repository password (without it, no snapshot can be read), in the owner's password
manager; the forge's secret key (it decrypts the credentials stored in
its database, such as the push mirror tokens) and admin credentials, SOPS-encrypted in the
instance repository.

### Restore test

A backup counts only once a restore has worked (**Decided** on the principle, owner,
2026-12-23; mechanism **Proposed**):

- **Monthly automated test**: a CronJob restores the latest snapshot into a throwaway namespace,
  with the push mirrors, webhooks, Actions and outgoing mail of the copy turned off (so that the
  copy never pushes to GitHub or wakes an agent), checks that every repository is there, that the
  head of `main` of the factory's repositories matches the live forge or is at most one day
  behind, and that the number of issues is close to the live one, then deletes the namespace. It
  exposes the result and its date as a metric: Ops raises an alert when the last success is
  older than 35 days, or when the last backup is older than 36 hours.
- **Full drill, twice a year, by the owner**: the [recovery](#recovery) sequence end to end on a
  throwaway cluster (kind, or a test VM of the cluster layer), with `factory restore-test --full`;
  its result is recorded in an issue of the instance repository.

## Forge

The forge is a package of the factory, installed in the cluster (**Decided**, owner,
2026-12-23). It hosts every repository, the factory's own included, with its issues, pull
requests, CI (Actions), branch and tag protections and container registry.

| Topic | Choice | Status |
| --- | --- | --- |
| Software | [Forgejo](https://forgejo.org/), official Helm chart; Gitea only if Orca did not work with Forgejo, which it does (see below) | **Decided** (owner, 2026-12-23) |
| Database | SQLite in v1 (one file, included in the dump); PostgreSQL with the target | **Proposed** |
| Storage | One volume on the factory's storage class | **Proposed** |
| GitHub | A mirror of every repository: public repositories stay public there, private ones stay private; GitHub is no longer the forge | **Decided** (owner, 2026-12-23); how each is mirrored **Proposed** (below) |
| Backup | Daily `forgejo dump` to off-site object storage, Cloudflare R2 by default (free tier, 10 GB), encrypted with restic; retention 7 daily and 4 weekly snapshots | **Decided** (owner, 2026-12-23); restic and retention **Proposed** |
| Restore | `factory restore-forge`; fallback from the GitHub mirror; monthly restore test | **Decided** (owner, 2026-12-23); details **Proposed** |
| CI | Forgejo Actions, one runner in the cluster ([runner](#actions-runner)) | **Proposed** |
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

**Mirror to GitHub** (**Proposed** for the details), two ways depending on the visibility of
the GitHub repository:

- **Private repositories**: Forgejo's built-in push mirror, synced on every push and at least
  hourly. It copies every branch and tag, which is harmless on a private repository.
- **Public repositories** (`ai-factory` and the published projects): a publication job of the
  forge's CI pushes `main` and the tags only, after the secret scan of that commit has passed.
  The built-in push mirror stays ruled out there, because it copies every branch at once,
  before any scan: a secret pushed by mistake to a branch would be public within seconds. So a
  red scan still means that nothing leaves. A recovery from a public mirror gets `main` and the
  tags back, not the short-lived branches.

Both use a GitHub token limited to the mirror repositories, kept in the secret store (the Job of
the forge package sets the mirrors up after External Secrets runs). Nobody pushes to the mirrors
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
| Dev | Write on every repository: `ai-factory`, the instance and cluster repositories, the projects | Repository and issue read and write; no admin, no organization, no package write | Cannot push to `main` or create a tag (branch and tag protection), cannot merge on the factory's repositories; works on its branches `feat/*`, `fix/*`, `tune/*` |
| Ops | Read on every repository, which on Forgejo still lets it open and comment on issues | Repository read, issue read and write | Cannot push any branch or approve a pull request: it has no write permission; its account may create no repository (limit of 0), so it cannot open a pull request from a fork either |
| Renovate | Write on every repository | Repository and issue read and write | Its branches `renovate/*` only |
| Mirror | None on the forge; push on the GitHub mirrors only | GitHub token, contents write on the mirrors | Only identity allowed to push to GitHub |
| Argo CD | Read on the repositories it deploys (`ai-factory`, the instance repository, the projects' charts) | Repository read | Reads only; created by `factory install`, its token is a bootstrap secret |
| Release | Write on the repositories that release | Repository write, package write | With the owner, the only identity allowed to push tags `v*` and the release commit on `main`; used only by the release job of the forge's CI |

Accounts, teams, branch and tag protections and push mirrors are described as code in the
instance configuration and applied through the Forgejo API by a Job of the forge package, so that
a merged pull request changes them (**Proposed**), never by hand: `main` protected with required checks and
the owner's approval, tags `v*` protected for the owner and the release job. Limiting Dev to its
own branch prefixes depends on how Forgejo matches overlapping protection patterns: to check at
implementation, with the instructions of Dev as the fallback. The Dev and Ops tokens live in
Infisical, with a copy in the owner's password manager, like the GitHub App keys before them.

### Actions runner

Talos, like a cluster with the `baseline` Pod Security level, runs no privileged pod by default,
and no node has a Docker daemon. Proposed runner mode (**Proposed**):

- **v1**: one [Forgejo runner](https://forgejo.org/docs/latest/admin/actions/runner-installation/)
  in its own namespace, with a Docker-in-Docker sidecar, the mode Forgejo documents for
  Kubernetes. The sidecar is privileged, so that namespace alone is labelled
  `pod-security.kubernetes.io/enforce: privileged`, with a Kyverno exception scoped to it; one
  job at a time, jobs run in containers, images built with `docker buildx`. The runner takes jobs
  only from the forge's own repositories, whose pull requests come from the owner and the agents:
  external pull requests arrive on GitHub and are brought over by the owner after review, so no
  untrusted code runs on it unreviewed.
- **Target**: no privileged pod: rootless BuildKit in user namespaces (`hostUsers: false`) once
  the cluster's Kubernetes and node OS support them, or jobs run directly in the runner container
  (`host` label) with rootless BuildKit for image builds.
- **Kept on GitHub**: what needs a runner the forge does not have, such as the macOS run of the
  installer test, runs on the GitHub mirror of `ai-factory` with GitHub Actions; it reports there
  and blocks nothing on the forge.

The runner and its builds take memory: the instance checks the size of its nodes before turning
it on.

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
| Secrets | Agent tokens, publication keys, application credentials | An external secret store read by External Secrets Operator, Infisical (Cloud) as the default provider; SOPS + age, decrypted in Argo CD by ksops, for the bootstrap secrets only (v1); Vault / OpenBao (target) ([details](#secrets)) | **Decided** (owner, 2026-12-22) |
| Exposure | Ingress, TLS, remote access | Ingress + cert-manager; access through VPN or tunnel | **Proposed** |
| Storage | Volumes for monitoring | `local-path` (v1); Longhorn or Ceph (target) | **Proposed** |
| Backup | Repositories, volumes, cluster | v1: the forge only, with a daily dump to off-site object storage and the GitHub mirror ([Forge](#forge), **Decided**, owner, 2026-12-23); no backup of the other volumes (**Decided**, owner, 2026-12-22); copies of key secrets in the owner's password manager ([Secrets](#secrets), **Decided**, owner, 2026-12-22, #63); restic of the other volumes to off-site object storage after v1; Velero (target) | **Decided** (v1); **Proposed** (after v1) |

### Secrets

**The rule** (**Decided**, owner, 2026-12-22, [#63](https://github.com/technocomplex-corp/cro-magnon/issues/63)), for an instance that uses a
store: a secret goes in SOPS only if it is needed to start the cluster, or to repair it when the
store or External Secrets is down; everything else goes in the store. Test: (1) is it needed
before External Secrets has read the store? (2) if the store or External Secrets is down, does the
owner need it to diagnose or repair? Yes to either means SOPS, otherwise the store. So a new
secret goes to the store by default, and a pull request that puts one in SOPS says why; the SOPS
list stays short: it grows only at installation or through such a pull request. Backup copies of
secrets go in the owner's password manager: the age private key and the store credentials, which
unlock everything else, and each value that lives only in the store and cannot be recreated at its
source. The other SOPS files need no copy, since the age key decrypts them; working copies, such as the Kubernetes Secrets in the cluster, are not
backups.

Two kinds of secrets (**Decided**, owner, 2026-12-22):

- **Bootstrap secrets**: what must exist before the cluster, Argo CD or External Secrets runs,
  or what the owner needs to diagnose or repair the cluster while the store or External Secrets
  is down: the
  cluster's own credentials (for example the kubeconfig and the secrets of the node operating
  system, committed in the cluster repository), the Argo CD repository credentials for the forge
  (Argo CD needs them to read Git, so before it can deploy External Secrets), the forge's own
  secrets that `factory install` needs before Argo CD runs (its secret key, its admin
  credentials, the credentials of its off-site bucket and the restic repository password,
  **Proposed**, 2026-12-23), the
  credentials External Secrets uses to read the store, and the single sign-on of Argo CD. Except
  the cluster's own credentials, they are committed in the instance repository encrypted with
  SOPS and age. The repository credentials are decrypted and applied at bootstrap by
  `factory install` (by hand in the fallback of [bootstrap.md](bootstrap.md)), like the age
  private key, which never enters Git; the others are decrypted in
  Argo CD by ksops. The age private key and the store credentials have a backup copy in the
  owner's password manager, outside the cluster and outside Git, reachable even if the factory is
  down.
- **Every other secret** lives in an external secret store and reaches the cluster through
  [External Secrets Operator](https://external-secrets.io/), an `ai-factory` component that is off
  until the instance configures a store. Git holds only the `ExternalSecret` manifests (which key
  of the store becomes which Kubernetes Secret), never the values. Adding a secret: create it in
  the store, declare it in an `ExternalSecret`, Argo CD syncs; no commit of its value. The
  instance provides the store definitions (`ClusterSecretStore`) and their credentials;
  `ai-factory` ships nothing specific to one installation. Secret values are the one exception to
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
way (**Proposed**): Dev posts the link of its pull request in the `infra` issue; the pull request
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
| Push a branch | No | `feat/*`, `fix/*`, `tune/*` | `renovate/*` | Yes | No |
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
  issue, within the `factory.yaml` bounds, its own non-production pull requests and the docs.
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
4. Ops reviews the pull request from an operations angle and gives its verdict as a comment on
   the issue it closes.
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
3. Dev implements it in a `tune/*` pull request in the repository that holds the value: `infra`
   for an instance value, which may name instance details since it is private; a project or
   `ai-factory` for a default, which names none. Ops reviews, the owner validates, Argo CD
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
  `tune/` (Dev, on an Ops issue), `chore/`, `docs/`, `ci/`, `test/`, `perf/` when they
  describe the change better, and `renovate/`. [CONTRIBUTING.md](../CONTRIBUTING.md) is the reference.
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
| Release, scheduled or on demand | semantic-release + heavy pipeline (multi-architecture, end-to-end tests; target: cosign and SBOM) | Image `X.Y.Z`, `X.Y`, `X`; chart `X.Y.Z` | `prod`, through a Renovate pull request in `infra` merged by the owner |

Going to production remains a pull request: Renovate detects the new version in `infra`, the
owner reviews and merges, Argo CD deploys.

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
   `main` before the publication job; if it is red, nothing leaves.
2. **Code**: every repository is mirrored to GitHub ([Forge](#forge)); publishing a project means
   making its GitHub mirror public, after a secret scan of its whole history, and switching it
   from the built-in push mirror to the publication job, which pushes `main` and the tags only,
   after the scan.
3. **Images**: on a version tag, build on the forge's runner and push to the forge's registry;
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
| Other volumes (projects' data, Grafana) | restic | Off-site object storage | After v1 (**Proposed**) |

## v1 and target

v1 takes shortcuts on redundancy, advanced security and heavy tooling (**Decided**). Every
shortcut must be removable by changing values or adding a component, without a rewrite.

| Topic | v1 | Target |
| --- | --- | --- |
| Cluster | 1 node, control plane + worker | 3 control plane nodes, workers per environment |
| Environments | `dev` / `prod` namespaces | Node pools or separate clusters |
| Storage | `local-path` | Longhorn or Ceph |
| Database | Postgres provided by the chart | CloudNativePG with replicas |
| Secrets | External store (Infisical by default) through External Secrets; SOPS + age for the bootstrap secrets only | Vault / OpenBao, same External Secrets manifests |
| Exposure | Ingress + cert-manager, VPN access | Dedicated load balancer, WAF if exposed |
| Monitoring | VictoriaMetrics and VictoriaLogs, short retention | Long retention, distributed storage |
| Forge | Forgejo in the cluster for every repository, SQLite, one runner; GitHub mirror | PostgreSQL, rootless runners |
| Policies | A few Kyverno rules in `audit` | Full policies in `enforce` |
| Images | Unsigned | cosign signature, SBOM |
| Backup | The forge: daily dump to off-site object storage, GitHub mirror, monthly restore test (**Decided**, owner, 2026-12-23); copies of secrets in the owner's password manager ([Secrets](#secrets)); nothing else | restic of the other volumes, scheduled Velero, PBS |

Non-negotiable from v1: everything in Git and deployed by Argo CD; one account and minimal RBAC
per agent; Helm values separated per environment; separation between public and private
repositories; secret scan before any publication.

## Prerequisites and success criteria

Before the first commit of phase 1, a few points are settled once and for all; others can wait
for their phase.

**Blocking before the first commit**

- [ ] **SOPS age key** (**Decided**): stored outside the cluster and outside Git, with a backup
  copy in the owner's password manager ([Secrets](#secrets)), reachable even if the factory is
  down. Create `.sops.yaml` before the first bootstrap secret.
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
   `factory install`, root application, SOPS for the bootstrap secrets, External Secrets with
   the instance's secret store for the others.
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

1. **Cluster repository**: the owner creates it (private, on GitHub for now). The hypervisor and
   node OS code of the instance repository moves there as is: the Ansible playbooks, their
   toolbox, the node OS configuration and its encrypted credentials, the cluster runbooks. It
   gets its own entry point for `vm` and `cluster` commands. The instance repository keeps a
   pointer to it.
2. **`factory` command in `ai-factory`**: the command moves from the instance repository,
   without its `vm` and `cluster` commands, and gains `--config`; the installer clones
   `ai-factory` instead of the instance repository. `install` first covers today's bootstrap
   (Argo CD, root application), still reading from GitHub.
3. **Forge package**: `ai-factory` ships the Forgejo Application (off by default), the runner,
   the backup CronJob (dump, restic, off-site upload), the restore test, and the `backup`,
   `restore-forge` and `restore-test` commands; and self-hosted Renovate as a package.
4. **Forge on, empty**: the instance turns the forge on, with its bootstrap secrets in SOPS and
   its off-site bucket (created by the owner). Backups run, and a first restore test passes
   before any repository moves.
5. **Accounts and protections**: the Dev, Ops, Renovate and mirror accounts, their tokens in the
   secret store, branch and tag protections from the instance configuration.
6. **Repositories move**, one at a time, projects first, then `ai-factory`, the cluster
   repository, and the instance repository last: Forgejo's migration from GitHub imports the
   code, issues, pull requests, labels and milestones; the GitHub repository becomes its mirror
   (push mirror, or publication job for a public one), with a ruleset that lets only the
   mirror identity push. CI runs on the forge from then on (the workflows move to `.forgejo/workflows/`, or stay in `.github/workflows/`, which
   Forgejo reads too); GitHub Actions stays only for what the forge cannot run (macOS).
7. **Agents switch**: Orca points at the forge (`ORCA_GITEA_API_BASE_URL`, Dev's forge token)
   and Ops at the forge's API; the wake of Dev moves to a forge webhook or a schedule
   ([Forge](#forge)).
8. **Argo CD switches**: `factory install`, run again, points the root application and the
   repository credentials at the forge; the GitHub repository credentials are deleted.
9. **Recovery drill**: the full [recovery](#recovery) on a throwaway cluster, from the dump and
   then from the mirror.
10. **Clean-up**: the GitHub Apps and machine account of the agents, the GitHub rulesets applied
    by code, the hosted Renovate app and the GitHub-specific docs and scripts are removed.

Reused as is: the charts, Argo CD applications, default values, policies, presets and template of
`ai-factory`; the [values contract](values-contract.md) (only the repository URLs change); the
secret rule, SOPS and age with the same key, Infisical and External Secrets; the Ansible code and
toolbox, which only move; the one-line installer pattern.

Obsolete: the GitHub identities of the agents (GitHub Apps, then the Dev machine account with a
fine-grained token) and their keys in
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
  - entry point of the cluster repository: its own wrapper (`vm` and `cluster` commands, its own
    toolbox), with the same age key as the instance (recommended), rather than a `factory`
    subcommand, which the owner ruled out;
  - Forgejo on SQLite in v1 (recommended), PostgreSQL with the target;
  - runner: Docker-in-Docker sidecar in one privileged namespace in v1 (recommended), rootless
    BuildKit as the target;
  - mirrors: built-in push mirror for private repositories, a publication job pushing `main` and
    the tags after the secret scan for public ones (recommended), rather than the built-in push
    mirror everywhere, which would publish every branch before any scan;
  - external pull requests: opened on the GitHub mirror, brought to the forge by the owner;
  - backup: restic encryption, 7 daily and 4 weekly snapshots; restore test monthly (automated)
    and full drill twice a year;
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
