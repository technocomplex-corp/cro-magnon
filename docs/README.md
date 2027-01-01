# docs

Documentation of the factory: the product specification, architecture, decisions and guides.
Agents and contributors read this directory before making a change. It contains only generic
content: documentation specific to one installation lives in the private infra repository.

## Contents

- [Product specification](product-spec.md): the factory's architecture, decisions and build
  plan, with a status (Decided, Proposed, Open) on every choice.
- [Bootstrap](bootstrap.md): how a factory instance goes from an empty Kubernetes cluster to a
  running factory, and how to test the bootstrap locally.
- [The factory command](factory-command.md): `technocomplex`, the owner's command for the
  factory layer: its one-line installer, configuration and commands.
- [Values contract](values-contract.md): what the private infra repository provides to this
  repository, where, and how the factory reads it.
- [Secrets](secrets.md): bootstrap secrets in SOPS, the others in an external secret store
  (Infisical by default) through External Secrets; how to add one.
- [Monitoring](monitoring.md): metrics, logs, the default alerts of the projects, and the
  Grafana MCP server the agents query.
- [Grafana dashboards](dashboards.md): the dashboards ai-factory ships to every instance,
  starting with the Factory overview, and how to change them.
- [Certificates](certificates.md): cert-manager and its Let's Encrypt issuers (DNS-01 through
  Cloudflare), how a factory host name gets its certificate, how to turn it on.
- [Backups](backup.md): K8up, the factory's backup tool, to one Cloudflare R2 bucket per
  service; how a service declares its backup, the common alerts, a backup now, the restore.
- [The forge](forge.md): Forgejo in the cluster, its Actions runner and BuildKit service, its
  backup and restore; how to turn it on.
- [Single sign-on](single-sign-on.md): Cloudflare Access as the OIDC provider of each factory
  tool, one Cloudflare application per tool; Forgejo's from the factory, how to turn it on, and
  the break-glass of each tool.
- [Agents' read access to the cluster](agent-reader.md): `agent-reader`, the agents' read-only
  role (no Secrets, no exec, no write), their kubeconfig in Infisical for the agents outside the
  cluster, their own ServiceAccounts for those inside; how to renew and revoke.
- [Dev in the cluster](dev.md): the `dev` component, Orca with its console and preview proxy on
  one home volume, its secrets, access through Cloudflare Access, the forge through its Service,
  its nightly backup and restore; how to turn it on.
- [Design: a light Orca Server image](orca-server-image.md): Dev's image on Orca's server-only
  package, without the browser client; agents, git accounts and forge CLIs à la carte from the
  console, MCP servers in Orca's own settings (cro-magnon#145; **Decided**, validated by the
  owner: Orca pinned by the image, the agents updated automatically), with what was tested.
- [Agent gateway](agent-gateway.md): `agent-gateway`, agentgateway in front of the factory's MCP
  servers: agents identified by their ServiceAccount token, every tool denied until an access rule
  allows it, every call logged; its version and how to bump it, how to turn it on.
- [The agents' MCP servers](mcp-servers.md): the MCP servers behind the agent gateway,
  Kubernetes (read-only, with agent-reader's role), Grafana and the forge (read-only, with its own
  account); each holds its own access, the agents none; their tools, how to turn them on.
- [Incidents and lessons](incidents.md): where the agents record incidents and what they
  learn, and the rules they follow.
