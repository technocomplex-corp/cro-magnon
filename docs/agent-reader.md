# Agents' read access to the cluster: agent-reader

The factory's agents read the cluster read-only, so that a diagnosis no longer needs the owner to
run `kubectl` and paste its output. The optional component `agent-reader`
([`charts/agent-reader`](../charts/agent-reader/)) holds the agents' read role; it is off by
default.

Decided by the owner (2026-12-29): the whole cluster but Secrets, pod logs included; for every
agent of the factory, Ops included. **Decided**.

How the agents **outside** the cluster (Dev, on its machine) get a credential for this role, a
key or file such as a kubeconfig, or a controlled access gateway (an MCP server), is **Open**: an
architecture work of the owner decides it. Until then, this component creates no token and no
kubeconfig.

## What it deploys

| Resource | Role |
| --- | --- |
| ClusterRole `agent-reader` | The agents' read role: `get`, `list` and `watch` on every resource it names, nothing else |
| ServiceAccount `agent-reader`, in the namespace `agent-reader` | The agents' read identity; no token is created nor mounted for it (see above) |
| ClusterRoleBinding `agent-reader` | The role, given to that ServiceAccount and to the ServiceAccounts of `extraSubjects` |

The namespace `agent-reader` enforces Pod Security `restricted`; no pod runs in it.

## What the agents see, and what they do not

They see, with `get`, `list` and `watch`:

- workloads and their state: pods and **their logs** (`pods/log`), events, deployments,
  statefulsets, daemonsets, replicasets, controller revisions, jobs, cronjobs, horizontal pod
  autoscalers, pod disruption budgets;
- the cluster: nodes, namespaces, configmaps, services, endpoints and endpoint slices, ingresses,
  ingress classes, network policies, persistent volumes and their claims, storage classes, CSI
  objects, priority classes, leases, resource quotas and limit ranges, ServiceAccounts (their names,
  not their tokens), roles and bindings, CRDs, admission webhooks, API services, and `kubectl top`
  when the cluster serves the metrics API;
- the factory's custom resources: Argo CD (Applications, ApplicationSets, AppProjects), K8up (its
  Schedules, backups, restores, snapshots...), External Secrets (ExternalSecrets, stores,
  PushSecrets: their references, not the values), KEDA (ScaledObjects and ScaledJobs), cert-manager
  (certificates, requests, issuers, ACME orders and challenges), Traefik (IngressRoutes,
  middlewares, TLS options and stores...), and the monitoring stack's scrapes, rules, VMAgent,
  VMAlert and VMSingle.

They do not get:

- **Secrets**, at all, in any namespace;
- `pods/exec`, `pods/attach`, `pods/portforward`, the node, pod and service proxies,
  `serviceaccounts/token` (no new token for any ServiceAccount), ephemeral containers, evictions;
- **any write**: no `create`, `update`, `patch`, `delete`, and no `impersonate`, `bind`,
  `escalate`, `approve` or `sign`;
- the custom resources with a field made for an inline credential: KEDA's TriggerAuthentications
  and ClusterTriggerAuthentications (a Vault token), VictoriaMetrics' VMUser, VMAuth, VMAlertmanager
  and VMAlertmanagerConfig, and External Secrets' generators. External Secrets' stores stay
  readable: only their test provider, `fake`, holds values inline, and the factory never uses it;
- any resource the role does not name: there is no wildcard, so a resource added to the cluster
  later stays unreadable until it is listed in
  [`clusterrole.yaml`](../charts/agent-reader/templates/clusterrole.yaml).

ConfigMaps are readable (owner's decision): a value that is secret belongs in a Secret, never in a
ConfigMap. Pod logs are readable too: a component must not log a secret.

## Agents inside the cluster

An agent that runs in the cluster (Ops) gets the role through its own ServiceAccount, with no
token copy: the instance binds it in `values/agent-reader/values.yaml`:

```yaml
extraSubjects:
  - name: ops          # the agent's ServiceAccount
    namespace: agents  # its namespace
```

Its pods then read the cluster with their mounted token, which Kubernetes rotates on its own. Only
ServiceAccounts are accepted, by name and namespace; the render fails otherwise.

## Turn it on

In the instance (see [values contract](values-contract.md#parameters-of-the-app-of-apps-chart)),
set `applications.agent-reader.enabled=true` on the root application, and add
`values/agent-reader/values.yaml` with `extraSubjects` for the agents inside the cluster.

## Turn it off

`applications.agent-reader.enabled=false`. The component has `pruneOnDisable`: Argo CD deletes the
role, its binding and the ServiceAccount, which revokes the access of every subject at once.
Removing one entry of `extraSubjects` revokes that agent's access alone.

## Tests

On pull requests, with no cluster, [`test/bootstrap/render.sh`](../test/bootstrap/render.sh)
renders the chart, validates it with kubeconform, checks that it is off by default and creates no
Secret, refuses an `extraSubjects` entry that is not a ServiceAccount by a valid name and
namespace, and runs [`agent_reader_rbac.py`](../test/bootstrap/agent_reader_rbac.py), an offline
`kubectl auth can-i` on the rendered RBAC: the ServiceAccount, and one bound through
`extraSubjects`, can read what the agents need, and cannot touch Secrets, exec, attach,
port-forward, proxy, ask a token, nor use any verb but `get`, `list` and `watch`; the role has no
wildcard, no `nonResourceURLs` and no aggregation. Its self-test checks that broken roles are
refused.
