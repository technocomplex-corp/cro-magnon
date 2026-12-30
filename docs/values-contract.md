# Values contract between ai-factory and infra

This repository holds the generic factory; the private infra repository holds everything
specific to one installation. This document is the contract between them: what the infra
repository provides, where, and how the factory reads it.

> **Superseded by `factory.yaml`** (owner, 2026-12-23): the instance becomes a single file,
> `factory.yaml`, validated against a schema of this repository, with no per-package values
> files, and projects declare themselves instead of being listed by the instance. See
> [Instance configuration](product-spec.md#instance-configuration-factoryyaml) and the
> [migration](product-spec.md#migration-to-the-three-layers). This contract applies until then.

## Principles

- **Product defaults live here**, in `values/<application>/values.yaml`. They never contain
  instance-specific data (domains, addresses, sizes, credentials).
- **Instance values live in infra** and are layered on top of the defaults, per Application.
- **Infra pins the factory by release tag**: the root application and every child
  Application read this repository at that tag.
- **Secrets never go into Helm values**, which are plain text: a component that needs one
  takes it from a Kubernetes Secret. The instance provides that Secret in one of two ways
  (see [secrets.md](secrets.md)):
  - from its **external secret store** (Infisical by default), through External Secrets: the
    `ExternalSecret` manifests are in Git, the values only in the store;
  - **encrypted with SOPS** in infra and decrypted by ksops in Argo CD. This is the way for
    bootstrap secrets, including the credentials of the store, and for every secret of an
    instance without a store.

  The exceptions are the [out-of-band secrets](#out-of-band-secrets) Argo CD needs to read
  and decrypt Git: they are created by hand at bootstrap.

## How instance values reach the Applications

Every Application rendered by [`apps/`](../apps/) is a multi-source Application:

| Source | Role |
| --- | --- |
| The component's chart | Official chart (`chart`) or in-house chart of this repository (`path`) |
| [`charts/component-secrets`](../charts/component-secrets/) | The component's ExternalSecrets, from `values/<name>/external-secrets.yaml` then `<infra.valuesDir>/<name>/external-secrets.yaml` (only when `externalSecrets.enabled` and the component is marked `externalSecrets: true`, see [secrets.md](secrets.md#for-a-factory-component)) |
| [`charts/sso`](../charts/sso/) | The tool's single sign-on Secret (only with `applications.<name>.sso`, see [single-sign-on.md](single-sign-on.md)) |
| [`charts/backup`](../charts/backup/) | The service's K8up backup: Schedule, PodConfig, repository ExternalSecret, and its copy before an upgrade, from the service's own value files (as its chart reads them, for its version), then `values/<name>/backup.yaml` then `<infra.valuesDir>/<name>/backup.yaml` (only with `applications.<name>.backup`, see [backup.md](backup.md)) |
| This repository, ref `$factory` | Default values: `values/<name>/values.yaml`, then `values/<name>/sso.yaml` with `applications.<name>.sso`, then `values/<name>/backup.yaml` with `applications.<name>.backup` |
| The infra repository, ref `$infra` | Instance values: `<infra.valuesDir>/<name>/values.yaml` (only when `infra.enabled`) |

Value files apply in that order, so instance values override the defaults. Missing value
files are ignored: an instance overrides only what it needs.

This is the multi-source lead of the issue, kept because it needs no extra tooling (no
plugin, no ApplicationSet generator) and keeps each instance value next to its component.

## What the infra repository provides

```text
<infra repository>
├── bootstrap/
│   └── kustomization.yaml          patches the root application (below)
└── values/                         infra.valuesDir (default: values)
    ├── argocd/values.yaml          instance values of the `argocd` Application
    ├── secret-stores/values.yaml   the ClusterSecretStores, with External Secrets (secrets.md)
    └── <application>/
        ├── values.yaml             one directory per Application to override
        └── external-secrets.yaml   its ExternalSecrets, with External Secrets (secrets.md)
```

### Root application patch

The root application in [`bootstrap/root-app.yaml`](../bootstrap/root-app.yaml) is generic.
The infra repository applies it through a kustomization that pins the factory tag and turns
on the infra source. Example, with placeholders:

```yaml
# <infra>/bootstrap/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  # Same tag as below. While this repository is private, use a local checkout path instead:
  # the raw URL needs authentication.
  - https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/v0.1.0/bootstrap/root-app.yaml
patches:
  - target:
      kind: Application
      name: root
    patch: |-
      - op: replace
        path: /spec/source/targetRevision
        value: v0.1.0
      - op: add
        path: /spec/source/helm/parameters/-
        value: {name: infra.enabled, value: "true"}
      - op: add
        path: /spec/source/helm/parameters/-
        value: {name: infra.repoURL, value: "git@github.com:example-org/example-infra.git", forceString: true}
      - op: add
        path: /spec/source/helm/parameters/-
        value: {name: infra.targetRevision, value: main, forceString: true}
```

Applied with `kubectl apply -k <infra>/bootstrap`. Use JSON patches with `add .../-`:
a strategic merge patch would replace the whole `parameters` list, and the root
application needs its own `factory.*` parameters.

### Parameters of the app-of-apps chart

Set as Helm parameters on the root application, as above. See
[`apps/values.yaml`](../apps/values.yaml) for the defaults.

| Parameter | Default | Set by the instance |
| --- | --- | --- |
| `factory.repoURL` | Set by the root application from its own source | No |
| `factory.targetRevision` | Set by the root application from its own source | No (patch the root's `targetRevision`) |
| `infra.enabled` | `false` | `true` |
| `infra.repoURL` | Placeholder | Yes |
| `infra.targetRevision` | `main` | Optional |
| `infra.valuesDir` | `values` | Optional |
| `applications.<name>.enabled` | `true`; `false` for `grafana-mcp`, which needs a Secret first ([monitoring](monitoring.md#turn-it-on-in-an-instance)), for `external-secrets` and `secret-stores`, which need a store ([secrets](secrets.md)), and for `cert-manager` and `cluster-issuers`, which need a DNS API token in it, and `traefik-default-certificate` (transitional), which needs its certificate in it ([certificates](certificates.md)), for `keda` with the forge ([forge](forge.md#actions-runner)), for `agent-reader`, the agents' read access to the cluster ([agent-reader](agent-reader.md)), for `dev`, the Orca server ([Dev](dev.md#turn-it-on-in-an-instance)), for the agents' MCP servers `kubernetes-mcp` and `forge-mcp` ([MCP servers](mcp-servers.md)), and for `agent-gateway`, the agents' access to them ([agent gateway](agent-gateway.md)) | Optional, to turn a component on or off |
| `externalSecrets.enabled` | `false` | `true` to take the Secrets of the components from the store ([secrets](secrets.md#for-a-factory-component)) |
| `applications.<name>.externalSecrets` | `true` for the components that can read the store (`grafana-mcp`, `forge-mcp`, `cluster-issuers`, `traefik-default-certificate`, the forge's, `dev`) | Optional, `false` to keep one component on its SOPS Secret |
| `sso.cloudflareAccess.teamDomain` | Empty | With single sign-on: the Cloudflare Zero Trust team domain, `<team>.cloudflareaccess.com` ([single sign-on](single-sign-on.md)) |
| `sso.store` | `platform` | Optional: the ClusterSecretStore of the tools' single sign-on clients |
| `applications.<name>.sso` | `false` (only `forgejo` supports it) | Optional, `true` once the tool's client is in the store ([single sign-on](single-sign-on.md#forgejo)) |
| `applications.<name>.backup` | `false` (`forgejo` and `dev` declare one) | Optional, `true` once the service's R2 bucket and token are in the store and `applications.k8up.enabled` is on ([backup](backup.md#turn-it-on-in-an-instance)) |
| `backup.store` | `platform` | Optional: the ClusterSecretStore of the services' backup repositories |
| `applications.<name>.instanceValueFiles` | Empty; `[access.yaml]` for `agent-gateway` | Optional: more value files of the instance, read from `<infra.valuesDir>/<name>/` after its `values.yaml`, each right after the factory's `values/<name>/<file>` (which can reset keys so that only the instance's file sets them), for values kept in a file of their own (the agent gateway's access rules, which the owner protects: [agent gateway](agent-gateway.md#kept-in-a-file-only-the-owner-can-change)) |
| `applications.<name>.pruneOnDisable` | `true` for the stateless and job-only components listed in [turn a component off](#turn-a-component-off) | Optional; `false` to keep a component's resources when it is turned off |
| `mcpServers.clientNamespaces` | `[agent-gateway]` | Optional: the namespaces whose pods may reach the MCP servers marked `mcpServer: true` (their NetworkPolicy, [MCP servers](mcp-servers.md#network)); empty lets nobody in |
| `mcpServers.clientPodLabels` | Empty | Optional: the labels of the gateway's pods, to let only them in, not every pod of its namespace |
| `applications.<name>.mcpServer` | `true` for `kubernetes-mcp` and `forge-mcp` | No: an MCP server runs alone in its namespace, behind that NetworkPolicy |
| `project` | `default` | Optional |

### Turn a component off

Turning a component off (`applications.<name>.enabled=false`) removes its Application from the
root application's render, and the root application, which prunes, deletes it. What happens to
the resources the Application deployed depends on `applications.<name>.pruneOnDisable`:

- **`true`**: the Application carries Argo CD's resources finalizer
  (`resources-finalizer.argocd.argoproj.io`). Argo CD deletes every resource it tracks for the
  Application, then the Application itself (what stays is listed below).
- **`false` or unset**: no finalizer. The Application is deleted and its resources keep running,
  unmanaged; the owner deletes them by hand, or turns the component on again.

**Rule** (**Decided**, owner, 2026-12-27): `pruneOnDisable` is on by default only for components whose resources
hold no data, so that deleting them loses nothing that Git, the secret store or another
component does not hold: stateless or job-only, no PersistentVolumeClaim, no CRD, nothing other
components depend on. It is never on for a component with a volume, nor for a foundation of the
cluster. [`test/bootstrap/render.sh`](../test/bootstrap/render.sh) checks that the finalizer is
on exactly the components below, never on the root application, and that each of them renders
only namespaced kinds that keep no state (ConfigMap, CronJob, Deployment, Service, RBAC of its
namespace, alert rules...): no volume claim, no StatefulSet, no CRD, no Namespace, nothing
cluster-scoped.

| Component | `pruneOnDisable` | Why |
| --- | --- | --- |
| `forge-config` | `true` | Job-only: the accounts, teams and protections it applies live in Forgejo's database |
| `forgejo-runner` | `true` | No data: the warm runners' volumes are a cache, deleted with their StatefulSet |
| `buildkit` | `true` | Stateless: its build cache is an `emptyDir`, lost at every restart anyway |
| `renovate` | `true` | Job-only: its state lives in the repositories (pull requests, dependency dashboard). Its chart's cache volume is off; an instance that turns it on loses only a cache |
| `grafana-mcp` | `true` | Stateless: a Deployment and its Service |
| `forge-mcp` | `true` | Stateless: a Deployment and its Service; its token stays in the secret store |
| `kubernetes-mcp` | `true` | No data: a Deployment, its Service, ConfigMap and ServiceAccount, and its binding to agent-reader's ClusterRole, whose deletion revokes its access ([MCP servers](mcp-servers.md#turn-them-off)); the one binding allowed besides agent-reader's own |
| `factory-monitoring` | `true` | Dashboards and scrape targets: the metrics and logs stay in the monitoring stack |
| `agent-reader` | `true` | No data: its role, binding and ServiceAccount; deleting them revokes the agents' access ([agent-reader](agent-reader.md#turn-it-off)). The one component allowed cluster-scoped kinds, its own ClusterRole and ClusterRoleBinding |
| `agent-gateway` | `true` | Stateless: a Deployment, its ConfigMap, Service, NetworkPolicy and ServiceAccount; the MCP servers and the access rules stay in their own components and files ([agent gateway](agent-gateway.md#turn-it-off)) |
| `traefik-default-certificate` | `true` | Transitional: a TLSStore and its Secret; the certificate stays in the secret store, and Traefik goes back to its self-signed default |
| `forgejo`, `monitoring`, `dev` | `false` | Persistent volumes: the forge's data, the metrics and logs, Dev's home |
| `argocd`, `local-path-provisioner`, `traefik` | `false` | Foundations: Argo CD itself, the volumes of every component, the only way in |
| `external-secrets`, `secret-stores` | `false` | Foundations: deleting their CRDs or stores deletes or stalls the Secrets of every component |
| `cert-manager`, `cluster-issuers` | `false` | Foundations: deleting cert-manager's CRDs deletes every certificate, and without the issuers no certificate renews |
| `keda` | `false` | Foundation: deleting its CRDs deletes the forge runner's ScaledObject and ScaledJob, and with them CI |
| `k8up` | `false` | Foundation: deleting its CRDs deletes every service's Schedule ([backup.md](backup.md#turn-it-off)) |

A new component follows the same rule; adding it to the list means adding it to the expected
list of `render.sh` too.

What the finalizer deletes, and what it keeps:

- It deletes only the resources Argo CD tracks for that Application. The namespace, created by
  `CreateNamespace=true`, stays, with what other Applications deployed in it (`forge-config`
  and `forgejo` share `forgejo`).
- The Secrets an ExternalSecret of the component created are deleted with it; their values stay
  in the secret store. A Secret the instance created by hand is not tracked and stays.
- Jobs created from a CronJob of the component, running ones included, are deleted with it.

**Order for a running component**. The finalizer acts only if it is on the live Application
when the Application is deleted. A component that was turned on before its factory release set
`pruneOnDisable` has no finalizer yet; turning it off in the same change as the factory bump would
delete it without one. So, in three steps:

1. the factory release that sets `pruneOnDisable` for the component;
2. the instance pull request that pins the root application to that release; once the root has
   synced, check the finalizer on the live Application:
   `kubectl -n argocd get application <name> -o jsonpath='{.metadata.finalizers}'`;
3. only then, the instance pull request that sets `applications.<name>.enabled=false`.

**Keep the resources instead**. To hand a component over to another owner without deleting its
resources (the [hand-over rule](product-spec.md#migration-to-the-three-layers)), or to stop
managing it while it keeps running: first the instance pull request that sets
`applications.<name>.pruneOnDisable=false`; once the root application has synced, check that the
live Application has no finalizer left (same command as above); then turn it off. Deleting the
Application by hand (`argocd app delete <name> --cascade=false`) is not enough while the component
is still on in Git: the root application recreates it at once, finalizer included. Set the
parameter as a plain value, or with `forceString`; the chart compares it to the string `true`.

**Deleting the root application**. The root application never has the finalizer: `kubectl
delete application root -n argocd`, or `argocd app delete root --cascade=false`, leaves every
component running. `argocd app delete root` without `--cascade=false` cascades: it deletes the
child Applications, and the components marked `pruneOnDisable` then delete their resources
(forge CI, backups, dashboards...), while the others keep theirs.
