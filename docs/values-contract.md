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
| This repository, ref `$factory` | Default values: `values/<name>/values.yaml` |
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
| `applications.<name>.enabled` | `true`; `false` for `grafana-mcp`, which needs a Secret first ([monitoring](monitoring.md#turn-it-on-in-an-instance)), and for `external-secrets` and `secret-stores`, which need a store ([secrets](secrets.md)) | Optional, to turn a component on or off |
| `externalSecrets.enabled` | `false` | `true` to take the Secrets of the components from the store ([secrets](secrets.md#for-a-factory-component)) |
| `applications.<name>.externalSecrets` | `true` for the components that can read the store (`grafana-mcp`) | Optional, `false` to keep one component on its SOPS Secret |
| `applications.<name>.pruneOnDisable` | `true` for the stateless and job-only components listed in [turn a component off](#turn-a-component-off) | Optional; `false` to keep a component's resources when it is turned off |
| `project` | `default` | Optional |

### Turn a component off

Turning a component off (`applications.<name>.enabled=false`) removes its Application from the
root application's render, and the root application, which prunes, deletes it. What happens to
the resources the Application deployed depends on `applications.<name>.pruneOnDisable`:

- **`true`**: the Application carries Argo CD's resources finalizer
  (`resources-finalizer.argocd.argoproj.io`). Argo CD deletes everything the Application
  deployed, then the Application itself. Nothing is left behind.
- **`false` or unset**: no finalizer. The Application is deleted and its resources keep running,
  unmanaged; the owner deletes them by hand, or turns the component on again.

**Rule** (**Decided**, owner, 2026-12-27): `pruneOnDisable` is on by default only for components whose resources
hold no data, so that deleting them loses nothing that Git, the secret store or another
component does not hold: stateless or job-only, no PersistentVolumeClaim, no CRD, nothing other
components depend on. It is never on for a component with a volume, nor for a foundation of the
cluster. [`test/bootstrap/render.sh`](../test/bootstrap/render.sh) checks that the finalizer is
on exactly the components below, never on the root application, and that none of them renders a
PersistentVolumeClaim, a PersistentVolume, a StatefulSet volume claim or a CRD.

| Component | `pruneOnDisable` | Why |
| --- | --- | --- |
| `forge-backup` | `true` | Job-only: it reads Forgejo's volume, which the `forgejo` Application owns, and writes to the off-site bucket; neither is deleted with it |
| `forge-config` | `true` | Job-only: the accounts, teams and protections it applies live in Forgejo's database |
| `forgejo-runner` | `true` | Job-only: one pod per CI job, nothing kept between jobs |
| `buildkit` | `true` | Stateless: its build cache is an `emptyDir`, lost at every restart anyway |
| `renovate` | `true` | Job-only: its state lives in the repositories (pull requests, dependency dashboard). Its chart's cache volume is off; an instance that turns it on loses only a cache |
| `grafana-mcp` | `true` | Stateless: a Deployment and its Service |
| `factory-monitoring` | `true` | Dashboards and scrape targets: the metrics and logs stay in the monitoring stack |
| `forgejo`, `monitoring` | `false` | Persistent volumes: the forge's data, the metrics and logs |
| `argocd`, `local-path-provisioner`, `traefik` | `false` | Foundations: Argo CD itself, the volumes of every component, the only way in |
| `external-secrets`, `secret-stores` | `false` | Foundations: deleting their CRDs or stores deletes or stalls the Secrets of every component |

A new component follows the same rule; adding it to the list means adding it to the expected
list of `render.sh` too.

What the finalizer deletes, and what it keeps:

- It deletes only the resources Argo CD tracks for that Application. The namespace, created by
  `CreateNamespace=true`, stays, with what other Applications deployed in it (`forge-backup`,
  `forge-config` and `forgejo` share `forgejo`).
- The Secrets an ExternalSecret of the component created are deleted with it; their values stay
  in the secret store. A Secret the instance created by hand is not tracked and stays.
- Jobs created from a CronJob of the component, running ones included, are deleted with it: do
  not turn `forge-backup` off while `technocomplex restore-forge` runs.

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
managing it while it keeps running, set `applications.<name>.pruneOnDisable=false` and let the
root application sync before turning it off, or delete the Application without cascade
(`argocd app delete <name> --cascade=false`, which removes the finalizer first). The root
application itself never has the finalizer: deleting it leaves every component running.

### Argo CD values

Argo CD reads its own values twice, and both must agree:

1. at `helm install argocd`: `--values values/argocd/values.yaml --values <infra>/<infra.valuesDir>/argocd/values.yaml`;
2. through the `argocd` Application, from `$factory` and `$infra`.

If the two differ, the `argocd` Application applies the Git version at its first sync.

### Out-of-band secrets

A few Secrets cannot be deployed from Git, because Argo CD needs them to read and decrypt
Git. They are created by hand once at bootstrap (see [bootstrap.md](bootstrap.md)), are not
part of any Application and are never decrypted by ksops:

| Secret (namespace `argocd`) | Contents | Encrypted backup in infra |
| --- | --- | --- |
| `sops-age` | Key `keys.txt`: the private age key of the instance | No: its master copy is kept outside the cluster and outside Git |
| `infra-repo` | Argo CD repository credentials (`argocd.argoproj.io/secret-type: repository`) for the infra repository | Optional |
| `factory-repo` | The same for this repository, only while it is private | Optional |

An instance may keep a **SOPS-encrypted backup** of its repository credentials in its private
infra repository, so that it can restore them after a rebuild of the cluster (**Decided**,
owner, 2026-12-15, issue #13). The backup is only a copy:

- It sits outside every path that Argo CD or the bootstrap renders: not under
  `<infra.valuesDir>`, not in the `bootstrap/` kustomization, not referenced by a ksops
  generator. Otherwise Argo CD would manage, and could prune, the Secrets it needs to read Git.
- It is restored by hand: the operator decrypts it with the private age key on their own
  machine (for example through `SOPS_AGE_KEY_FILE`) and applies it with `kubectl`, in place of
  creating the repository Secrets from scratch, before installing Argo CD.
- It is re-encrypted whenever the credentials are rotated, so that a rebuild does not restore
  revoked credentials.

Where the backup lives and the exact restore steps are up to the instance and documented in
its infra repository.

The private age key is never backed up in Git, not even encrypted: SOPS would need that same
key to decrypt it.
