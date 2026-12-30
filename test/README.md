# test

Tests of the factory itself, run locally and in CI.

| Directory | Contents |
| --- | --- |
| [`install/`](install/) | The installer of the `technocomplex` command, run against a local bare repository (run on pull requests, see [docs/factory-command.md](../docs/factory-command.md#test)) |
| [`technocomplex/`](technocomplex/) | The `technocomplex` command, with stubs of docker, kubectl, helm and sops instead of a cluster, its `forge-secrets` and `forge-accounts` scripts against a stubbed Infisical and a fake Forgejo API, and `forge init` and `status` against a fake cluster; [`all.sh`](technocomplex/all.sh) runs them all in parallel, as CI does (run on pull requests, see [docs/factory-command.md](../docs/factory-command.md#test)) |
| [`bootstrap/`](bootstrap/) | Rendering checks (run on pull requests), with the offline `kubectl auth can-i` of agent-reader's RBAC ([`agent_reader_rbac.py`](bootstrap/agent_reader_rbac.py)) and the kind end-to-end test (run by hand only) of the Argo CD bootstrap (see [docs/bootstrap.md](../docs/bootstrap.md#test-locally)) |
| [`forge/`](forge/) | Rendering, policy and script checks of the forge package, the permission tests of its accounts against a throwaway Forgejo in a container, and a test build through rootless BuildKit (run on pull requests, see [docs/forge.md](../docs/forge.md#tests)) |
| [`backup/`](backup/) | Rendering, policy and alert-rule checks of K8up and the services' backups and of the copy before an upgrade, the hook's unit tests, the rollback against a fake cluster, and the forge's backup command and restore against Forgejo's own binary (run on pull requests, see [docs/backup.md](../docs/backup.md#tests)) |
| [`dev/`](dev/) | Rendering, Pod Security, secrets, git and backup checks of Dev's package, `charts/dev` (run on pull requests, see [docs/dev.md](../docs/dev.md#tests)) |
| [`certificates/`](certificates/) | Rendering, issuer and Pod Security checks of cert-manager and its ClusterIssuers, and of the factory's Ingresses that ask them for a certificate (run on pull requests, see [docs/certificates.md](../docs/certificates.md#tests)) |
| [`agent-gateway/`](agent-gateway/) | Rendering checks of the agent gateway, and agentgateway's own binary with the rendered configuration in front of a fake MCP server, with the chart's JWKS fetcher against a fake API server: deny by default, an allowed tool, refused tokens, a key rotation, the audit log (run on pull requests, see [docs/agent-gateway.md](../docs/agent-gateway.md#tests)) |
| [`mcp/`](mcp/) | Pod Security checks of the agents' MCP servers, and a smoke test of the Kubernetes MCP server's image that checks it offers its read-only tools only (run on pull requests, see [docs/mcp-servers.md](../docs/mcp-servers.md#tests)); the forge's MCP server runs in `forge/` |
| [`lib/`](lib/) | Checks shared by the others: the kubeconform arguments of the render checks, and [`pod_rules.py`](lib/pod_rules.py), which checks rendered pod templates for rules the Kubernetes API server enforces and kubeconform's schemas do not (a container name used twice in a pod, ...) |
