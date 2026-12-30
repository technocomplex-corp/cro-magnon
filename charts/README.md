# charts

In-house Helm charts, written only for the factory's own components (the Ops and Dev agents,
any tool without an official chart, and the factory's own content for a tool, such as the
dashboards and scrape targets of [`factory-monitoring`](factory-monitoring/), see
[docs/dashboards.md](../docs/dashboards.md), and the External Secrets configuration of
[`secret-stores`](secret-stores/) and [`component-secrets`](component-secrets/), see
[docs/secrets.md](../docs/secrets.md), the ClusterIssuers of cert-manager in
[`cluster-issuers`](cluster-issuers/) and Traefik's transitional fixed default certificate in
[`traefik-default-certificate`](traefik-default-certificate/), see [docs/certificates.md](../docs/certificates.md), and the forge's [`buildkit`](buildkit/),
[`forgejo-runner`](forgejo-runner/) and
[`forge-config`](forge-config/), see
[docs/forge.md](../docs/forge.md), the single sign-on Secret of a tool, [`sso`](sso/), see
[docs/single-sign-on.md](../docs/single-sign-on.md), and the K8up backup of a service with
its copy before an upgrade, [`backup`](backup/), see [docs/backup.md](../docs/backup.md), and the
agents' read-only access to the cluster, [`agent-reader`](agent-reader/), see
[docs/agent-reader.md](../docs/agent-reader.md), Dev, the Orca server, [`dev`](dev/), see
[docs/dev.md](../docs/dev.md), the agents' MCP servers: the forge's,
[`forge-mcp`](forge-mcp/), and the NetworkPolicy of each, [`mcp-network-policy`](mcp-network-policy/),
see [docs/mcp-servers.md](../docs/mcp-servers.md), and the agents' gateway to the MCP servers,
[`agent-gateway`](agent-gateway/), see [docs/agent-gateway.md](../docs/agent-gateway.md)). Third-party tools use their official charts with
values from [`values/`](../values/); there is no single umbrella chart, so each component is
deployed and upgraded on its own.
