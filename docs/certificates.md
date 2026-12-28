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

Until then, a transitional measure gives Traefik a [fixed default
certificate](#fixed-default-certificate-transitional), kept in the secret store, for the clients
that pin it.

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
   (SNI). A client that asks no name, or an unknown one, gets Traefik's default certificate:
   self-signed, new at each start, unless the instance sets a [fixed
   one](#fixed-default-certificate-transitional).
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

## Fixed default certificate (transitional)

**Transitional** (**Decided**, owner, 2026-12-28): while Let's Encrypt stays off (the Cloudflare
token it needs gives too much power for a transition period), Traefik serves a **fixed default
certificate**, created once and kept in the secret store, instead of the self-signed one it
generates at each start. A client that reaches the forge on its internal address can only trust it
by pinning its key, and a new certificate at each Traefik restart would break the pin. It goes away
when the clients that pin it are retired ([remove it](#remove-it)).

| Application | Chart | Namespace | Wave | What it runs |
| --- | --- | --- | --- | --- |
| `traefik-default-certificate` | [`charts/traefik-default-certificate`](../charts/traefik-default-certificate/) | `traefik` | 5 | Traefik's TLSStore `default`, whose default certificate is the Secret `traefik-default-certificate`, and the ExternalSecret of that Secret |

- **The certificate**: self-signed, ECDSA P-256, valid 10 years, for the instance's host names and
  addresses. `technocomplex secrets` generates it on request and stores it in the platform store,
  under `TRAEFIK_DEFAULT_TLS_CERT` and `TRAEFIK_DEFAULT_TLS_KEY`, with the owner's own Infisical
  login ([factory command](factory-command.md#technocomplex-secrets)); the key goes from openssl to
  the store through a file on the toolbox's tmpfs, never on a command line. It prints the pin of
  the key, `sha256//<base64>`, the form curl's `--pinnedpubkey` takes; any later run prints it
  again.
- **In the cluster**: External Secrets copies both keys into the Secret
  `traefik-default-certificate` (`tls.crt`, `tls.key`) in Traefik's namespace
  ([`values/traefik-default-certificate/external-secrets.yaml`](../values/traefik-default-certificate/external-secrets.yaml)),
  and the TLSStore `default` names it as Traefik's default certificate. Traefik serves it on every
  route without a certificate of its own, and to a client that asks no name or an unknown one. A
  restart of Traefik reads the same Secret: the pin holds. A route with its own certificate (from
  cert-manager, later) is not changed.
- **Off by default**: without the Application, nothing changes. The Traefik chart's own `tlsStore`
  value must stay empty in the instance: Traefik reads only one TLSStore named `default`.

### Turn it on

1. **Generate and store it**: `technocomplex secrets`, answer `y` to Traefik's fixed default
   certificate, check the names it takes from the instance's values, and type the other names or
   IP addresses its clients use (the node's address, for example). Note the pin it prints.
2. **The platform store**: its `conditions` (instance values of `secret-stores`) must list the
   namespace `traefik`, or the ExternalSecret cannot read it. External Secrets must be on
   (`externalSecrets.enabled=true`); without it, the instance provides the Secret
   `traefik-default-certificate` (keys `tls.crt` and `tls.key`) itself.
3. **Turn it on**: the Helm parameter `applications.traefik-default-certificate.enabled=true` on
   the root application (see [values-contract.md](values-contract.md#root-application-patch)).
4. **Check**: `kubectl -n traefik get externalsecret traefik-default-certificate` is ready, then
   `curl --insecure --pinnedpubkey 'sha256//<pin>' --resolve <host>:<port>:<node address> https://<host>:<port>/`
   answers; it still does after `kubectl -n traefik rollout restart deployment traefik`.
5. **The clients**: each one pins the printed pin, instead of the previous one.

A new certificate (lost key, new names, or near its expiry): `technocomplex secrets --replace
TRAEFIK_TLS`. External Secrets reads it within the hour (or at once, see
[secrets](secrets.md#failure-mode)), Traefik serves it as soon as the Secret changes, and every
client must pin the new pin.

### Remove it

When no client pins it any more: set `applications.traefik-default-certificate.enabled=false`. The
Application has Argo CD's resources finalizer: the TLSStore and the Secret are deleted, and Traefik
goes back to its self-signed default, new at each start. Then delete the two keys
`TRAEFIK_DEFAULT_TLS_CERT` and `TRAEFIK_DEFAULT_TLS_KEY` from the platform store, and, in a pull
request of the factory, this section, the chart, its Application, its values, its step in
`technocomplex secrets` and its tests.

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
- **The fixed default certificate is missing from the store**: the ExternalSecret is not ready, so
  the `traefik-default-certificate` Application is Degraded; Traefik serves its self-signed default
  meanwhile, and a pinned client fails. The later sync waves of the root application (the agents,
  wave 10) wait; it is in wave 5 so that the factory's tools do not. Store it (`technocomplex
  secrets`).
- **The fixed default certificate expires** (10 years): a client that only checks the pin keeps
  working; one that also checks the dates fails. Generate a new one and give the clients its pin.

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
  with the Kyverno CLI, and checks that it refuses a privileged one. For the [fixed default
  certificate](#fixed-default-certificate-transitional): off by default, no Application and no
  TLSStore from Traefik's own chart; on, its Application with its ExternalSecret source, the
  TLSStore `default` in Traefik's namespace reading the Secret that the ExternalSecret creates from
  `TRAEFIK_DEFAULT_TLS_CERT` and `TRAEFIK_DEFAULT_TLS_KEY`.
- [`test/bootstrap/render.sh`](../test/bootstrap/render.sh) renders these Applications with every
  other, and the ExternalSecrets of `cluster-issuers` and `traefik-default-certificate`.
- [`test/technocomplex/secrets.sh`](../test/technocomplex/secrets.sh) tests `technocomplex secrets`
  ([factory command](factory-command.md#test)), with the generation of the fixed default
  certificate: its names, its validity, its pin, and no key printed or on a command line.

```sh
test/certificates/check.sh
```
