# Agents' read access to the cluster: agent-reader

The factory's agents read the cluster read-only, so that a diagnosis no longer needs the owner to
run `kubectl` and paste its output. The optional component `agent-reader`
([`charts/agent-reader`](../charts/agent-reader/)) holds the agents' read role; it is off by
default.

Decided by the owner (2026-12-29): the whole cluster but Secrets, pod logs included; for every
agent of the factory, Ops included. **Decided**.

The agents **outside** the cluster (Dev, on its machine) get it through a long-lived kubeconfig
kept in Infisical ([below](#agents-outside-the-cluster)). The owner's target is a controlled
access gateway (an MCP server) in front of the cluster; the kubeconfig is the transition until
then (**Decided**, owner, 2026-12-30).

## What it deploys

| Resource | Role |
| --- | --- |
| ClusterRole `agent-reader` | The agents' read role: `get`, `list` and `watch` on every resource it names, nothing else |
| ServiceAccount `agent-reader`, in the namespace `agent-reader` | The identity of the agents outside the cluster; its token is not in Git, and no pod mounts it |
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

## Agents outside the cluster

They read the cluster with a kubeconfig: the API server's address, the cluster's CA and a
long-lived token of the ServiceAccount `agent-reader`.
[`technocomplex agent-kubeconfig`](factory-command.md#technocomplex-agent-kubeconfig) creates it
and writes it to Infisical, with the owner's own login, without ever printing it:

| Key | Infisical project | Value |
| --- | --- | --- |
| `AGENT_KUBECONFIG` | `agents-dev` of the instance's `values/forge-config/tokens.yaml` (where `FORGE_DEV_TOKEN` is), its environment, path `/` | The kubeconfig, base64-encoded on one line; its context is `agent-reader`, its cluster `factory` |

The agents' machine reads that key, decodes it into a private file and points `KUBECONFIG` at it;
every agent on that machine may use it (owner's decision, 2026-12-29).

Each run of the command, in this order:

1. creates a new token: a Secret of type `kubernetes.io/service-account-token` for the
   ServiceAccount, named `agent-reader-token-<random>`, labelled
   `app.kubernetes.io/component=agent-token`. It is not in Git: Argo CD does not track it, and the
   cluster fills the token in;
2. builds the kubeconfig and checks it with the cluster: it must list pods, and must not read
   Secrets, exec, attach or port-forward into a pod, create a pod or a token, nor delete a
   deployment. An address this machine cannot reach (`--server`, the agents' network) is not
   checked, with a warning, and the previous tokens are then kept (step 4 is skipped); a
   certificate the cluster's CA does not sign is an error;
3. writes it to `AGENT_KUBECONFIG`;
4. revokes the previous tokens (deletes their Secrets) and checks that the cluster refuses one
   (asked again for up to 30 seconds: the API server caches a token a few seconds). It revokes
   nothing when `AGENT_KUBECONFIG` no longer holds this run's token (another run wrote meanwhile).

A failure before step 4 deletes the new token and keeps the previous one, so that a failed run
never takes a working kubeconfig away from the agents. When Infisical reports a failure, the key is
read back: if it holds the new kubeconfig, the run goes on; if it cannot be read, the new token is
kept with the previous ones. The API server's address is `--server URL` when given, else the one of the
kubeconfig already stored, else the owner's (refused when it is an address of the owner's machine
only, such as a tunnel on `127.0.0.1`).

### Renew and revoke

- **Renew**: run `technocomplex agent-kubeconfig` again. The previous token is refused at once,
  so the agents' machine must read the key again (at its next start, or by rereading it).
- **Revoke now**, for example when the agents' machine may be compromised:
  `kubectl -n agent-reader delete secret -l app.kubernetes.io/component=agent-token`. The
  kubeconfig in Infisical stops working; run the command again to issue a new one.
- **Revoke for good**: turn the component off (below). Deleting the ServiceAccount makes the
  cluster delete its tokens; delete `AGENT_KUBECONFIG` from Infisical too.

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
`values/agent-reader/values.yaml` with `extraSubjects` for the agents inside the cluster. Once
Argo CD has synced it, run `technocomplex agent-kubeconfig` for the agents outside the cluster.

## Turn it off

`applications.agent-reader.enabled=false`. The component has `pruneOnDisable`: Argo CD deletes the
role, its binding and the ServiceAccount, which revokes the access of every subject at once; the
cluster then deletes the tokens of that ServiceAccount.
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

[`test/technocomplex/agent-kubeconfig.sh`](../test/technocomplex/agent-kubeconfig.sh) runs the
command against a stubbed cluster and Infisical: a new token at each run, the kubeconfig checked
and written base64 on one line, the previous token revoked and refused, `--server`, failures (a
role that does more than read, a certificate error, Infisical down) that keep the previous token
and leave no new one, and no token printed nor passed on a command line.
