# bootstrap

The Argo CD root application of the factory (app of apps). `root-app.yaml` is applied once
with `kubectl apply -f bootstrap/root-app.yaml` after `helm install argocd`; from then on,
Argo CD deploys every application in [`apps/`](../apps/), Argo CD itself included. Changes
here require the owner's review (see [CODEOWNERS](../CODEOWNERS)).

The file is generic: an instance pins the factory tag and plugs in its infra repository by
patching it from the infra repository. See [docs/bootstrap.md](../docs/bootstrap.md) for the
installation steps and [docs/values-contract.md](../docs/values-contract.md) for the patch.
