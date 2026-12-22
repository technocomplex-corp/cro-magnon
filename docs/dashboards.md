# Grafana dashboards

The monitoring stack (`values/monitoring/values.yaml`: VictoriaMetrics, VictoriaLogs, Grafana)
ships the chart's default dashboards: nodes, pods, Kubernetes views, and the stack's own
components. On top of them, ai-factory ships its own dashboards to every instance.

## How they are shipped

Dashboards come from ConfigMaps labelled `grafana_dashboard: "1"` in the `monitoring`
namespace, which Grafana's dashboard sidecar writes to disk and Grafana re-reads by itself.
Nothing is done by hand after Argo CD syncs.

The factory's dashboards live in the in-house chart
[`charts/factory-monitoring`](../charts/factory-monitoring/), deployed by the
`factory-monitoring` Application (sync wave `5`, after the monitoring stack):

| File | Role |
| --- | --- |
| `dashboards/*.json` | One dashboard per file, rendered as one ConfigMap each |
| `templates/scrapes.yaml` | The scrape targets the dashboards need and nothing else provides (below) |
| `values.yaml` | Which scrape targets are on, and the namespace, pod labels and port name they select |

To change a dashboard, edit it in Grafana, export it as JSON (without the option that exports
it for sharing externally) and replace its file through a pull request. Grafana does not save
a dashboard provisioned from a file; a copy saved under another name lives only in that
instance's database. Keep the data source UIDs `VictoriaMetrics` and `VictoriaLogs`: they are
the ones the monitoring stack provisions.

### Scrape targets

| Target | Port | Used for | Provided by |
| --- | --- | --- | --- |
| node-exporter, kubelet, kube-state-metrics | | Node and Cluster rows | The monitoring stack's defaults |
| Traefik (`traefik` namespace) | `metrics` (9100) | Projects row: requests, status codes and latency per service | The `traefik` VMPodScrape in [`values/monitoring/values.yaml`](../values/monitoring/values.yaml) |
| Argo CD application controller (`argocd` namespace) | `metrics` (8082) | `argocd_app_info`: sync and health of every Application | This chart (`scrape.argocd`) |

The VictoriaMetrics agent selects every `VMPodScrape` of the cluster. An instance that moves
Argo CD to another namespace, or renames its metrics port, overrides `scrape.argocd` in
`values/factory-monitoring/values.yaml` of its infra repository.

## Factory overview

The factory at a glance (UID `factory-overview`, tag `factory`). The **Namespace** variable
(several values, or All) filters every row but the first.

| Row | Panel | Source |
| --- | --- | --- |
| Node | CPU used, memory used (gauges per node) | node-exporter: `node_cpu_seconds_total`, `node_memory_MemAvailable_bytes` / `node_memory_MemTotal_bytes` |
| Node | Disk used (per node and mount point) | node-exporter: `node_filesystem_avail_bytes` / `node_filesystem_size_bytes`, virtual file systems excluded |
| Cluster | Pods not Ready (count and list): Pending or Unknown pods, and Running pods not Ready | kube-state-metrics: `kube_pod_status_phase`, `kube_pod_status_ready`; finished pods (`Succeeded`, `Failed`) are not counted |
| Cluster | Container restarts over the last 24 h, per pod, whatever the time range | kube-state-metrics: `kube_pod_container_status_restarts_total` |
| Cluster | Persistent volumes (space used per claim) | kubelet: `kubelet_volume_stats_used_bytes` / `kubelet_volume_stats_capacity_bytes` |
| Projects | HTTP requests, 5xx responses (per second) and p95 latency, per namespace | Traefik: `traefik_service_requests_total`, `traefik_service_request_duration_seconds_bucket` |
| Argo CD and logs | Applications with their sync and health status | Argo CD: `argocd_app_info`, filtered on the destination namespace |
| Argo CD and logs | Latest error lines | VictoriaLogs: lines whose `level` or message holds the word error, fatal or panic |

Colored thresholds: CPU, memory and disk turn orange at 70 % and red at 85 %; persistent
volumes at 80 % and 90 %; any pod not Ready, and restarts from 1 (orange) and 5 (red).

### Limits

- **Projects** counts the services Traefik reaches through a Kubernetes **Ingress**, the
  factory's standard. Traefik names their service `<namespace>-<service>-<port>@kubernetes`;
  the dashboard rebuilds that name from kube-state-metrics' `kube_ingress_path` to find the
  namespace, so names containing dashes are attributed correctly. Services behind Traefik's own
  `IngressRoute` resources are not shown.
- **Persistent volumes** shows only the volumes the kubelet reports. `local-path` creates
  `hostPath` volumes by default, which report no usage: their space is the disk of the node
  that holds them, shown in the **Node** row.
- **Latest error lines** is a word search, not a parser: it misses errors logged without one
  of those words, and shows lines that mention them in passing.
