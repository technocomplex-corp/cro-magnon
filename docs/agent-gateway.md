# Agent gateway: agentgateway

The factory's agents reach its MCP servers (Kubernetes read-only, Grafana, the forge, and the
ones agents publish later) through one endpoint inside the cluster, the agent gateway
([`charts/agent-gateway`](../charts/agent-gateway/)). An agent holds no credential of the
factory: it presents only its identity, a Kubernetes ServiceAccount token, and the gateway
decides, tool by tool, what it may see and call. The servers hold their own access. Off by
default.

Decided by the owner (2026-12-30): an access gateway for the agents (Architecture Work AW-004,
scenario B), and the gateway is **agentgateway**, pinned, never below 1.4, in standalone mode,
deny by default, the access rules in a file only the owner can change. **Decided**.

## What it deploys

In the namespace `agent-gateway` (Pod Security `restricted`):

| Resource | Role |
| --- | --- |
| Deployment `agent-gateway` | agentgateway, with its configuration, and the JWKS fetcher (an init container and a sidecar) |
| ConfigMap `agent-gateway` | agentgateway's configuration, rendered from the values (backends, access rules), and the fetcher's script |
| Service `agent-gateway` | ClusterIP, port `8080`: the agents use `http://agent-gateway.agent-gateway.svc:8080/mcp` |
| NetworkPolicy `agent-gateway` | Only the pods of `clientNamespaces` reach the gateway, on its MCP port; none by default |
| ServiceAccount `agent-gateway` | The fetcher's identity, to read the cluster's signing keys; no role is bound to it |

No Ingress and no route: the gateway is reachable inside the cluster only. No Secret: the
gateway holds no credential.

## Version

**agentgateway v1.8.1**, released on 2026-12-01: the latest release on 2026-12-30, when this
component was built (the 1.9.0 line had only alpha releases). Pinned by its image tag in
[`charts/agent-gateway/values.yaml`](../charts/agent-gateway/values.yaml).

The chart refuses a release below its minimum version, 1.8.0 (in
[`_helpers.tpl`](../charts/agent-gateway/templates/_helpers.tpl), not a value): 1.4.0 fixed
[GHSA-mvgg-jvj2-4frq](https://github.com/agentgateway/agentgateway/security/advisories/GHSA-mvgg-jvj2-4frq)
(an MCP session could cross routes and overwrite the authorization policy), and later releases
fixed other MCP authorization advisories, up to 1.8.0
([GHSA-qm3r-hhvc-62cp](https://github.com/agentgateway/agentgateway/security/advisories/GHSA-qm3r-hhvc-62cp),
an invalid tool call ID bypassing the authorization, fixed in 1.7.0;
[GHSA-gghm-86rw-mm23](https://github.com/agentgateway/agentgateway/security/advisories/GHSA-gghm-86rw-mm23),
fixed in 1.8.0). It never goes below 1.4.0. The chart also refuses any image repository but
agentgateway's (`ghcr.io/agentgateway/agentgateway`) and, for the JWKS fetcher, the official Python
image: the values only choose the tags.

To bump it, in one pull request:

1. set `image.tag` in `charts/agent-gateway/values.yaml` to the new release (`vX.Y.Z`);
2. set `AGENTGATEWAY_VERSION` and `AGENTGATEWAY_SHA256` in
   [`.forgejo/workflows/agent-gateway.yaml`](../.forgejo/workflows/agent-gateway.yaml), the
   checksum from the release's `agentgateway-linux-amd64.sha256`;
3. read the release notes for changes to the configuration file, the `mcpAuthorization` rules or
   the request log, and raise the minimum version when the release fixes an advisory.

Renovate tracks the image (the chart's values) and opens the pull request for step 1; the CI
test fails until step 2 is done, since it runs the binary of the workflow against the chart's
tag.

## Standalone mode

agentgateway runs from a configuration file, rendered by Helm into a ConfigMap, not from the
Kubernetes Gateway API through its controller.

Checked against v1.8.1 (2026-12-30): its Kubernetes resources now carry both pieces that the
decision waited for. `AgentgatewayPolicy` has `traffic.jwtAuthentication` (issuers, audiences,
an inline JWKS or a remote one reached through a backend reference) and
`backend.mcp.authorization` (CEL rules evaluated per tool, which filter `tools/list` and refuse
`tools/call`), the same engine as the file's `jwtAuth` and `mcpAuthorization`. The gap that kept
the factory on standalone mode looks closed in that release. Moving to the controller would add
its deployment, the Gateway API CRDs and its cluster-wide RBAC, and the same deny-by-default
care (an empty rule set allows everything there too). Whether to move is the owner's choice:
**Open**. Until then the standalone mode stays, as decided.

The chart is the factory's own, not agentgateway's `agentgateway-standalone` chart: that chart
takes the configuration as raw values, where an empty or missing rule list opens every tool and a
rule is free CEL. This chart renders the rules from a structured list, validates every value that
goes into an expression, and always keeps deny by default (below). Its pod follows the official
chart's (probes on port 15021, metrics on 15020, read-only root filesystem).

## Agent identity

An agent is identified by its Kubernetes ServiceAccount. It sends a projected token of that
ServiceAccount, bound to the audience `agent-gateway`, as a bearer token. The gateway checks it as
a JWT: signature against the cluster's signing keys, issuer (`auth.issuer`), audience
(`agent-gateway`, fixed by the chart) and expiry. A token with no audience `agent-gateway`, such as a pod's default
token, is refused, so is any other token: there is no static API key.

An agent's pod gets such a token with a projected volume, which the kubelet renews on its own:

```yaml
volumes:
  - name: agent-gateway-token
    projected:
      sources:
        - serviceAccountToken:
            audience: agent-gateway
            expirationSeconds: 3600
            path: token
```

The agent reads the file again before it expires (the kubelet rewrites it at 80% of its
lifetime) and sends `Authorization: Bearer <token>` to `/mcp`.

agentgateway reads a remote JWKS without a credential nor a private CA, and the API server's
keys (`/openid/v1/jwks`) need both. The **JWKS fetcher**
([`files/fetch_jwks.py`](../charts/agent-gateway/files/fetch_jwks.py), Python's standard library)
reads them with the gateway's own ServiceAccount token (the default
`system:service-account-issuer-discovery` binding of Kubernetes lets every ServiceAccount read
them) and the cluster's CA, and writes them to a file that agentgateway watches: once in an init
container, so that the gateway never starts without keys, then every `jwksFetcher.refreshSeconds`
(300) in a sidecar, so that a rotation of the cluster's keys reaches it. The fetcher first checks
the cluster's issuer against `auth.issuer`, and refuses to start on a mismatch, with the value to
set. Only the fetcher mounts a token, for the API server's audience; the gateway's container
mounts none.

## Backends

Each MCP server is a Service of the cluster, speaking MCP over streamable HTTP, listed by name in
the instance's `values/agent-gateway/values.yaml`:

```yaml
backends:
  grafana:
    url: http://grafana-mcp.monitoring.svc:8000/mcp
  kubernetes:
    url: http://kubernetes-mcp.kubernetes-mcp.svc:8080/mcp
  forge:
    url: http://forge-mcp.forge-mcp.svc:8080/mcp
```

The factory's servers, their URLs and their tools are listed in [MCP servers](mcp-servers.md).

The gateway multiplexes them behind its single `/mcp`: each tool is named `<backend>_<tool>`
(always prefixed, so that names do not change when a backend is added). A backend that does not
answer leaves the others working (`failureMode: failOpen`). `enabled: false` keeps an entry but
drops it from the gateway. A name is a DNS label of at most 32 characters, a URL a plain `http` or
`https` one; the render fails otherwise.

Listing a backend opens nothing: none of its tools is reachable until an access rule allows it.
An agent may therefore publish an MCP server (a pull request that adds its deployment and its
entry here) without being able to use it.

The gateway controls only what goes through it. Each MCP server must also refuse every other
client, so that an agent cannot call it directly, with the server's own credentials, outside the
rules and the audit log: the factory's servers let in only the gateway's namespace, `agent-gateway`
(`mcpServers.clientNamespaces`, [MCP servers](mcp-servers.md)); set
`mcpServers.clientPodLabels` to `app.kubernetes.io/name: agent-gateway`, the label of the
gateway's pods, to narrow it to them. A server without such a policy is not listed.

## Access rules

**Deny by default**: with no rule, a valid token sees no tool and calls none. A rule allows one
agent (a ServiceAccount, by namespace and name) to see and call the tools it lists, of one
backend:

```yaml
access:
  - serviceAccount: {namespace: agents, name: ops}
    backend: grafana
    url: http://grafana-mcp.monitoring.svc:8000/mcp
    tools: [search_dashboards, query_prometheus]
```

A rule names the URL of the backend it approves, and is active only while `backends` has that
backend, enabled, at that URL. Backends are in the unprotected `values.yaml`: moving one to another
server, renaming, removing or turning it off makes its rules inactive (denied) until the owner
updates them, and never sends an approved rule to another server nor breaks the render.

The gateway filters `tools/list` to the allowed tools and refuses any other `tools/call`; a
refused call never reaches the server. Rules grant tools only: no prompt nor resource of a
backend is reachable. A tool is named explicitly, with no wildcard, so that a tool a server adds
later stays closed until a rule names it. Each rule is approved once, for that agent and those
tools, not per call.

The chart turns each rule into one of agentgateway's CEL `allow` expressions, after checking that
every value is a plain name or URL (a value that could change an expression's meaning fails the
render), and always puts `false` first: agentgateway allows everything when its rule set is empty,
and that first rule keeps the set an allowlist even when `access` is empty.

### Kept in a file only the owner can change

The instance keeps the rules in their own file, `values/agent-gateway/access.yaml` of the instance
repository, and protects that file on the forge: a change to it needs the owner's approval. An
agent may propose a rule in a pull request; it cannot make it effective.

The Application reads it last (`instanceValueFiles`, see
[values contract](values-contract.md#parameters-of-the-app-of-apps-chart)), right after the
factory's [`values/agent-gateway/access.yaml`](../values/agent-gateway/access.yaml), which sets
`access: null`: Helm then drops any rule set before, in the unprotected `values.yaml` for example.
The rules come from the instance's `access.yaml` only, and without that file there is no rule.
Nothing else in the values can widen an access: the token audience and the image repositories
are fixed by the chart, the signing keys always come from the cluster, a wrong `auth.issuer` only
stops the gateway, and `clientNamespaces` decides who reaches the gateway, not what it allows.

## Audit

agentgateway logs every request as one JSON line on stdout, which the monitoring stack's log
collector sends to VictoriaLogs like every pod's logs. A line of an MCP call carries:

| Field | Value |
| --- | --- |
| `jwt.sub` | The agent: `system:serviceaccount:<namespace>:<name>` |
| `mcp.method.name` | `initialize`, `tools/list`, `tools/call`, ... |
| `mcp.target`, `gen_ai.tool.name` | The backend and the tool of a call |
| `http.status` | `200` when served; `401` for a refused token; `400` or `403` for a refused call |
| `reason`, `error` | Why a request was refused: `JwtAuth` (the token), `Authorization` (no rule allows the tool) |

The MCP session id is removed from the log. In Grafana (Explore, VictoriaLogs), the calls of the
gateway:

```text
scope:request mcp.method.name:"tools/call" | fields _time, jwt.sub, mcp.target, gen_ai.tool.name, http.status, reason
```

## Turn it on in an instance

1. Check the cluster's issuer: `kubectl get --raw /.well-known/openid-configuration` (field
   `issuer`). If it is not `https://kubernetes.default.svc.cluster.local`, set `auth.issuer` in
   `access.yaml`.
2. In the instance repository, add `values/agent-gateway/values.yaml` with the `backends` and the
   agents' namespaces (`clientNamespaces`), and `values/agent-gateway/access.yaml` with the
   rules the owner approves (`access: []` for none yet), and `auth.issuer` if step 1 needs it;
   protect `access.yaml` on the forge (protected file pattern, the owner's approval required).
3. Set `applications.agent-gateway.enabled=true` on the root application.
4. Give each agent's pod the projected token above, and the gateway's address.

## Turn it off

`applications.agent-gateway.enabled=false`. The component has `pruneOnDisable`: Argo CD deletes
its Deployment, ConfigMap, Service, NetworkPolicy and ServiceAccount. The MCP servers keep
running; nothing reaches them through the gateway any more. Removing a rule revokes that access
alone, at the next sync (the gateway restarts with its new configuration).

## Tests

On pull requests, with no cluster (the `agent-gateway` workflow):

- [`test/agent-gateway/render.sh`](../test/agent-gateway/render.sh): the Application is off by
  default and reads the factory's then the instance's `access.yaml` last; the chart renders with
  and without backends and rules, with `false` as the only rule by default, one expression per
  rule, a backend turned off left out, rules of a backend turned off, moved or removed inactive,
  the pod restarted when the rules change; in the Application's file order, a rule of the
  instance's `values.yaml` dropped with or without an instance `access.yaml`; a ClusterIP Service,
  a NetworkPolicy that lets no client in by default, no Secret, Ingress or RBAC binding, the API
  token in the fetcher's containers only, and a Pod Security `restricted` pod; it refuses a tool,
  ServiceAccount, namespace, backend or URL value that could change an expression, a rule without
  its URL, an empty tool list, another image repository, and a release below the minimum
  version. [`test/bootstrap/render.sh`](../test/bootstrap/render.sh) validates the
  manifests with kubeconform, with every component.
- [`test/agent-gateway/gateway.sh`](../test/agent-gateway/gateway.sh): agentgateway's binary, at
  the chart's version, runs the configuration the chart renders in front of a small fake MCP
  server ([`fake_mcp.py`](../test/agent-gateway/fake_mcp.py)), with keys from the chart's JWKS
  fetcher run against a fake API server. With a rule, the allowed agent sees and calls only its
  tools, and only those calls reach the server; an agent with no rule, or the same name in another
  namespace, sees and calls nothing; no token, another audience, another issuer, an expired token,
  an unknown key and a forged signature are refused. The fetcher refuses a cluster with another
  issuer and works only with the API server's consent; after each of two rotations of the
  cluster's keys, a token of the new key is accepted and one of the old key refused. With no rule at all, nothing is
  visible. The request log names the agent, backend, tool and decision, without the session id.
