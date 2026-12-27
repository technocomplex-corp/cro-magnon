# Certificates

Every host name of the factory (the forge, Grafana, Argo CD, ...) gets a publicly trusted
certificate from [Let's Encrypt](https://letsencrypt.org/), issued and renewed by
[cert-manager](https://cert-manager.io/) with the DNS-01 challenge through Cloudflare's API
(**Decided**, owner, 2026-12-28, see [Components](product-spec.md#components)). Any client trusts
it with no private CA: a browser, a Git client, or a tool inside the network that reaches the
ingress controller directly, for example by an `/etc/hosts`-style override of the host name to the
node's address.

| Application | Chart | Namespace | Wave | What it runs |
| --- | --- | --- | --- | --- |
| `cert-manager` | cert-manager's official chart (`https://charts.jetstack.io`), pinned in [`apps/values.yaml`](../apps/values.yaml) | `cert-manager` (`restricted`) | -10 | cert-manager, its webhook and CA injector, with its CRDs |
| `cluster-issuers` | [`charts/cluster-issuers`](../charts/cluster-issuers/) | `cert-manager` | -4 | The ClusterIssuers `letsencrypt-prod` and `letsencrypt-staging`, and the ExternalSecret of their Cloudflare token |

Both are **off by default**: the instance turns them on once the token is in its secret store
([below](#turn-it-on-in-an-instance)).

## How a host gets its certificate

```mermaid
flowchart LR
  ingress["Ingress<br/>annotation + tls host"] --> cm["cert-manager"]
  cm -- "ACME order" --> le["Let's Encrypt"]
  cm -- "TXT _acme-challenge<br/>(API token)" --> cf["Cloudflare DNS"]
  le -- "checks the TXT record" --> cf
  cm --> secret["Secret &lt;host&gt;-tls"]
  secret --> traefik["Traefik<br/>(its one HTTPS port)"]
```

1. The factory's Ingresses carry the annotation `cert-manager.io/cluster-issuer: letsencrypt-prod`
   by default ([`values/forgejo`](../values/forgejo/values.yaml),
   [`values/monitoring`](../values/monitoring/values.yaml) for Grafana,
   [`values/argocd`](../values/argocd/values.yaml)). Without cert-manager, it does nothing.
2. The instance lists the Ingress's host under its `tls` entry, with a Secret name. cert-manager
   then creates a `Certificate` for that host, owned by the Ingress, and writes that Secret: an
   instance that already provides it another way (a wildcard certificate from its store, for
   example) sets the annotation to `null` in its values for that Ingress, or cert-manager and the
   other provider overwrite each other.
3. cert-manager orders it from Let's Encrypt and answers the DNS-01 challenge: a TXT record
   `_acme-challenge.<host>` in the Cloudflare zone, written with the API token, removed afterwards.
   Nothing needs to reach the cluster from the Internet: the host may resolve to a private address,
   or be reached only through a tunnel.
4. The certificate lands in the Secret named by the Ingress. Traefik serves it on its single
   HTTPS port (the node port of the instance, for example), chosen by the name the client asks
   (SNI). A client that asks no name, or an unknown one, gets Traefik's self-signed default.
5. cert-manager renews it 30 days before it expires (Let's Encrypt certificates last 90 days or
   less).

Before cert-manager asks Let's Encrypt to validate, it checks the TXT record itself, through the
public resolvers `1.1.1.1` and `9.9.9.9` only
([`values/cert-manager/values.yaml`](../values/cert-manager/values.yaml)): a resolver of the LAN
that answers the factory's host names with private addresses (split-horizon DNS) cannot hide it.
The cluster needs outbound DNS (port 53) to those resolvers, and HTTPS to Let's Encrypt and
Cloudflare's API.

### The issuers

| ClusterIssuer | Directory | Use |
| --- | --- | --- |
| `letsencrypt-prod` | `https://acme-v02.api.letsencrypt.org/directory` | Trusted certificates: the default of every factory Ingress |
| `letsencrypt-staging` | `https://acme-staging-v02.api.letsencrypt.org/directory` | Untrusted certificates with far higher rate limits: to try a new host or solver first, by setting the Ingress's annotation to it |

Each keeps its ACME account key in the Secret `<issuer>-account-key` (namespace `cert-manager`),
created at the first registration; losing it only means registering again. The e-mail of the
account is optional (`acme.email`): Let's Encrypt sends no expiry notice any more. The instance
can restrict the Cloudflare solver to its zones (`cloudflare.dnsZones`), and an issuer can replace
it with its own `solvers`, used as is ([`values.yaml`](../charts/cluster-issuers/values.yaml)).

### The Cloudflare token

A Cloudflare API token, scoped to the instance's zone only, with two permissions:

- **Zone / DNS / Edit**: to write and remove the challenge's TXT record;
- **Zone / Zone / Read**: cert-manager finds the zone's ID by its name (`GET /zones?name=<zone>`).

It lives in the platform store under `CLOUDFLARE_DNS_API_TOKEN`, and reaches cert-manager's
namespace as the Secret `cloudflare-dns-api-token` (key `api-token`), through the ExternalSecret of
[`values/cluster-issuers/external-secrets.yaml`](../values/cluster-issuers/external-secrets.yaml)
([secrets](secrets.md#for-a-factory-component)). `technocomplex secrets` prints the page and the
permissions, asks for the token, checks it with Cloudflare's API and stores it
([factory command](factory-command.md#technocomplex-secrets)). No copy goes to the password
manager: Cloudflare issues a new one. Anyone who holds it can change the zone's DNS records, so it
is never given more zones or permissions than these.

## Turn it on in an instance

In this order:

1. **The token**: create it at `https://dash.cloudflare.com/profile/api-tokens` (Create Token,
   Custom token) with the two permissions above, Zone Resources *Include / Specific zone / the
   instance's zone*, then store it: `technocomplex secrets` (it prints these steps too).
2. **The platform store**: its `conditions` (instance values of `secret-stores`) must list the
   namespace `cert-manager`, or the ExternalSecret cannot read it.
3. **The instance values** of `cluster-issuers`, in the infra repository's
   `cluster-issuers/values.yaml`: the zone the solver serves, which `technocomplex secrets` also
   reads to name it and check the token (a subdomain of the Cloudflare zone works too: the
   solver then serves only that subdomain):

   ```yaml
   cloudflare:
     dnsZones: [example.com]
   ```

4. **The TLS hosts**: list each factory host under its Ingress's `tls`, in the same infra
   repository:

   ```yaml
   # forgejo/values.yaml
   ingress:
     tls:
       - secretName: forgejo-tls
         hosts: [forge.example.com]
   # monitoring/values.yaml
   grafana:
     ingress:
       tls:
         - secretName: grafana-tls
           hosts: [grafana.example.com]
   # argocd/values.yaml: the host of global.domain, Secret argocd-server-tls
   server:
     ingress:
       tls: true
   ```

5. **Turn it on**, in the same pull request: the Helm parameters
   `applications.cert-manager.enabled=true` and `applications.cluster-issuers.enabled=true` on the
   root application (see [values-contract.md](values-contract.md#root-application-patch)).
6. **Check**: `kubectl get certificate -A` shows each one `Ready` within a few minutes; then
   `curl -v --resolve <host>:<port>:<node address> https://<host>:<port>/` shows the Let's Encrypt
   chain, with no `--insecure`. A certificate stuck not ready: `kubectl describe` its
   `Certificate`, then its `CertificateRequest`, `Order` and `Challenge`.

A tunnel that reaches the ingress controller over HTTPS (for example Cloudflare Tunnel with *No
TLS Verify*) can then verify the origin: set its origin server name to the host.

To turn it off again, set the two parameters to `false`. Neither has Argo CD's resources
finalizer: the CRDs, the issued certificates and their Secrets stay, and Traefik keeps serving the
certificates until they expire ([turn a component off](values-contract.md#turn-a-component-off)).

## Failure modes

- **The token is revoked or wrong**: existing certificates keep working until they expire;
  renewals fail, the `Certificate` turns not ready, and cert-manager retries with a back-off. Store
  a new one with `technocomplex secrets --replace CLOUDFLARE`; External Secrets reads it within
  the hour (or at once, see [secrets](secrets.md#failure-mode)).
- **The store holds no token**: the ExternalSecret is not ready, so the `cluster-issuers`
  Application is Degraded and the later sync waves of the root application wait. Store the token
  first (step 1).
- **Let's Encrypt's rate limits**: at most 5 certificates a week for the same set of names, and 50
  a week per registered domain. Try a new host with `letsencrypt-staging` first.
- **Let's Encrypt or Cloudflare is down**: nothing changes for the certificates already issued;
  renewal starts 30 days before expiry, which leaves time for retries.

## Tests

On pull requests, the `certificates` workflow (nothing runs on a cluster, nothing reaches Let's
Encrypt or Cloudflare):

- [`test/certificates/check.sh`](../test/certificates/check.sh): renders cert-manager with the
  factory's defaults and checks its CRDs and the public resolvers of the DNS-01 self-check;
  renders the ClusterIssuers and checks their directories, their separate account keys, and that
  the Cloudflare solver reads the Secret the ExternalSecret creates from `CLOUDFLARE_DNS_API_TOKEN`;
  checks the optional values (e-mail, zones, an issuer's own solvers); renders the Ingresses of
  Forgejo, Grafana and Argo CD as an instance turns TLS on and checks that each asks a ClusterIssuer
  of the factory for its host; validates everything with kubeconform (strict) and
  [`test/lib/pod_rules.py`](../test/lib/pod_rules.py); applies Pod Security `restricted`
  ([`test/certificates/policies.yaml`](../test/certificates/policies.yaml)) to cert-manager's pods
  with the Kyverno CLI, and checks that it refuses a privileged one.
- [`test/bootstrap/render.sh`](../test/bootstrap/render.sh) renders the two Applications with every
  other, and the ExternalSecret of `cluster-issuers`.
- [`test/technocomplex/secrets.sh`](../test/technocomplex/secrets.sh) tests `technocomplex secrets`
  ([factory command](factory-command.md#test)).

```sh
test/certificates/check.sh
```
