# AI Factory: technical architecture (product specification)

A context brief for building a self-hosted AI factory: a Kubernetes cluster where an Ops agent
watches, a Dev agent builds, a GitOps tool deploys, and where the factory and some projects are
published on a public Git host. Nothing is frozen: this brief will be reworked. It stays
generic: anything specific to one installation (hypervisor, cluster creation, network, keys,
accounts) belongs in the instance specification, which lives in the private infra repository.

This document is the product specification, and its only source (**Decided**, owner,
2026-12-22): change it through a pull request. In this repository, `ai-factory` is the role of `cro-magnon`, and `infra` is the private infra
repository (see the [README](../README.md#repositories)).

## Contents

- [How to read this brief](#how-to-read-this-brief)
- [Goal and principles](#goal-and-principles)
- [Overview](#overview)
- [Technical foundation](#technical-foundation)
- [Components](#components)
- [Ops and Dev agents](#ops-and-dev-agents)
- [Workflows](#workflows)
- [Repository template and factory.yaml](#repository-template-and-factoryyaml)
- [Repository standard and releases](#repository-standard-and-releases)
- [Public publication and backup](#public-publication-and-backup)
- [v1 and target](#v1-and-target)
- [Prerequisites and success criteria](#prerequisites-and-success-criteria)
- [Build plan](#build-plan)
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
   part of the target, but not a priority in v1 (**Decided**, owner, 2026-12-22): see
   [Public publication and backup](#public-publication-and-backup).
6. **Clean, with reversible shortcuts**: redundancy, advanced security and heavy tooling come
   after v1, without a rewrite.

## Overview

Agents write only through pull requests on the forge (GitHub in v1); Argo CD is the only
deployer. What leaves the cluster takes one path in v1, publication after a secret scan; the
encrypted backup adds a second one after v1.

```mermaid
flowchart LR
    owner(["Owner"])

    subgraph forge["Forge (GitHub in v1)"]
        repos["Repositories: ai-factory, infra, projects"]
        prs["Issues and pull requests"]
    end

    subgraph cluster["Kubernetes cluster"]
        ops["Ops agent (Hermes Agent)"]
        dev["Dev agent (Orca server)"]
        argocd["Argo CD (only deployer)"]
        monitoring["Monitoring (VictoriaMetrics, VictoriaLogs, Grafana)"]
        workloads["Workloads: dev and prod namespaces"]
    end

    subgraph outside["Outside the cluster"]
        scan{"Secret scan"}
        public["Public Git, images, sites"]
        backup[("Encrypted off-site backup (after v1)")]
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
    repos --> scan
    scan -- "clean" --> public
    repos -. "after v1" .-> backup
```

## Technical foundation

The factory runs on Kubernetes (**Decided**): a single declarative API, native GitOps and
fine-grained permissions per agent. It installs on an existing Kubernetes cluster; creating
that cluster is specific to each instance and outside the product.

| Layer | Choice | Status |
| --- | --- | --- |
| Cluster | Existing Kubernetes provided by the instance; Talos Linux recommended (immutable, driven by API) | **Decided** |
| Deployment | Argo CD as "app of apps" | **Decided** |
| Packaging | Official charts for third-party tools plus our own values; in-house Helm charts only for our own building blocks (Ops and Dev) | **Proposed** |
| Policies | Kyverno (or OPA Gatekeeper) to enforce the guardrails on the cluster side | **Proposed** |

**No single umbrella Helm chart** (**Proposed**): the factory assembles tools that already have
their chart. An umbrella chart nests the values, handles CRDs and installation order poorly, and
ties the fate of all components together. Argo CD deploys one application per component,
ordered by sync waves (CRDs and cert-manager, then the factory tools, then the agents).

Target installation, for any new factory instance:

1. `helm install argocd`: the only manual installation.
2. `kubectl apply -f bootstrap/root-app.yaml`: Argo CD deploys everything else, including
   itself.

Two repositories hosted outside the cluster (**Decided** for `ai-factory`, **Proposed** for
`infra`): Argo CD reads them directly, which avoids the chicken-and-egg problem. The cluster
can be rebuilt from scratch even if an internal forge is lost. In v1, the forge is GitHub
(**Decided**); Forgejo remains the target for hosting projects inside the cluster, never the
factory. External repositories live in a dedicated GitHub organization (**Decided**).
`ai-factory` is a monorepo (**Decided**): the factory code, shared presets (`presets/`) and the
project template (`template/`, generated with Copier, which can also update existing projects).
It carries a single version for the whole factory. The factory has 2 fixed repositories:
`ai-factory` and `infra`.

- **`ai-factory`, external public repository** (GitHub): a monorepo with the root application
  (`bootstrap/`), the Argo CD applications (`apps/`), the in-house charts (`charts/`), the
  default values (`values/`), the Kyverno policies (`policies/`), the shared presets
  (`presets/`), the Copier project template (`template/`) and the docs; CODEOWNERS requires the
  owner's approval on `policies/` and `bootstrap/`.
- **`infra`, external private repository**: cluster creation and configuration, Helm values
  specific to the installation (`values.yaml`), the SOPS-encrypted bootstrap secrets, the
  `ExternalSecret` manifests and secret store settings of the instance (never the values), domains
  and internal addresses. It references `ai-factory` by version (tag) so that it does not follow `main`
  blindly.
- **Agents do not merge on the factory** (**Decided**): `ai-factory` and `infra` define their
  own guardrails, so only the owner merges there. Ops may open issues there, and Dev issues and
  pull requests (**Decided**), for example a factory fix after a production incident.

## Components

| Component | Role | Choice | Status |
| --- | --- | --- | --- |
| Ops | Operator: watches, diagnoses, opens fix or tuning issues that Dev implements, reviews the pull requests of Dev from an operations angle; never writes code | [Hermes Agent](https://hermes-agent.nousresearch.com/docs) (Nous Research, MIT); LLM and notification channel chosen by the instance | **Decided** |
| Dev | Builder: handles issues and needs, including the fix and tuning issues of Ops, codes in isolated worktrees, opens pull requests | [Orca server](https://github.com/stablyai/orca) headless (`orca serve`), compatible with self-hosted Git; Claude Code agents | **Decided** |
| Git server | Sources, issues, pull requests, branch protections, CI, image registry | GitHub in v1: dedicated organization, Actions, GHCR; target: Forgejo (or Gitea) with Actions and built-in registry | **Decided** (v1) |
| Incidents and lessons | What Git lacks about the running systems: what happened, what worked, how to recognize a recurrence; no separate memory, since the repositories and the cluster are the truth and a copy would drift ([rules](incidents.md)) | One issue per incident in the private infra repository, post-mortem included; durable lessons go into the project's `docs/runbook.md` through a pull request | **Decided** (owner, 2026-12-22) |
| Monitoring | Metrics, logs, alerts, SLOs; alerts pushed to Ops | victoria-metrics-k8s-stack, VictoriaLogs, Grafana; Grafana MCP server for the agents, read-only (Viewer service account) and reachable inside the cluster only; Grafana keeps its database on a volume for that service account (**Decided**, owner, 2026-12-22); default alerts in the project template ([monitoring](monitoring.md)) | **Decided** |
| GitOps | The only actor that deploys | Argo CD | **Decided** |
| Renovate | Update pull requests: Renovate everywhere: hosted app on GitHub repositories (v1), self-hosted on an internal forge (target), same preset; Dependabot kept only for security alerts on GitHub; nothing on public mirrors | Hosted Renovate app (v1); self-hosted as a CronJob (target) | **Decided** |
| Secrets | Agent tokens, publication keys, application credentials | An external secret store read by External Secrets Operator, Infisical (Cloud) as the default provider; SOPS + age, decrypted in Argo CD by ksops, for the bootstrap secrets only (v1); Vault / OpenBao (target) ([details](#secrets)) | **Decided** (owner, 2026-12-22) |
| Exposure | Ingress, TLS, remote access | Ingress + cert-manager; access through VPN or tunnel | **Proposed** |
| Storage | Volumes for monitoring | `local-path` (v1); Longhorn or Ceph (target) | **Proposed** |
| Backup | Repositories, volumes, cluster | v1: no backup of data, since code, issues and pull requests are hosted by the forge (**Decided**, owner, 2026-12-22), only copies of key secrets in the owner's password manager ([Secrets](#secrets), **Decided**, owner, 2026-12-22, #63); restic to off-site object storage after v1; Velero (target) | **Decided** (v1: none); **Proposed** (after v1) |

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
  system), the Argo CD repository credentials (Argo CD needs them to read Git, so before it can
  deploy External Secrets; a GitHub App key used as such stays here), the credentials External
  Secrets uses to read the store, and the single sign-on of Argo CD. They are committed in `infra`
  encrypted with SOPS and age. The repository credentials are decrypted and applied by hand once,
  at bootstrap, like the age private key, which never enters Git; the others are decrypted in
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

Each agent has its own identity on the forge (a GitHub App in v1) and its own Kubernetes
ServiceAccount, with minimal permissions (**Decided**). No agent deploys: Argo CD applies what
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
└── .github/              # .forgejo/ for a repository on Forgejo (target)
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
  code: github.com/my-account/my-game   # main + tags only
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

- GitHub (v1): automatic merge (auto-merge) as soon as the tests pass and the owner has
  approved the pull request (mode A).
- Merge queue only if pull requests pile up: native on GitHub, gitea-mq on the Forgejo side.
- Fewer pull requests at the source: Dev delivers one pull request per issue, Renovate groups
  its updates every week.

**Identical everywhere (Decided)**

- A single template for every new repository.
- Shared presets in `ai-factory/presets`: Renovate, semantic-release, commitlint; changing them
  updates every repository.
- semantic-release is forge-agnostic: GitHub plugin on GitHub, Gitea plugin on Forgejo.
- Branch protections applied by code (OpenTofu on the GitHub side, API on the Forgejo side),
  never by hand.

## Public publication and backup

Publishing the factory and some projects is a phase 1 priority (**Decided**). A single
mechanism, driven by the `publish` section of `factory.yaml`, covers everything: repositories,
Docker images, games, websites.

Publication chain on `main` (**Proposed**):

1. **Secret scan** (gitleaks): if it is red, nothing leaves.
2. **Code**: in v1 on GitHub, publishing a project means making its repository public, after a
   secret scan of its whole history. With an internal forge (target), a CI job pushes `main`
   and the tags to the public Git host, never the agents' branches. The native Forgejo push
   mirror is ruled out because it copies every branch.
3. **Images**: on a version tag, build and push to GHCR, private or public depending on the
   project (with an internal forge: Forgejo registry, then copy to GHCR). Target: cosign
   signature and SBOM.
4. **Websites and web games**: GitHub Pages / Cloudflare Pages, or exposure from the cluster
   through Cloudflare Tunnel.
5. **Factory**: no publication step, it already lives on the external public repository; its
   external CI (GitHub Actions for example) runs the secret scan there and publishes its charts
   as OCI artifacts.

The mirror is one-way: external contributions are accepted (**Decided**); in v1, directly on
the public GitHub repositories; with an internal forge (target), bringing external pull
requests back into mirrored projects will come later. An external pull request is untrusted
content: its CI runs without secrets, and Dev reviews it without executing what it asks, before
the owner validates; Ops does not review pull requests.

Backup in v1 (**Decided**, owner, 2026-12-22): not a priority. The code, issues and pull
requests live on GitHub, which needs no backup from the factory, and an instance may accept losing
what its volumes hold until backups exist. That includes the production data of projects on
`local-path` volumes, such as their Postgres: an instance that keeps such data accepts its loss or
covers it itself. The off-site backup below comes after v1; the target
does not change.

Backup after v1 (**Proposed**): the public mirror covers only the published code.

| What | How | Where |
| --- | --- | --- |
| All repositories, issues, pull requests | Hosted by GitHub, no dump; with an internal forge (target): nightly `forgejo dump`, encrypted with restic | Off-site (S3, B2 or other remote storage) |
| `infra` repository | Already hosted off-site | To rebuild the cluster if the forge is lost |

A full restore must be tested once the backup exists.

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
| Forge | GitHub, dedicated organization | Forgejo in the cluster for projects |
| Policies | A few Kyverno rules in `audit` | Full policies in `enforce` |
| Images | Unsigned | cosign signature, SBOM |
| Backup | None: code, issues and pull requests stay on GitHub (**Decided**, owner, 2026-12-22); copies of secrets in the owner's password manager ([Secrets](#secrets)); nightly restic to off-site object storage comes after v1 | Scheduled Velero, PBS, regular restore tests |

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
  `ai-factory`, the instance specification in `infra`, both in English and nowhere else.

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

Order **Proposed**; each phase is deployable and testable on its own.

1. **Foundation**: external repositories `ai-factory` (public) and `infra` (private), a
   one-node Kubernetes cluster provided by the instance, Argo CD connected to the external
   repositories, root application, SOPS for the bootstrap secrets, External Secrets with the
   instance's secret store for the others.
2. **Forge and publication**: GitHub organization, GitHub Apps for Ops and Dev, Actions CI,
   GHCR, secret scan, publication by making the repository public. The nightly off-site backup
   comes after v1 (**Decided**, owner, 2026-12-22).
3. **Maintenance**: hosted Renovate app on every repository (Argo CD manager configured on the
   Application files); Dependabot limited to security alerts; shared presets in `ai-factory`
   (Renovate, semantic-release, commitlint), Copier template and `factory.yaml`.
4. **Observability**: VictoriaMetrics, VictoriaLogs, Grafana and its MCP server, default alerts
   from the template.
5. **Dev**: Orca server with Claude Code agents, console and multi-environment exposure sidecar
   adapted to the factory model (Helm chart, repository template, GitOps), needs refinement
   session, GitHub App, ServiceAccount limited to `dev`, previews.

   In v1, reduced scope (**Decided**): Orca stays outside the cluster and drives it from the
   outside; the Helm chart, the console and the multi-environment sidecar come after v1.
6. **Read-only Ops**: Hermes Agent, reading monitoring and the cluster, creating issues only
   (in `infra`, see [Ops findings](#ops-and-dev-agents)), notifications by instant messaging.
7. **Active Ops** (**Decided**, owner, 2026-12-22: Ops proposes, Dev implements): fix, tuning
   and revert issues from Ops, implemented by Dev in `fix/*` and `tune/*` pull requests; Ops
   reviews as a comment on the issue; the check that replaces the Ops approval of mode B; Kyverno
   policies on the `factory.yaml` bounds, for every merged change.
8. **Incidents and lessons**: incident issue template, its checks (post-mortem before closing,
   dead links in runbooks), lessons merged into the runbooks.
9. **Evaluation**: v1 review, choice of the validation mode, shortcuts to remove first.

## Open questions

Points still to decide.

- [ ] Validation mode: exact list of the mode B categories, what replaces the Ops approval now
  that Ops cannot approve a pull request, and testing the rollback before enabling it.
- [ ] How Dev receives its work: how Orca concretely implements the refinement session and the
  pickup of issues (bots, triggers, GitHub integration)?
- [ ] Default allowlist of the tuning allowed in `factory.yaml`.
- [ ] Release cadence: weekly, daily or on demand only?
- [ ] Pre-releases with semantic-release: exact mechanism to cut an `-rc.N` on demand from
  `main`, to validate with a test.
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
