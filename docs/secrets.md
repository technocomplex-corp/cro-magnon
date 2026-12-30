# Secrets

How the secrets of the factory and of its projects reach the cluster. The values of a secret
never go into Git in plain text, and never into this repository at all.

> **Superseded** (owner, 2026-12-23): every secret moves to the secret store, Infisical by
> default; SOPS, age and ksops are removed, and the only bootstrap secret is the store
> credentials, which `technocomplex install` asks for. See [Secrets](product-spec.md#secrets)
> and the [migration](product-spec.md#migration-to-the-three-layers). This page describes the
> SOPS setup as it works until then.

## Two kinds of secrets

| Kind | Examples | Where it lives | How it reaches the cluster |
| --- | --- | --- | --- |
| **Bootstrap** | The age key, the repository credentials of Argo CD, the credentials of the secret store itself, the single sign-on of Argo CD | SOPS-encrypted in the infra repository, or created by hand ([out-of-band secrets](values-contract.md#out-of-band-secrets)) | ksops in Argo CD, or `kubectl` at bootstrap |
| **Application** | Tokens of the agents and of the factory's tools, secrets of the projects | An external secret store (Infisical by default) | External Secrets Operator, from `ExternalSecret` manifests in Git |

A bootstrap secret is one the store cannot provide: it must exist before the cluster, before
Argo CD, or before External Secrets runs, or the owner needs it to diagnose or repair the
cluster while the store or External Secrets is down. Every other secret belongs in the store. An instance that does not
use an external store keeps all its secrets in SOPS, as before: everything below is off by
default.

### SOPS or the store

The rule (**Decided**, owner, 2026-12-22, [#63](https://github.com/technocomplex-corp/cro-magnon/issues/63)), for an instance that uses a store: a secret goes in
SOPS only if it is needed to start the cluster, or to repair it when the store or External
Secrets is down; everything else goes in the store. For each secret, ask:

1. Is it needed before External Secrets has read the store?
2. If the store or External Secrets is down, does the owner need it to diagnose or repair?

Yes to either: SOPS. Otherwise: the store. For example, the single sign-on of Argo CD goes in
SOPS: it is the way into Argo CD to repair External Secrets. Agent tokens, the keys of the
agents' GitHub Apps, LLM and messaging tokens, the image pull secrets of the agents and the
projects, and the projects' secrets go in the store. Two exceptions follow from question 1: a
GitHub App key that Argo CD uses as its repository credentials, and an image pull secret needed
by a component that runs before External Secrets (for example a private mirror of its image),
are bootstrap secrets.

- A new secret goes to the store by default. A pull request that puts one in SOPS says why,
  against these two questions.
- The SOPS list of an instance stays short: it grows only at installation or through such a
  pull request, and shrinks when secrets move to the store
  ([below](#move-a-secret-from-sops-to-the-store)). A secret that moves the other way, from
  the store to SOPS, follows the same steps in reverse, in one pull request.
- Backup copies go in the owner's password manager, outside the cluster and outside Git: the
  age private key and the store credentials, which unlock everything else, and each value that
  lives only in the store and cannot be recreated at its source, since a store may keep no
  previous version. The other SOPS files need no copy: the age key decrypts them. Working
  copies (the age key on the owner's machine, the Kubernetes Secrets in the cluster, the
  credentials a consumer runs with) are not backups.

## How it works

```mermaid
flowchart LR
  store[("Secret store<br/>(Infisical)")]
  subgraph cluster [Cluster]
    css["ClusterSecretStore<br/>(secret-stores)"]
    eso["External Secrets Operator"]
    es["ExternalSecret<br/>(in Git)"]
    secret["Secret"]
    pod["Pod"]
  end
  creds["Store credentials<br/>(bootstrap secret, SOPS)"] --> css
  es --> eso
  css --> eso
  store --> eso
  eso --> secret --> pod
```

- The **`external-secrets`** Application deploys External Secrets Operator (official chart,
  defaults in [`values/external-secrets/values.yaml`](../values/external-secrets/values.yaml)),
  at sync wave `-10`.
- The **`secret-stores`** Application ([`charts/secret-stores`](../charts/secret-stores/)), at
  wave `-5`, renders the instance's `ClusterSecretStore`s from its values. The factory ships
  none.
- An **`ExternalSecret`** names a store and the secrets to read from it. External Secrets
  creates, and keeps up to date, a Kubernetes Secret of the same name in the same namespace.
  The pods read that Secret as usual.

### Failure mode

If the store is unreachable, the Secrets already in the cluster stay as they are, and running
pods keep working. Only a new or changed secret waits until the store is back. External Secrets
reads the store again every `refreshInterval` (one hour by default): a value changed in the
store reaches the Secret within that delay, or at once when the `ExternalSecret` is changed or
annotated (`kubectl annotate externalsecret <name> force-sync=$(date +%s) --overwrite`). A pod
that reads its Secret only at start must still be restarted.

While a store is not ready, its `ClusterSecretStore` is not Healthy in Argo CD, so the
Applications of the later sync waves wait when the root application syncs.

## Turn it on in an instance

1. In the store, create the projects and the machine identity of the cluster. For Infisical:
   an identity with **universal auth** and read access to the projects the cluster needs; note
   its client ID and client secret.
2. In the infra repository, add the store credentials as a bootstrap secret, SOPS-encrypted:
   the Secret `infisical-credentials` in the namespace `external-secrets`, with the keys
   `clientId` and `clientSecret`. Deploy it with something that does not wait for the root
   application's sync waves, for example an Application of the instance outside the root
   application, with a sync retry (the `external-secrets` Application creates the namespace)
   or creating the namespace itself. Never from an Application of wave `-5` or later: the
   stores need it to become Healthy, and every later wave waits for them.
3. List the stores in `<infra.valuesDir>/secret-stores/values.yaml`
   (see [`charts/secret-stores/values.yaml`](../charts/secret-stores/values.yaml)):

   ```yaml
   stores:
     platform:                       # name used by the ExternalSecrets
       infisical:
         projectSlug: platform-a1b2  # Infisical: project settings
         environmentSlug: prod
       # Optional: only these namespaces may read the store.
       conditions:
         - namespaces: [monitoring]
   ```

   Each store sets `infisical` (merged over the defaults of the chart: Infisical Cloud at
   `https://app.infisical.com`, the credentials Secret above) or `provider`, any
   [External Secrets provider](https://external-secrets.io/latest/provider/infisical/) block,
   used as is. Moving to another store (for example Vault or OpenBao) changes only these
   values and the credentials Secret: the `ExternalSecret` manifests stay the same, as long
   as the secrets keep their names.
4. Add the Helm parameters to the root application patch
   (see [values-contract.md](values-contract.md#root-application-patch)):
   `applications.external-secrets.enabled=true`, `applications.secret-stores.enabled=true` and
   `externalSecrets.enabled=true`.

Limit who can read what: one store per scope (for example the platform, the agents, the
projects), each backed by credentials or `conditions` that give a namespace only the store it
needs. Without `conditions`, any namespace can read a `ClusterSecretStore`, including a
project's.

## Add a secret

1. **Create it in the store**, for example in Infisical's web interface or CLI, in the project
   and environment of the right store. Nothing is committed.
2. **Declare it in an `ExternalSecret`**, in Git, by its name only (see below). Open a pull
   request.
3. **Argo CD syncs** after the merge; External Secrets creates the Secret.

To change a value later, change it in the store only: no commit, no pull request. Restart the
pods that read it at start, after the next refresh.

### For a factory component

A component marked `externalSecrets: true` in [`apps/values.yaml`](../apps/values.yaml) gets,
when the instance sets `externalSecrets.enabled=true`, a second source in its Application:
[`charts/component-secrets`](../charts/component-secrets/), which renders its ExternalSecrets
from `values/<name>/external-secrets.yaml` here, then from
`<infra.valuesDir>/<name>/external-secrets.yaml` in the infra repository. They are created
before the component's own resources (sync wave `-1` inside the Application).

```yaml
# values/<name>/external-secrets.yaml
store: platform           # default store of the entries below
externalSecrets:
  my-component:           # the Secret created, in the component's namespace
    data:                 # key in the Secret: name of the secret in the store
      api-token: MY_COMPONENT_API_TOKEN
    # Optional: rendered only when the cluster serves this API (Argo CD gives Helm the cluster's
    # API versions), for a Secret only an optional part of the component uses.
    requiresApi: example.com/v1/Kind
```

The instance overrides the store or the names in its own file. Without
`externalSecrets.enabled`, nothing changes: the component expects the Secret from the
instance, as before. To keep one component on its SOPS Secret while the others use the store,
set the Helm parameter `applications.<name>.externalSecrets=false` on the root application.

Components that can take their Secret from the store:

| Component | Secret | Keys, and default names in the store `platform` |
| --- | --- | --- |
| `forgejo` (with `applications.forgejo.sso`) | `forgejo-oidc`, from [`charts/sso`](../charts/sso/) | `key`, `secret` and `discoveryURL`, built from `FORGEJO_SSO_CLIENT_ID` and `FORGEJO_SSO_CLIENT_SECRET` ([single sign-on](single-sign-on.md#forgejo)) |
| `grafana-mcp` | `grafana-mcp` | `grafana-token`: `GRAFANA_MCP_GRAFANA_TOKEN`; `server-token`: `GRAFANA_MCP_SERVER_TOKEN` ([monitoring](monitoring.md#turn-it-on-in-an-instance)) |
| `forge-mcp` | `forge-mcp` | `token`: `FORGE_MCP_TOKEN`, issued by `technocomplex forge-accounts` ([MCP servers](mcp-servers.md#forge)) |
| `cluster-issuers` | `cloudflare-dns-api-token` (namespace `cert-manager`) | `api-token`: `CLOUDFLARE_DNS_API_TOKEN` ([certificates](certificates.md#turn-it-on-in-an-instance)) |
| `dev` | `dev-forge` and `dev-console` (namespace `dev`), store `dev` | `token`: `FORGE_DEV_TOKEN`; `team-domain`: `DEV_CONSOLE_CF_ACCESS_TEAM_DOMAIN`; `aud`: `DEV_CONSOLE_CF_ACCESS_AUD` ([Dev](dev.md#secrets)) |
| `traefik-default-certificate` (transitional) | `traefik-default-certificate` (namespace `traefik`) | `tls.crt`: `TRAEFIK_DEFAULT_TLS_CERT`; `tls.key`: `TRAEFIK_DEFAULT_TLS_KEY` ([certificates](certificates.md#fixed-default-certificate-transitional)) |

### For a project

A project generated from the [template](../template/) declares its ExternalSecrets in
`chart/values.yaml`, and reads the Secret through `envFrom`:

```yaml
externalSecrets:
  my-app-secrets:
    store: projects          # a ClusterSecretStore of the instance
    data:
      DATABASE_URL: MY_APP_DATABASE_URL
envFrom:
  - secretRef:
      name: my-app-secrets
```

The chart renders one `ExternalSecret` per entry
([`externalsecrets.yaml`](../template/project/chart/templates/externalsecrets.yaml)). A
project generated before this file can copy it into `chart/templates/`, or get it with
`copier update`.

## Move a Secret from SOPS to the store

1. Create the values in the store, with the names the `ExternalSecret` reads.
2. In one pull request of the infra repository: remove the SOPS-encrypted Secret (and its
   entry in the ksops generator), and turn on the ExternalSecret (for a factory component,
   `externalSecrets.enabled=true`; for a project, its `externalSecrets` values).
3. After the sync, check that the `ExternalSecret` is `Ready` and the Secret has the expected
   keys: `kubectl -n <namespace> get externalsecret <name>`.

External Secrets takes over the existing Secret of the same name. If the Application that
deployed the SOPS Secret prunes it afterwards, External Secrets recreates it at once: running
pods are not affected, and a pod that starts in that short window retries until it is back.
