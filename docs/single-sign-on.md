# Single sign-on

The owner logs in to the factory's tools, Argo CD, Grafana and Forgejo, through
[Cloudflare Access](https://developers.cloudflare.com/cloudflare-one/applications/configure-apps/saas-apps/generic-oidc-saas/),
used directly as the OIDC provider of each tool, with one Cloudflare Access application of type
SaaS (OIDC) per tool (**Decided**, owner, 2026-12-28; see
[Single sign-on](product-spec.md#single-sign-on) in the product specification). There is no
broker in between, and each tool keeps its local admin login for [break-glass](#break-glass).
Projects and the agents are out of scope: projects handle their own users, the agents use tokens.

| Tool | Where its settings are | Its client | Redirect URL of its Cloudflare application |
| --- | --- | --- | --- |
| Argo CD | The instance's values: `configs.cm.oidc.config` ([example](#argo-cd-and-grafana)) | The instance's Secret `argocd/argocd-sso`, in SOPS until step 5 of the [migration](product-spec.md#migration-to-the-three-layers) | `https://<Argo CD host>/auth/callback` |
| Grafana | The instance's values: `grafana.ini` `auth.generic_oauth` ([example](#argo-cd-and-grafana)) | The instance's Secret `monitoring/grafana-sso`, in SOPS until step 5 | `https://<Grafana host>/login/generic_oauth` |
| Forgejo | ai-factory: [`values/forgejo/sso.yaml`](../values/forgejo/sso.yaml), with `applications.forgejo.sso` ([Forgejo](#forgejo)) | `FORGEJO_SSO_CLIENT_ID` and `FORGEJO_SSO_CLIENT_SECRET` in the store `platform`, through the Secret `forgejo/forgejo-oidc` | `https://<forge host>/user/oauth2/cloudflare-access/callback` |

## Create a Cloudflare Access application

One per tool, in the [Cloudflare One dashboard](https://one.dash.cloudflare.com/): **Access** >
**Applications** > **Add an application** > **SaaS**. Then:

1. **Application**: type the tool's name (`Forgejo`, for example), and choose **OIDC** as the
   authentication protocol.
2. **Redirect URLs**: the tool's, from the table above, with the instance's host name.
3. **Scopes**: `openid`, `email` and `profile`. Leave PKCE off: each tool keeps a client secret.
4. Copy the **Client ID** and the **Client secret** (the secret is shown once). The issuer of the
   application is `https://<team>.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client ID>`,
   where `<team>.cloudflareaccess.com` is the team domain of the Zero Trust organization (shown
   in its settings, and the address of its login page).
5. **Policies**: one Allow policy that includes the owner only (for example, **Emails** with the
   owner's address), then **Save**.

The owner's Cloudflare Access user ID, the `sub` claim that Argo CD and Grafana use for the admin
role, is shown in **My Team** > **Users** > the owner, once they have logged in through Access.

## Forgejo

[`values/forgejo/sso.yaml`](../values/forgejo/sso.yaml) adds an OAuth2 authentication source,
`cloudflare-access`, of type OpenID Connect, with the client and the discovery URL of the
Cloudflare application. Forgejo's API cannot manage authentication sources: the chart's
`configure-gitea` init container adds the source with `forgejo admin auth add-oauth`, or updates
it, at each start of the pod.

- **Switch**: `applications.forgejo.sso: true` on the root application adds
  `values/forgejo/sso.yaml` between the factory's defaults and the instance's values, and the
  Secret `forgejo-oidc` from [`charts/sso`](../charts/sso/), before Forgejo's pod (sync wave
  `-1` inside the Application). It needs `externalSecrets.enabled` and
  `sso.cloudflareAccess.teamDomain`, the instance's team domain (`<team>.cloudflareaccess.com`):
  the app of apps refuses to render without them. Turn it on only once both keys are in the
  store: until External Secrets creates `forgejo-oidc`, the Application stays Degraded and
  Forgejo's pod cannot start, since its init container reads that Secret.
- **Secret**: [`charts/sso`](../charts/sso/) renders one `ExternalSecret` that reads
  `FORGEJO_SSO_CLIENT_ID` and `FORGEJO_SSO_CLIENT_SECRET` from the store and builds, with External
  Secrets' template, the application's discovery URL:
  `https://<team domain>/cdn-cgi/access/sso/oidc/<client ID>/.well-known/openid-configuration`.
- **Accounts**: registration stays off, so a Cloudflare identity creates no account. At its
  first login, Forgejo asks to link it to an existing account, with that account's password (the
  owner's own account, or the local admin's); afterwards the link is the login, with that
  account's rights.
- **Changes**: External Secrets reads the store every hour, and Forgejo applies its source at
  start only. After a new client in the store, read it at once, wait for the Secret, then restart
  Forgejo:
  `kubectl -n forgejo annotate externalsecret forgejo-oidc force-sync="$(date +%s)" --overwrite`,
  then `kubectl -n forgejo rollout restart deployment forgejo`.
- **Lists**: `deployment.env` and `gitea.oauth` of `sso.yaml` are lists, which Helm replaces
  rather than merges: an instance that sets either in its own values must repeat the entries of
  `sso.yaml`.

### Turn it on in an instance

1. [Create the Cloudflare Access application](#create-a-cloudflare-access-application) of Forgejo.
2. Store its client: `technocomplex secrets` asks its client ID and secret, with the steps above
   and Forgejo's redirect URL, and writes `FORGEJO_SSO_CLIENT_ID` and
   `FORGEJO_SSO_CLIENT_SECRET` to the store `platform`.
3. In the instance repository, the root application's parameters
   `sso.cloudflareAccess.teamDomain` and `applications.forgejo.sso=true`. The host name is
   `gitea.config.server.ROOT_URL`, which the instance already sets.
4. Log in through Cloudflare Access and link the identity to the owner's account, then try the
   [break-glass](#break-glass) login once.

### Turn it off

Setting `applications.forgejo.sso` back to `false` removes the Secret and the settings, but
Forgejo keeps the authentication source in its database, with the client it stored, and its
button on the sign-in page. Delete it too, with the local admin: **Site administration** >
**Identity & access** > **Authentication sources** > `cloudflare-access` > **Delete**, or
`kubectl -n forgejo exec deployment/forgejo -c forgejo -- forgejo admin auth list`, then
`forgejo admin auth delete --id <ID>`. To cut a leaked client at once, delete the Cloudflare
Access application first.

## Argo CD and Grafana

Their clients are set in the instance's values, with their client secrets in Secrets the
instance provides, until step 5 of the migration moves them to the store. For example:

```yaml
# <infra.valuesDir>/argocd/values.yaml
configs:
  cm:
    admin.enabled: false              # break-glass: argocd admin dashboard, see below
    oidc.config: |
      name: Cloudflare
      issuer: https://example.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client ID>
      clientID: <client ID>
      clientSecret: $argocd-sso:clientSecret   # Secret labelled app.kubernetes.io/part-of: argocd
      requestedScopes: [openid, profile, email]
  rbac:
    scopes: "[sub]"                   # policies name people by Cloudflare Access user ID
    policy.default: ""
    policy.csv: |
      g, <owner-user-id>, role:admin
```

```yaml
# <infra.valuesDir>/monitoring/values.yaml
grafana:
  envValueFrom:
    GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET:
      secretKeyRef: {name: grafana-sso, key: clientSecret}
  grafana.ini:
    auth: {disable_login_form: true, oauth_auto_login: true}
    auth.generic_oauth:
      enabled: true
      name: Cloudflare
      client_id: <client ID>
      scopes: openid email profile
      auth_url: https://example.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client ID>/authorization
      token_url: https://example.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client ID>/token
      api_url: https://example.cloudflareaccess.com/cdn-cgi/access/sso/oidc/<client ID>/userinfo
      role_attribute_path: "sub == '<owner-user-id>' && 'GrafanaAdmin' || ''"
      role_attribute_strict: true
      allow_assign_grafana_admin: true
```

## Break-glass

When Cloudflare Access, the tunnel or the store is down, each tool still has a way in. Each use
is recorded in an incident issue.

- **Forgejo**: the local admin (`FORGEJO_ADMIN_USERNAME` and `FORGEJO_ADMIN_PASSWORD` in the
  store, with a copy in the owner's password manager) keeps its password login on Forgejo's
  sign-in page, next to the Cloudflare Access button, from the LAN or the VPN.
- **Argo CD**: the local `admin` account is off. The way in is the cluster's kubeconfig, with no
  password: `argocd admin dashboard --namespace argocd`, from the image of `argocd-server`,
  serves the UI on the owner's workstation with the kubeconfig's rights. Turning `admin` on by
  hand does not last: Argo CD manages itself and puts its settings back.
- **Grafana**: it has no local admin account (`disable_initial_admin_creation`: single sign-on
  is its only login), so its break-glass is the data itself: with the kubeconfig,
  `kubectl -n monitoring port-forward svc/vmsingle-monitoring 8428` and
  `kubectl -n monitoring port-forward svc/vlsingle-monitoring 9428` open the built-in UIs of
  VictoriaMetrics (<http://127.0.0.1:8428/vmui>) and VictoriaLogs
  (<http://127.0.0.1:9428/select/vmui>), with every metric and log Grafana shows. Its dashboards
  and data sources come from Git, so a repair of Grafana itself goes through a pull request.
