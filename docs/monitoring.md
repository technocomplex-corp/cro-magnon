# Monitoring

The `monitoring` Application deploys the victoria-metrics-k8s-stack chart, with the defaults in
[`values/monitoring/values.yaml`](../values/monitoring/values.yaml): VictoriaMetrics for metrics,
VictoriaLogs for logs, VMAlert for the alert rules and Grafana to read them. Alerts are visible
in Grafana and VMAlert but notified to nobody until the Ops agent exists (phase 6 of the
[build plan](product-spec.md#build-plan)).

## Grafana

People log in through the instance's SSO; there is no local administrator. Dashboards and data
sources come from ConfigMaps; the dashboards ai-factory adds are described in
[dashboards.md](dashboards.md). Grafana keeps its database on a 1 GiB volume (**Decided**,
owner, 2026-12-22, issue #49): it holds what files cannot provision, the service account of the
MCP server and its token. Grafana runs as a StatefulSet of one replica, so two pods never share
that database; its volume, `storage-monitoring-grafana-0`, outlives the StatefulSet and the
Application.

- **Resize**: the claim template of a StatefulSet cannot change, so `grafana.persistence.size`
  only applies to a new volume. Expand the PVC `storage-monitoring-grafana-0` itself (if its
  storage class allows it), or delete it to start from an empty database.
- **Node failure**: a StatefulSet never starts a second copy of its pod while the first may still
  run. If the node of `monitoring-grafana-0` is lost, Grafana stays down until the pod is
  deleted. Accepted for v1, which runs on a single node.
- **Upgrade from v0.10.0**: that release ran Grafana as a Deployment with the volume
  `monitoring-grafana`. The StatefulSet starts on a new, empty volume: recreate the MCP server's
  service account and token, update the `grafana-mcp` Secret (see
  [Turn it on in an instance](#turn-it-on-in-an-instance)), then delete the old PVC
  `monitoring-grafana`, which Argo CD does not prune.

## Default alerts of the projects

Every project generated from the [template](../template/README.md) ships
`chart/templates/alerts.yaml`, a `VMRule` that VMAlert picks up in the project's namespace:

| Alert | Fires when | Severity | Values (`alerts.` in `chart/values.yaml`) |
| --- | --- | --- | --- |
| `CrashLooping` | A container of the project's Deployment was in `CrashLoopBackOff` within the last 5 minutes | warning | `crashLooping.for` (5m) |
| `Unavailable` | The Deployment wants replicas but none is available | critical | `unavailable.for` (5m) |
| `HTTPErrors` | The share of HTTP 5xx answers through the ingress is above the ratio, over 5 minutes; only with `ingress.host` | warning | `httpErrors.ratio` (0.05), `httpErrors.for` (10m) |
| `VolumeFull` | The free share of the project's volume is below the ratio; only with `persistence.enabled` | warning | `volumeFull.availableRatio` (0.1), `volumeFull.for` (15m) |

- The thresholds live in the chart's values, not in `factory.yaml`: the default allowlist of
  tunables is still an [open question](product-spec.md#open-questions). `alerts.enabled: false`
  turns the rules off, `alerts.runbookURL` links each alert to its section of the project's
  `docs/runbook.md`.
- `CrashLooping` looks back over 5 minutes, because the waiting reason clears at each restart:
  it fires after up to `for` plus 5 minutes, and clears up to 5 minutes after the container
  recovers.
- The rules render only where the VictoriaMetrics operator is installed, so a project still
  deploys on a cluster without it.
- `HTTPErrors` reads Traefik's request metrics, scraped by the `traefik` VMPodScrape of the
  monitoring values. Traefik names the service of an Ingress backend
  `<namespace>-<service>-<port>@kubernetes`.
- `VolumeFull` needs a storage driver that reports kubelet volume statistics. `local-path`, the
  v1 storage, does not: on it the alert never fires.
- The stack's own default rules (for example `KubePodCrashLooping`) still cover the whole
  cluster; the project rules add the project's name, thresholds and runbook.

## Grafana MCP server

The `grafana-mcp` Application deploys Grafana's [MCP server](https://github.com/grafana/mcp-grafana)
(chart `grafana-mcp` of grafana-community), with the defaults in
[`values/grafana-mcp/values.yaml`](../values/grafana-mcp/values.yaml). The agents use it to search
dashboards, query metrics and logs, and read alert rules.

- **Inside the cluster only**: a `ClusterIP` Service, no Ingress. Agents call
  `http://grafana-mcp.monitoring.svc:8000/mcp` (streamable HTTP), with the header
  `Authorization: Bearer <server-token>`. The server also refuses any other `Host` header.
- **Read-only**: Grafana sees it as a service account with the Viewer role, and the write tools
  are turned off (`--disable-write`).
- **Off by default**: it cannot start without its token, so the instance turns it on once the
  Secret exists, or once its values are in the secret store.

### Turn it on in an instance

1. In Grafana, as an administrator: *Administration > Users and access > Service accounts > Add
   service account*, named `grafana-mcp`, role **Viewer**. Then *Add service account token*, with
   no expiry or with one the instance tracks, and copy the token.
2. Provide the Secret `grafana-mcp` in the namespace `monitoring`, with two keys:
   - `grafana-token`: the token of step 1;
   - `server-token`: a random bearer token for the agents, for example `openssl rand -hex 32`.

   With [External Secrets](secrets.md) on (`externalSecrets.enabled=true`), create the two
   values in the store `platform`, as `GRAFANA_MCP_GRAFANA_TOKEN` and `GRAFANA_MCP_SERVER_TOKEN`:
   the `grafana-mcp` Application then creates the Secret from
   [`values/grafana-mcp/external-secrets.yaml`](../values/grafana-mcp/external-secrets.yaml)
   (the instance can change the store or the names in its own `grafana-mcp/external-secrets.yaml`).
   Otherwise, add the Secret to the infra repository, SOPS-encrypted.
3. In the same pull request, add the Helm parameter `applications.grafana-mcp.enabled=true` to
   the root application patch (see [values-contract.md](values-contract.md#root-application-patch)).

To rotate a token, replace the value in the store (or in the SOPS Secret); the Deployment does not
restart by itself, so restart it (or delete its pod) once the Secret has the new value. From the
store, that is after the next refresh (one hour at most), or at once after
`kubectl -n monitoring annotate externalsecret grafana-mcp force-sync=$(date +%s) --overwrite`.

### Check it

From a pod in the cluster, with the server token:

```sh
curl -s http://grafana-mcp.monitoring.svc:8000/mcp \
  -H "Authorization: Bearer $SERVER_TOKEN" -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"check","version":"0"}}}'
```

then call the tools `search_dashboards` and `query_prometheus` with the session id the answer
returns (header `Mcp-Session-Id`).
