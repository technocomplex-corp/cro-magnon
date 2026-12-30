# The agents' MCP servers

The factory's agents reach the factory through MCP servers, behind one agent gateway that checks
each agent's identity and which tools it may call (Architecture Work AW-004, scenario B: an access
gateway for the agents, **Decided** by the owner on 2026-12-30). The target is that **no agent holds
a factory credential**: each MCP server holds its own access, inside the cluster, and an agent
presents only its identity to the gateway.

This page covers the servers. The gateway is its own component, which lists them as backends from
its values, and holds the rules that say which agent may call which tool.

| Component | Server | Version | Namespace | Service (streamable HTTP) | Its access |
| --- | --- | --- | --- | --- | --- |
| `kubernetes-mcp` | [containers/kubernetes-mcp-server](https://github.com/containers/kubernetes-mcp-server), its chart | 0.2.0 (2026-12-07) | `kubernetes-mcp` | `http://kubernetes-mcp.kubernetes-mcp.svc:8080/mcp` | Its ServiceAccount, bound to agent-reader's ClusterRole |
| `grafana-mcp` | [grafana/mcp-grafana](https://github.com/grafana/mcp-grafana), chart `grafana-mcp` of grafana-community | 2.10.0 (2026-12-18), chart 0.48.0 | `monitoring` | `http://grafana-mcp.monitoring.svc:8000/mcp` | A Grafana service account token, role Viewer |
| `forge-mcp` | [forgejo-mcp](https://git.b4mad.industries/agentic-forges/forgejo-mcp), [`charts/forge-mcp`](../charts/forge-mcp/) | v3.7.1 (2026-12-07) | `forge-mcp` | `http://forge-mcp.forge-mcp.svc:8080/mcp` | The token of its own forge account, `forge-mcp`, which only reads |

Each is off by default and turned on alone (`applications.<name>.enabled`), runs in its own pod,
and is reachable inside the cluster only: a `ClusterIP` Service, no Ingress. The versions are the
latest released when they were chosen, pinned in [`apps/values.yaml`](../apps/values.yaml)
(the charts) and [`charts/forge-mcp/values.yaml`](../charts/forge-mcp/values.yaml) (forgejo-mcp's
image); Renovate proposes the next ones.

## Network

`kubernetes-mcp` and `forge-mcp` do not authenticate their callers: whoever reaches them acts with
their access. So they run each alone in a namespace at Pod Security `restricted`, and a
NetworkPolicy ([`charts/mcp-network-policy`](../charts/mcp-network-policy/)) lets in only the pods
of `mcpServers.clientNamespaces` (root application parameter, default `agent-gateway`, the
gateway's namespace) and, when `mcpServers.clientPodLabels` is set, only those of its pods that
carry these labels: the gateway's own, so that another workload of its namespace (a debug pod, a
sidecar of another tool) cannot reach the servers either. Without the labels, the gateway's
namespace must hold nothing but the gateway. An application marked `mcpServer: true` in
`apps/values.yaml` gets the policy; the render fails when another enabled application shares its
namespace. The policy holds only where the cluster's network plugin enforces NetworkPolicies: on a
plugin that does not, any pod of the cluster reaches these servers.

`grafana-mcp` stays in `monitoring`, where its Grafana is, and checks a bearer token itself
(`server-token`, [monitoring](monitoring.md#grafana-mcp-server)): its caller sends
`Authorization: Bearer <server-token>`.

How a gateway calls each one:

| Server | Header to send | Header to never forward |
| --- | --- | --- |
| `kubernetes-mcp` | None | `Authorization`: ignored (`cluster_auth_mode = "kubeconfig"`), the server always uses its own ServiceAccount |
| `grafana-mcp` | `Authorization: Bearer <server-token>` | The agent's own token |
| `forge-mcp` | None | `Authorization`: a request that carries one is sent to Forgejo with that header instead of the server's token, so an agent's token would be refused (or act as that agent) |

Each server also checks the `Host` header against its Service's names (DNS rebinding protection):
the gateway calls them by those names.

## Kubernetes

The server reads the cluster with its own ServiceAccount, `kubernetes-mcp`, bound by a
ClusterRoleBinding (`kubernetes-mcp-agent-reader`) to the ClusterRole `agent-reader`
([agent-reader](agent-reader.md#what-the-agents-see-and-what-they-do-not)): get, list and watch on
the whole cluster but Secrets, pod logs included; no exec, no port-forward, no proxy, no write. Its
token is the one Kubernetes mounts in its pod and rotates; no agent holds it. It needs the
`agent-reader` component, which holds the role: the render fails without it.

RBAC is the access control. On top, its configuration
([`values/kubernetes-mcp/values.yaml`](../values/kubernetes-mcp/values.yaml)) keeps the tools it
offers to what that role allows: `read_only` (only the tools annotated read-only), the `core`
toolset only (not `config`, which shows the server's kubeconfig, nor `helm`, whose releases are
Secrets), no node proxy tools, and Secrets denied in its own client too.

Its tools (0.2.0):

| Tool | What it does |
| --- | --- |
| `namespaces_list` | List the namespaces |
| `events_list` | List events, of a namespace or all |
| `pods_list`, `pods_list_in_namespace` | List pods, with label and field selectors |
| `pods_get` | Get one pod |
| `pods_log` | A container's log (its tail, or the previous container's) |
| `pods_top`, `nodes_top` | CPU and memory of pods and nodes, when the cluster serves the metrics API |
| `resources_list`, `resources_get` | List or get any resource by apiVersion and kind, within the role |
| `api_resources_list` | The API resources of a kind (its apiVersion, whether namespaced) |

Not offered: `pods_exec`, `pods_run`, `pods_delete`, `resources_create_or_update`,
`resources_delete`, `resources_scale` (not read-only), `nodes_log`, `nodes_stats_summary` (the node
proxy, which the role refuses), `projects_list` (OpenShift), and the `config` toolset.

### Turn it on

1. Turn `agent-reader` on, if it is not ([agent-reader](agent-reader.md#turn-it-on)).
2. Set `applications.kubernetes-mcp.enabled=true` on the root application.

Nothing to store: its access is its ServiceAccount.

## Grafana

The Grafana MCP server is described in [monitoring](monitoring.md#grafana-mcp-server): a Grafana
service account with the Viewer role and `--disable-write`. Its read tools (2.10.0) cover
dashboards (`search_dashboards`, `get_dashboard_*`), data sources and their queries
(`list_datasources`, `query_prometheus`, `query_loki_logs`, `query_datasource` and the label
tools), alert rules, silences and annotations (`alerting_rules_read`, `alerting_silences_read`,
`get_annotations`), folders, snapshots, and Grafana's docs. It lists more tools than the factory's
Grafana serves (OnCall, Incident, Pyroscope, Tempo, provisioning): they fail when called. The full
list is the answer to `tools/list`; the gateway's rules allow the ones the agents need.

## Forge

forgejo-mcp calls Forgejo's API inside the cluster (`http://forgejo-http.forgejo.svc:3000`) with the
token of its own account, `forge-mcp`, that [`forge-config`](forge.md#accounts-and-protections)
creates: a restricted account in a read team on every repository of the organization, new ones on
creation (code, issues, pull requests, releases, wiki and Actions: read). Its token's scopes are
`read:repository`, `read:issue` and `read:user`. So it reads code, issues, pull requests and their
diffs and reviews, releases, the wiki, commit statuses and Actions runs, jobs and logs, and writes
nothing.

forgejo-mcp lists every tool it has (174 in v3.7.1), writing ones included: those fail, refused by
Forgejo for the token's scopes and the account's team. Its read tools are the ones it annotates
read-only (80 in v3.7.1), for example `get_repo`, `get_file_content`, `get_repo_tree`,
`list_repo_commits`, `list_repo_issues`, `search_issues`, `get_issue_by_index`,
`list_issue_comments`, `list_repo_pull_requests`, `get_pull_request_by_index`,
`get_pull_request_diff`, `list_pull_request_files`, `list_pull_reviews`, `get_commit_statuses`,
`list_workflow_runs`, `list_action_run_jobs`, `get_action_job_logs`, `list_releases`,
`get_wiki_page`. The gateway's rules allow those the agents need; writing through it (an issue, a
comment) would be a change of the account's rights and of its token's scopes, for the owner to
decide.

The pod mounts no Kubernetes token, reads its forge token from the Secret `forge-mcp` (key `token`)
through its environment, and runs as the image's non-root user on a read-only root file system.
forgejo-mcp has no health endpoint: its probes open its port, which it listens on only once it has
reached Forgejo.

### Turn it on

Once the forge's accounts are on (`forge-config`, [forge](forge.md#turn-the-accounts-on)):

1. Wait for `forge-config` to create the account `forge-mcp` (its next run, within five minutes of
   this version), then run `technocomplex forge-accounts`: it issues the account's token and stores
   it as `FORGE_MCP_TOKEN` in the platform store ([tokens](forge.md#tokens)). Before the account
   exists, it skips that token with a warning and issues the others. With External Secrets,
   the Application creates the Secret `forge-mcp` from
   [`values/forge-mcp/external-secrets.yaml`](../values/forge-mcp/external-secrets.yaml).
2. Set `applications.forge-mcp.enabled=true` on the root application.

To renew the token: `technocomplex forge-accounts --replace forge-mcp`, then restart the
Deployment once the Secret has the new value (`kubectl -n forge-mcp rollout restart
deployment/forge-mcp`, after a `force-sync` of its ExternalSecret to skip the hourly refresh).

## Turn them off

`applications.<name>.enabled=false`. The three components have `pruneOnDisable`: Argo CD deletes
what they deployed. For `kubernetes-mcp`, that includes its binding to agent-reader's role, which
revokes its access; for `forge-mcp`, its Secret (the token stays in the store; revoke it by
blocking the account or issuing it again).

## Tests

On pull requests, with no cluster:

- [`test/bootstrap/render.sh`](../test/bootstrap/render.sh) renders the Applications and their
  charts, checks that the servers are off by default, in namespaces at `restricted`, with the
  NetworkPolicy of the gateway's namespace (and none with no client), that an MCP server sharing
  its namespace or `kubernetes-mcp` without `agent-reader` does not render, and runs the offline
  `kubectl auth can-i` of agent-reader on the ServiceAccount `kubernetes-mcp`: it reads what the
  agents read, and nothing more.
- [`test/mcp/check.sh`](../test/mcp/check.sh) holds the two servers' pods to Pod Security
  `restricted` with Kyverno.
- [`test/mcp/smoke.sh`](../test/mcp/smoke.sh) runs the Kubernetes MCP server's image with its
  rendered configuration and checks over MCP that it offers exactly the read-only tools above
  (a new release that adds a tool fails there, to be reviewed and documented), and refuses the
  others.
- [`test/forge/accounts.sh`](../test/forge/accounts.sh) checks the account `forge-mcp` against a
  throwaway Forgejo (it reads code, issues, pull requests, Actions runs and releases; it cannot
  push, open or comment an issue, review, merge, fork, release or set a secret), then runs
  forgejo-mcp's image with the arguments its chart renders and that account's token: it reads as
  `forge-mcp`, its writing tools are refused, a caller's own token is not replaced by the server's,
  and another `Host` is refused.

The Grafana MCP server is rendered by `render.sh`; it needs a Grafana to run.
