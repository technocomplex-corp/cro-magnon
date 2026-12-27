# Bootstrap

How a factory instance goes from an empty Kubernetes cluster to a running factory, and how
to test the bootstrap locally.

> **To be replaced by `technocomplex install`** (owner, 2026-12-23): External Secrets first, with
> the store credentials as the only secret the owner provides, then Argo CD and the forge, and a
> root application rendered from the instance's `factory.yaml`; no age key and no ksops. See
> [Install](product-spec.md#install). This page describes the bootstrap as it works until then.
>
> `technocomplex install` already automates this page's install steps, idempotently: it creates
> only what is missing (namespace, `sops-age`, the repository credentials an instance keeps
> SOPS-encrypted, the Argo CD release, the root application) and leaves the rest to Argo CD
> (see [docs/factory-command.md](factory-command.md#technocomplex-install)). The steps below stay the
> reference and the fallback.

## Overview

1. `helm install argocd`: the only manual installation.
2. `kubectl apply -f bootstrap/root-app.yaml`: the root application (app of apps) renders
   [`apps/`](../apps/), which holds one Argo CD Application per component.
3. Argo CD deploys every component, ordered by sync waves, **Argo CD itself included**: the
   `argocd` Application uses the same chart, version and values as the manual install, so
   it adopts the release and manages it from then on.

```text
bootstrap/root-app.yaml          (root, applied once)
└── apps/  (Helm chart)          one Application per entry of apps/values.yaml
    ├── argocd      wave -20     argo/argo-cd + values/argocd/values.yaml
    ├── (CRDs)      wave -10
    ├── (tools)     wave   0
    └── (agents)    wave  10
```

Versions are pinned: the Argo CD chart version in [`apps/values.yaml`](../apps/values.yaml),
the images through the chart version or an explicit tag and digest (ksops). Nothing is
deployed at `latest`.

## Prerequisites

- A Kubernetes cluster and a `kubectl` context pointing at it.
- `helm`: CI tests Helm v4 (`HELM_VERSION` in `.forgejo/workflows/bootstrap.yaml`).
- The private age key of the instance (see [Secrets](#secrets-sops-age-and-ksops)).
- While this repository is private: a read-only token or deploy key for it.

## Install a factory instance

The instance values and the patched root application come from the infra repository: see
[values-contract.md](values-contract.md). From a checkout of this repository at the release
tag the instance pins:

Step 0 creates the [out-of-band secrets](values-contract.md#out-of-band-secrets) Argo CD
needs to read and decrypt Git. They are not deployed from Git. If the instance keeps an
encrypted backup of its repository credentials, restore that backup instead of running the
`infra-repo` and `factory-repo` commands.

```sh
# 0. Namespace and the out-of-band secrets.
kubectl create namespace argocd
kubectl -n argocd create secret generic sops-age --from-file=keys.txt=<path/to/age.key>
# Repository credentials: skip these if you restore them from an encrypted backup.
kubectl -n argocd create secret generic infra-repo \
  --from-literal=type=git \
  --from-literal=url=<infra repository URL> \
  --from-file=sshPrivateKey=<path/to/deploy-key>
kubectl -n argocd label secret infra-repo argocd.argoproj.io/secret-type=repository
# Only while this repository is private: the same kind of Secret for it.
kubectl -n argocd create secret generic factory-repo \
  --from-literal=type=git \
  --from-literal=url=https://github.com/technocomplex-corp/cro-magnon.git \
  --from-literal=username=x-access-token \
  --from-literal=password=<read-only token>
kubectl -n argocd label secret factory-repo argocd.argoproj.io/secret-type=repository

# 1. Argo CD: same chart version as apps/values.yaml (applications.argocd.chart.version),
#    product defaults first, then the instance values (omit the second --values if the
#    instance does not override Argo CD).
helm install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
  --version 10.20.12 --namespace argocd \
  --values values/argocd/values.yaml \
  --values <infra checkout>/<infra.valuesDir>/argocd/values.yaml

# 2. Root application, patched by the infra repository (pinned tag, infra repository).
kubectl apply -k <infra checkout>/bootstrap
```

Without an infra repository (a test cluster), step 2 is the plain
`kubectl apply -f bootstrap/root-app.yaml`: the factory runs on its defaults only.

The release name must stay `argocd` and the namespace `argocd`: the chart puts the release
name in immutable Deployment selectors, and the `argocd` Application uses that name.

## Secrets: SOPS, age and ksops

Bootstrap secrets, and every secret of an instance without an external secret store (see
[secrets.md](secrets.md)), are encrypted with SOPS and age and decrypted by Argo CD through
[ksops](https://github.com/viaduct-ai/kustomize-sops), enabled in the repo-server by
[`values/argocd/values.yaml`](../values/argocd/values.yaml):

- an init container copies the `ksops` binary into the repo-server;
- `kustomize.buildOptions` enables exec KRM plugins;
- the repo-server reads the private age key from the `sops-age` Secret (key `keys.txt`),
  mounted at `/sops-age/keys.txt` through `SOPS_AGE_KEY_FILE`.

The private age key is kept outside the cluster and outside Git (see the instance
specification) and is loaded into the `sops-age` Secret at bootstrap. The Secret is
optional, so Argo CD starts without it; decryption fails until it exists.

To deploy an encrypted secret, reference it from a kustomization with a ksops generator, as
in [`test/bootstrap/ksops/`](../test/bootstrap/ksops/).

## Test locally

The test runs the real bootstrap on a throwaway [kind](https://kind.sigs.k8s.io/) (or k3d)
cluster and checks the acceptance criteria: every Application Synced/Healthy, Argo CD
managing itself, and ksops decrypting a test secret. Never point it at a real instance.

On k3d, turn off the built-in storage and ingress controller, which conflict with the factory's:
`k3d cluster create --k3s-arg '--disable=traefik,local-storage@server:*'`. On kind, the test removes the built-in
storage itself.

Requirements: `docker`, `kind`, `kubectl`, `helm`, `yq` (v4), `sops`, `age`.

```sh
kind create cluster --name factory-bootstrap

# Argo CD reads the factory from Git: push the branch to test first.
FACTORY_REVISION=<branch or commit> \
GIT_TOKEN=<read-only token, only while the repository is private> \
  test/bootstrap/e2e.sh

kind delete cluster --name factory-bootstrap
```

`test/bootstrap/render.sh` renders every manifest (`helm template`) and validates it with
`kubeconform` and [`test/lib/pod_rules.py`](../test/lib/pod_rules.py) (rules of the API server
that schemas do not carry, such as a container name used twice in a pod), without a cluster. CI runs it on every pull request that changes the
bootstrap (`.forgejo/workflows/bootstrap.yaml`, on the forge). CI never runs the end-to-end test
on pull requests: start it by hand from the forge's Actions tab (`bootstrap-e2e` workflow) when a
change needs it. Argo CD, in the kind cluster, reads the factory from its public GitHub mirror,
which has `main` and the tags only: the test runs on a commit of `main` (or a tag), so a change is
tested once merged, or by the owner on a commit pushed to the mirror by hand.
