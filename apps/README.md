# apps

The Argo CD applications of the factory, one per component (monitoring, agents, and so
on). The root application in [`bootstrap/`](../bootstrap/) deploys them, ordered by sync
waves: CRDs and cert-manager first, then the factory's tools, then the agents. Each
application points to an official chart or to a chart in [`charts/`](../charts/), with its
defaults from [`values/`](../values/).

This directory is a small Helm chart: [`templates/applications.yaml`](templates/applications.yaml)
renders one Application per entry of `applications` in [`values.yaml`](values.yaml). Each
Application combines the component's chart, its defaults from this repository and, when the
instance turns it on, its instance values from the infra repository (see
[docs/values-contract.md](../docs/values-contract.md)).

## Sync waves

| Wave | Contents |
| --- | --- |
| `-20` | Argo CD itself |
| `-10` | CRDs and cluster foundations (for example storage, ingress controller, cert-manager, External Secrets) |
| `-5` | Configuration of a foundation that needs its CRDs (the secret stores of External Secrets) |
| `-4` | Configuration of a foundation that also reads a secret store (the ClusterIssuers of cert-manager, whose DNS API token comes from the store) |
| `0` | The factory's tools (monitoring, ...) |
| `5` | Tools and content that need one of wave `0` (the Grafana MCP server needs Grafana; the factory's dashboards and scrape targets need the monitoring stack) |
| `10` | The agents (Ops, Dev) |

Argo CD waits for every Application of a wave to be Healthy before starting the next one
(the health check of Applications is enabled in
[`values/argocd/values.yaml`](../values/argocd/values.yaml)).

## Add a component

1. Add an entry under `applications` in [`values.yaml`](values.yaml). The key is the
   Application name:

   ```yaml
   applications:
     cert-manager:
       enabled: true
       syncWave: -10
       namespace: cert-manager
       chart:                         # an official chart...
         repoURL: https://charts.jetstack.io
         name: cert-manager
         version: 1.0.0               # pinned, never `latest`
         # For a chart in an OCI registry, write repoURL without a scheme:
         # repoURL: ghcr.io/example-org/charts
       # path: charts/ops             # ...or an in-house chart of this repository
       # releaseName: cert-manager    # defaults to the Application name
       # project: default             # defaults to `project`
       # prune: true                  # automated pruning (default true)
       # namespaceLabels:             # labels Argo CD sets on the namespace
       #   pod-security.kubernetes.io/enforce: privileged
       # syncOptions:                 # added to CreateNamespace=true
       #   - ServerSideApply=true
       # externalSecrets: true        # its Secrets can come from the secret store
       # pruneOnDisable: true         # turning it off deletes its resources (stateless only)
       # sso: false                   # single sign-on through Cloudflare Access, for a tool with
       #                              # values/<name>/sso.yaml (docs/single-sign-on.md)
       # backup: false                # its K8up backup, for a service with
       #                              # values/<name>/backup.yaml (docs/backup.md)
       # instanceValueFiles:          # more instance value files, after its values.yaml, each
       #   - access.yaml              # after values/<name>/<file> (docs/agent-gateway.md#access-rules)
   ```

2. Put its generic defaults in `values/<name>/values.yaml` (optional). Instance values go in
   the infra repository, in `<infra.valuesDir>/<name>/values.yaml`. A component that needs a
   Secret and sets `externalSecrets: true` also gets `values/<name>/external-secrets.yaml`, its
   ExternalSecrets when the instance uses a secret store (see
   [docs/secrets.md](../docs/secrets.md#for-a-factory-component)); its chart still reads a plain
   Secret, so that instances without a store keep providing it themselves.
3. Decide `pruneOnDisable`: `true` only if the component holds no data (stateless or job-only,
   no volume claim, no CRD), then add it to the expected list in `test/bootstrap/render.sh`.
4. Run `test/bootstrap/render.sh` to render and validate the result.

## Turning a component off

Only the Applications marked `pruneOnDisable: true` carry Argo CD's resources finalizer: turning
them off (`enabled: false`) deletes what they deployed. The others, the components with a volume
and the cluster's foundations, keep their resources running when their Application is deleted.
The root application never has the finalizer. The rule, the list and the order to follow for a
running component are in
[docs/values-contract.md](../docs/values-contract.md#turn-a-component-off).
