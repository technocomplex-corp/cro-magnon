# The forge

The forge package of the factory: [Forgejo](https://forgejo.org/) in the cluster, its Actions
runner, its image builder, its backup and restore, and the self-hosted Renovate that works on
its repositories, with the accounts and the branch and tag protections of its repositories. It
implements steps 6 and 8 of the
[migration to the three layers](product-spec.md#migration-to-the-three-layers); the decisions
are in the product specification ([Forge](product-spec.md#forge),
[Actions runner](product-spec.md#actions-runner), [Recovery](product-spec.md#recovery),
[Restore test](product-spec.md#restore-test), [Secrets](product-spec.md#secrets)). Its backup is
the factory's, K8up, as for any service ([backup.md](backup.md)): the forge only declares it.

Until `factory.yaml` exists (step 3), the package is deployed by the current app of apps
([apps/](../apps/)): one Application per component, **all off by default**, with their defaults
in [`values/`](../values/) and their secrets from the secret store through External Secrets.
Forgejo keeps its local admin login, for break-glass once single sign-on through Cloudflare
Access is on ([single-sign-on.md](single-sign-on.md#forgejo), off by default).

| Application | Chart | Namespace (Pod Security) | Wave | What it runs |
| --- | --- | --- | --- | --- |
| `forgejo` | Forgejo's official chart (OCI `code.forgejo.org/forgejo-helm/forgejo`), with Forgejo 17 ([upgrade](#upgrade)) | `forgejo` (`restricted`) | 0 | Forgejo, rootless image, SQLite on one volume (`forgejo-data`), the container registry, Actions; a sidecar that registers the runner |
| `buildkit` | [`charts/buildkit`](../charts/buildkit/) | `buildkit` (`baseline`) | 0 | Rootless BuildKit, an optional image builder behind mutual TLS |
| `keda` | KEDA's official chart (`kedacore/keda`) | `keda` (`restricted`) | -10 | KEDA, which starts a runner pod for each waiting CI job ([Actions runner](#actions-runner)) |
| `forgejo-runner` | [`charts/forgejo-runner`](../charts/forgejo-runner/) | `forgejo-runner` (`privileged`) | 5 | The Actions runner, each pod with its own Docker daemon (Docker-in-Docker): warm runners for the checks, a fresh pod per job that reads a secret or publishes |
| `forge-config` | [`charts/forge-config`](../charts/forge-config/) | `forgejo` | 5 | The organization, the accounts and teams, the branch and tag protections of every repository ([accounts and protections](#accounts-and-protections)) |
| `renovate` | Renovate's official chart | `renovate` (`restricted`) | 5 | Self-hosted Renovate as a CronJob ([renovate.md](renovate.md#self-hosted-renovate-on-the-forge)) |

No pod of the forge shares a host namespace or mounts a host path, and only one container is
privileged: the runner's Docker daemon, in the namespace `forgejo-runner`, the only one labelled
`privileged` ([Actions runner](#actions-runner)). Each namespace enforces its Pod Security level
through the label Argo CD sets on it, and the [tests](#tests) check the rendered manifests
against the same levels, the runner's other containers against `restricted`.

## Turn it on in an instance

Step 7 of the migration. In this order:

1. **The nodes** (cluster layer): the runner needs nothing of them but Kubernetes 1.29 or later,
   for its native sidecar ([Docker-in-Docker on Talos](#docker-in-docker-on-talos)); BuildKit,
   while it is on, needs user namespaces and a seccomp profile on every node that may run it
   ([BuildKit on Talos](#buildkit-on-talos)). Check the size of the nodes too: the runners take at
   most their quota (`quota` of `charts/forgejo-runner`: by default 4 CPUs and 6 GiB of requests,
   12 CPUs and 24 GiB of limits, 100 GiB of volumes), that is two warm runners and one fresh pod,
   each asking for about 1 CPU and 1.5 GiB and limited to about 3 CPUs and 6 GiB; each warm runner
   keeps a 40 GiB cache volume, and each pod may fill 40 GiB more of the node's disk with its
   `emptyDir`s; KEDA asks for about 300 MiB; BuildKit asks for 512 MiB and may use 4 GiB.
2. **The off-site bucket**: create a Cloudflare R2 bucket for the forge's backups, and an R2 API
   token with *Object Read & Write* on that bucket only ([backup.md](backup.md#turn-it-on-in-an-instance),
   steps 1 and 2). K8up's restic repository is the bucket's root,
   `s3:https://<account-id>.r2.cloudflarestorage.com/<bucket>`; the first backup creates it.
3. **The secrets**, in the secret store (Infisical, project of the platform), under the keys of
   [Secrets](#secrets). `technocomplex forge init` does this step, waits for the forge and issues
   its tokens ([factory command](factory-command.md#technocomplex-forge-init)); by itself,
   `technocomplex forge-secrets` generates them and writes the missing ones
   with the owner's own Infisical login, asking only for the bucket and its token
   ([factory command](factory-command.md#technocomplex-forge-secrets)). Copy each one marked so in
   the owner's password manager (`technocomplex forge-secrets --show`).
4. **The platform store**: its `conditions` (instance values of `secret-stores`) must list the
   namespaces `forgejo`, `forgejo-runner`, `buildkit` and `renovate`, or their ExternalSecrets
   cannot read it.
5. **The instance values** of `forgejo`, in the infra repository's `forgejo/values.yaml`: the
   domain (`gitea.config.server.DOMAIN`, `ROOT_URL`), the ingress or route of the instance's
   access path, the admin's e-mail (`gitea.admin.email`), the volume size if 10 GiB is not
   enough. Nothing else is required: every other default is generic. In
   `forgejo-runner/values.yaml`: `registry.host`, the forge's domain (the same as `DOMAIN`), whose
   registry serves the tools image ([the tools image](#the-tools-image)); `keda.organization`, the
   organization's name (the same as `forge-config`'s `organization.name`); and `warm.maxRunners`
   with `quota` if two warm runners are not right for the node ([Actions runner](#actions-runner)).
6. **The tools image** (label `host`) comes from the forge's own registry, published by the
   `images` workflow ([the tools image](#the-tools-image)); nothing to do here. Until the forge has
   published it (item 8 below), the checks on `host` and `docker` wait, while the fresh pods, which do not
   need it, already run.
7. **Turn it on**, in one pull request of the infra repository: the Helm parameters
   `applications.forgejo.enabled=true`, `applications.buildkit.enabled=true`,
   `applications.keda.enabled=true` and `applications.forgejo-runner.enabled=true` on the root
   application, and for its [backup](#backup) `applications.forgejo.backup=true` with
   `applications.k8up.enabled=true` (see [values-contract.md](values-contract.md#root-application-patch)).
   `forge-config` and `renovate` wait for step 8 ([turn the accounts on](#turn-the-accounts-on)).
8. **The first tools image**, once the accounts are on ([turn the accounts on](#turn-the-accounts-on))
   and the factory's repository is on the forge ([repositories move](#repositories-move)):
   `technocomplex forge-accounts` creates the publication's Authorized Integration, then start the
   `images` workflow of the factory's repository on `main` (*Actions > images > Run workflow*, as an
   owner). It publishes the tools image, and the warm runners start with it.
9. **Check**: run a backup ([a backup now](#a-backup-now)), then [try the restore once](#try-it-once),
   before any repository moves. `K8upBackupMissing` clears after the first backup. `technocomplex
   forge init` neither needs nor checks the backup (it passes `--without-backup`): the owner adds
   its keys with `technocomplex forge-secrets` and turns `k8up` and `forgejo.backup` on when the
   bucket exists.

To turn a part of the forge off again, set its `enabled` parameter to `false` (`backup` to `false`
for its backup: its Schedule goes, its snapshots stay in the bucket). `forge-config`,
`forgejo-runner`, `buildkit` and `renovate` delete their resources when turned off;
`forgejo` keeps its volume and everything else, and `keda` its CRDs (with them, the runner's
ScaledJob) ([turn a component off](values-contract.md#turn-a-component-off)), and KEDA keeps
running: the runner goes back to its CronJob with `mode: cronJob` ([Actions runner](#actions-runner)).

## Secrets

Every secret of the forge comes from the store through the ExternalSecrets in
`values/<application>/external-secrets.yaml` (store `platform`; an instance changes the store or
a key in its own `<application>/external-secrets.yaml`). The charts read plain Secrets, so an
instance without a store can still provide them itself.

| Store key | Secret (namespace) | Use | Copy in the password manager |
| --- | --- | --- | --- |
| `FORGEJO_ADMIN_USERNAME`, `FORGEJO_ADMIN_PASSWORD` | `forgejo-admin` (`forgejo`) | Forgejo's local admin, kept in sync at each start | Yes |
| `FORGEJO_SECRET_KEY` | `forgejo-secrets` (`forgejo`) | Forgejo's `SECRET_KEY`: decrypts the credentials stored in its database (push mirror tokens, ...). Any random string, for example `openssl rand -hex 32` | Yes |
| `FORGEJO_RUNNER_SECRET` | `forgejo-secrets` (`forgejo`), `forgejo-runner` (`forgejo-runner`) | Shared secret of the runner's registration: exactly 40 hexadecimal characters, `openssl rand -hex 20` | No: a new one registers a new runner |
| `FORGEJO_RUNNER_SCALER_TOKEN` | `forgejo-runner-scaler` (`forgejo-runner`) | The Forgejo token with which KEDA reads the CI queue ([tokens](#tokens)) | No: the forge issues it again |
| `BUILDKIT_CA_CERT`, `BUILDKIT_SERVER_CERT`, `BUILDKIT_SERVER_KEY` | `buildkit-server-tls` (`buildkit`) | Server side of BuildKit's mutual TLS ([certificates](#buildkit-certificates)) | No: new ones can be generated |
| `BUILDKIT_CA_CERT`, `BUILDKIT_CLIENT_CERT`, `BUILDKIT_CLIENT_KEY` | `buildkit-client-tls` (`forgejo-runner`) | Client side, for the runner's jobs | No |
| `FORGE_BACKUP_S3_ENDPOINT`, `FORGE_BACKUP_S3_BUCKET` | `k8up-repo` (`forgejo`) | The forge's R2 bucket: the account's S3 API endpoint and the bucket's name (see step 2 above); K8up's operator reads them | Yes |
| `FORGE_BACKUP_RESTIC_PASSWORD` | `k8up-repo` (`forgejo`) | Encrypts the snapshots: without it, no snapshot can be read | Yes |
| `FORGE_BACKUP_ACCESS_KEY_ID`, `FORGE_BACKUP_SECRET_ACCESS_KEY` | `k8up-repo` (`forgejo`) | The bucket's API token | Yes |
| `RENOVATE_FORGE_TOKEN`, `RENOVATE_GITHUB_COM_TOKEN` | `renovate` (`renovate`) | Renovate's forge token ([tokens](#tokens)); a read-only GitHub token for release notes and the shared preset | No: the forge issues the token again |
| `FORGE_MCP_TOKEN` | `forge-mcp` (`forge-mcp`) | The read-only token of the forge's MCP server ([tokens](#tokens), [MCP servers](mcp-servers.md#forge)) | No: the forge issues it again |
| `FORGE_REGISTRY_PULL_TOKEN`, `FORGE_REGISTRY_HOST` | `forgejo-registry` (`forgejo-runner`), of type `kubernetes.io/dockerconfigjson` | The pull Secret of the tools image: the `registry` account's `read:package` token, and the forge's domain, copied from the runner's `registry.host` ([the tools image](#the-tools-image)) | No: the forge issues it again |
| `FORGE_DEV_TOKEN`, `FORGE_OPS_TOKEN` | None in the cluster while the agents run outside it | The agents' forge tokens ([tokens](#tokens)), each in the store of its agent's scope, which only that agent reads | No: the forge issues them again |
| `FORGE_MIRROR_GITHUB_TOKEN` | None: `technocomplex forge migrate` gives it to each push mirror, which Forgejo keeps encrypted with `FORGEJO_SECRET_KEY` | The GitHub token of the mirrors: Contents and Workflows write on the mirror repositories only ([repositories move](#repositories-move)). GitHub creates it; the owner types it | No: GitHub issues it again |
| `FORGE_GITHUB_READ_TOKEN` | None: read by `technocomplex forge migrate` (Forgejo's migration), later by `forge-rescue` | Read-only GitHub token on the same repositories: Contents, Issues and Pull requests read | No: GitHub issues it again |

Forgejo's chart writes `SECRET_KEY` into `app.ini` on the first start only, and keeps the value
of an existing `app.ini` after that (a restored one included). The value in the store must stay
the one the forge started with: changing it in the store changes nothing in the running forge,
and a restore from a dump brings the dump's own key back.

## Forgejo

- **Database**: SQLite (product-spec: SQLite in v1), in the volume `forgejo-data` with the
  repositories, the LFS objects, the attachments and the registry's packages. The chart keeps the
  claim when the Application is deleted (`helm.sh/resource-policy: keep`).
- **Accounts**: registration is off and signing in is required to see anything. The admin
  account comes from `forgejo-admin`. The organization, the accounts, their teams and the
  protections come from `forge-config` ([accounts and protections](#accounts-and-protections));
  the mirrors come at step 9 ([repositories move](#repositories-move)), Argo CD's token at step 11
  (`technocomplex install`).
- **Forks**: `ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT` is off, so that a fork counts in an account's
  repository limit: the accounts of `forge-config` (limit 0) cannot fork, and so cannot open a
  pull request from a fork.
- **Exposure**: the chart's Services are `ClusterIP`: `forgejo-http` (port 3000) and
  `forgejo-ssh` (port 22, Forgejo's own SSH server on 2222). The instance adds its access path
  for the web, and keeps Git over SSH on the LAN or the VPN.
- **Runner registration**: the sidecar `register-runner` waits until Forgejo answers, then runs
  `forgejo-cli actions register` with the shared secret; registering again with the same secret
  changes nothing, so it runs at every start. A new secret in the store takes effect at the
  next restart of Forgejo's pod.

## Accounts and protections

The forge identities of the product specification ([Forge](product-spec.md#forge)), as code: the
chart [`charts/forge-config`](../charts/forge-config/) renders them from its values into a
ConfigMap, and its CronJob `forge-config` applies them through Forgejo's API every five minutes
with the local admin ([`forge_config.py`](../charts/forge-config/scripts/forge_config.py)). A run
changes only what differs, so the runs after the first change nothing, a new repository gets its
protections within minutes, and a change made by hand (an agent made admin, a protection
loosened or deleted, an agent or anyone else added to the organization's Owners team) is undone.
Nothing is clicked in Forgejo, with one exception: the owner may block an account (*Site
administration > User accounts > Disable sign-in*), for a leaked token or to stop an agent at
once, and a run leaves it blocked.
Every instance gets the same accounts and rights; it sets only the organization's name, the
owners, and the repositories whose checks are required yet.

| Account (team) | Team units | Branches it pushes | Tags | Token scopes ([tokens](#tokens)) |
| --- | --- | --- | --- | --- |
| Owners (`owners`, default: the local admin) | Admin | Every branch; the only ones on the default branch, with `release` | Every tag | Their own |
| `dev` | Code, issues, pull requests, wiki, projects: write; releases, packages, Actions: read | One per type of the commitlint preset (`build/*`, `chore/*`, `ci/*`, `docs/*`, `feat/*`, `fix/*`, `perf/*`, `refactor/*`, `revert/*`, `style/*`, `test/*`), and `tune/*` | None | `write:repository`, `write:issue`, `read:user` |
| `ops` | Code: read; issues: write; no pull request unit | None | None | `read:repository`, `write:issue`, `read:user` |
| `renovate` | Code, issues, pull requests: write; releases, packages, Actions: read | `renovate/*` | None | `write:repository`, `write:issue`, `read:user`, `read:organization` |
| `release` | Code, releases, packages: write; Actions: read | The default branch (the release commit) | `v*` | `write:repository`, `write:package`, `read:user` |
| `argocd` | Code: read, every repository, new ones on creation | None | None | `read:repository`, issued by `technocomplex install` |
| `forge-mcp` | Code, issues, pull requests, releases, wiki, Actions: read, every repository, new ones on creation | None | None | `read:repository`, `read:issue`, `read:user`: the forge's MCP server ([MCP servers](mcp-servers.md#forge)) |
| `registry` | Packages: read, every repository, new ones on creation | None | None | `read:package`: the cluster's pull Secret of the forge's registry ([the tools image](#the-tools-image)) |

The mirror identity has no forge account: it is a GitHub token
(`FORGE_MIRROR_GITHUB_TOKEN`, [secrets](#secrets)). Every account is a restricted, non-admin
account with a repository limit of 0 (forks included), so only the owners create repositories in
the organization, and an agent sees only the repositories of its team. Its password is random and
never stored: it works with its token only. No account may have the name of an owner or of the
local admin: the run would make it a restricted account, so it refuses.

### How the protections work

On every repository of the organization (an archived one is left as it is, its teams included):

- **The default branch**: a plain rule. Pushes by the owners and `release` only; merges by the
  owners only, after one approval by an owner (`requiredApprovals`), which a new push dismisses;
  a rejecting review blocks the merge. The required checks (`requiredChecks.contexts`, glob
  patterns of status contexts, by default `*gitleaks*` and `*commitlint*`) apply on the
  repositories that match `requiredChecks.repositories`.
- **Every other branch, except the agents' prefixes**: pushes by the owners only. Forgejo
  (checked on 15.0) refuses to delete or force-push a protected branch, whoever pushes and
  whatever the rule says, so protecting `renovate/*` would break Renovate, which force-pushes and
  deletes its branches. So the agents' prefixes stay unprotected, and their complement is covered
  by glob rules: one rule per first character of the prefixes, such as
  `{d,d[!o]**,do,do[!c]**,doc,doc[!s]**,docs,docs[!/]**}`, plus one for every other first
  character (`[!bcdfprst]**`). A rule longer than Forgejo's 255 characters is split into one per
  next character (`{r,r[!e]**}`, `{re,re[!fnv]**}`, `{ref,...}`). A change of the prefixes
  creates the new rules before it deletes the old ones. Forgejo applies plain rules before glob
  rules, so the default branch keeps its own rule.
- **Dev's prefixes are the commitlint types** (**Decided**, owner, 2027-01-01, issue #152): the
  types of the commitlint preset ([`presets/commitlint/index.js`](../presets/commitlint/index.js),
  `type-enum`, those of `@commitlint/config-conventional`) and `tune/`, so that Dev can push every
  branch type of [CONTRIBUTING.md](../CONTRIBUTING.md#branch-names) but `renovate/`. A type is added in
  both the preset and `accounts.dev.branchPrefixes`;
  [`forge_config_globs_test.py`](../test/forge/forge_config_globs_test.py) fails while they differ.
- **Tags**: `*` for the owners only, `v*` for the owners and `release` (Forgejo allows a tag when
  any rule that matches it allows the pusher).
- **Teams**: a team that can write gets a repository only after the repository's protections
  exist, so a new repository is never writable by an agent before it is protected. `ops` and
  `argocd` include every repository, new ones on creation.

What the forge does not enforce, and why:

- **One agent's prefixes against another's** (**Decided**, owner, 2026-12-27): Dev may push
  `renovate/*` and Renovate `feat/*`, since both prefixes are unprotected; each agent keeps to its
  own by its instructions. No agent pushes outside the agents' prefixes, to the default branch or
  a tag.
- **Branches of the owners**: a branch outside the agents' prefixes is protected, so even an owner
  cannot delete or force-push it; an owner who needs to uses one of the prefixes. Since Dev's
  prefixes are every commitlint type (2027-01-01), an owner's branch named by the convention
  (`docs/...`, `chore/...`) is one of them: unprotected, so Dev or Renovate could force-push or
  delete it, as they already could `feat/...` and `fix/...`. The agents keep off the owners'
  branches by their instructions, and the default branch stays protected.
- **AGit pull requests**: Forgejo has no setting that refuses a push to `refs/for/...` to an
  account that may read the repository, so Dev keeps off them by its instructions
  ([AGit pull requests](#agit-pull-requests)). A branch name still refused to Dev (`hotfix/...`,
  a type added to the preset before `branchPrefixes`) is renamed to one of its prefixes, never
  pushed with AGit.
- **Commit statuses**: an account that writes code may set a commit status, so Dev could report a
  required check as passed. The owner's approval stays the gate.
- **Workflows**: Dev may change a workflow on its branch, and a pull request's workflow runs with
  the repository's Actions secrets. Secrets that Dev must not read stay out of the repositories'
  Actions secrets (the release job's token is set up at step 9 with this in mind).
- **Ops on a public repository**: Forgejo lets any signed-in account see and comment on a public
  repository's pull requests, whatever its units (product-spec.md#forge); on a private one, the
  missing pull request unit hides them (tested).

#### AGit pull requests

Dev opens its pull requests from a branch it pushed, never with an AGit push
(`git push origin HEAD:refs/for/main/<topic>`). Forgejo (checked on 17.0.5,
`services/actions/trust.go`) treats every AGit pull request as one from a fork: its
`pull_request` runs start only if their poster (or the account that pushed) may write the Actions
unit, or once the owner approves them. `dev` has Actions: read, and *Approve always* approves only
the runs already waiting: Forgejo never trusts a restricted account, which every account here is,
so each later push of an AGit pull request by `dev` waits for the owner's approval again. A pull
request from a branch of the repository itself is not from a fork: its runs start at once. Dev
is not given Actions: write for this (**Decided**, owner, 2027-01-01, issue #152).

For an AGit pull request already open, the owner either approves its runs with *Approve once* at
each push, or has Dev open it again from a branch and closes it; never *Approve always*. It trusts
nothing for `dev`, and a second one on the same repository fails with
`UNIQUE constraint failed: action_user.user_id, action_user.repo_id` (Forgejo inserts the trust row
without checking for an existing one). The row it leaves is harmless. *Revoke* deletes it, but
also cancels every run of `dev` on that repository that has not finished.

### Turn the accounts on

Step 8 of the migration, once the forge runs (step 7):

1. **The instance values** of `forge-config`, in the infra repository's
   `forge-config/values.yaml`: `organization.name`, and `requiredChecks.repositories: []` while no
   repository's CI runs on the forge (each repository is added once its CI runs there).
2. **Turn it on**: the Helm parameter `applications.forge-config.enabled=true` on the root
   application. The first run creates the organization, the accounts and the teams.
3. **The tokens**, with `technocomplex forge-accounts` ([tokens](#tokens)), then `renovate` can be
   turned on.

A run now (what `technocomplex` will do):

```sh
kubectl -n forgejo create job --from=cronjob/forge-config "forge-config-manual-$(date +%s)"
kubectl -n forgejo logs -f -l job-name=<that name>
```

The name must start with `forge-config-` for the alert to count it. `ForgeConfigNotApplied` fires
when no run succeeded for an hour.

### Tokens

The cluster's identity only reads the secret store, so the tokens are issued from the owner's
machine: [`scripts/forge/forge-tokens.py`](../scripts/forge/forge-tokens.py) issues the token
of each role it is given, with the scopes of the table above, through Forgejo's API with the local
admin, and writes each one to a file of a directory the caller gives, never to its output.
`technocomplex forge-accounts` runs it, with Forgejo's API reached through `kubectl port-forward`,
and stores each token in the store with the owner's own login, asking only for the tokens the store
does not have ([factory command](factory-command.md#technocomplex-forge-accounts)). Each account has one token, named `factory`: issuing it again replaces it.

| Role | Store key | Store |
| --- | --- | --- |
| `dev` | `FORGE_DEV_TOKEN` | Dev's scope: Dev reads it, the cluster does not |
| `ops` | `FORGE_OPS_TOKEN` | Ops's scope |
| `renovate` | `RENOVATE_FORGE_TOKEN` | The platform's (`renovate` reads it) |
| `forge-mcp` | `FORGE_MCP_TOKEN` | The platform's (the ExternalSecret `forge-mcp` reads it, [MCP servers](mcp-servers.md#forge)) |
| `release` | None: its publications use an Authorized Integration, not a token ([the tools image](#the-tools-image)) | |
| `argocd` | None: `technocomplex install` issues it and applies it directly (step 11) | |
| `runner-scaler` | `FORGEJO_RUNNER_SCALER_TOKEN` | The platform's (the ExternalSecret `forgejo-runner-scaler` reads it) |
| `registry` | `FORGE_REGISTRY_PULL_TOKEN` | The platform's (the ExternalSecret `forgejo-registry` reads it) |

**The runner scaler's token** is the one token held by an admin account. KEDA reads the
organization's CI queue (`GET /api/v1/orgs/{org}/actions/runners/jobs`), which Forgejo shows only to
an owner of the organization or an admin, and `forge-config` keeps every account out of the
Owners team. So it is a token of the forge's local admin, named `runner-scaler`, with the scope
`read:organization` only: it cannot read code, write anything, or use the admin API (the
[tests](#tests) check it). It lives in the runner's namespace, but only the KEDA operator reads
it (TriggerAuthentication); no runner pod mounts it, so a CI job cannot reach it.
`technocomplex forge init` issues it as soon as Forgejo runs, before it waits for the runner, with
the registry's pull token (`forge-accounts --runner-only`).

### Job logs through the API

Since Forgejo 16 the API serves the log of an Actions job, so an agent reads why a check failed
without anyone pasting it. With the agent's token, against `https://<forge host>/api/v1`:

```sh
api() { curl -fsS -H "Authorization: token $FORGE_TOKEN" "https://forge.example.com/api/v1$1"; }
repo=example-org/example-repo
# 1. The runs of a commit (the head of the pull request), newest first; `status=failure` keeps the
#    failed ones. Also `ref=refs/heads/<branch>`, `event`, `run_number`.
api "/repos/$repo/actions/runs?head_sha=<sha>&status=failure" | jq '.workflow_runs[] | {id, title, status}'
# 2. The jobs of a run, with their steps (`number`, `name`, `status`).
api "/repos/$repo/actions/runs/<run id>/jobs" | jq '.[] | {id, name, status, steps}'
# 3. The log of a job, plain text (the latest attempt; `attempt=N` for an earlier one).
api "/repos/$repo/actions/jobs/<job id>/logs"
#    Narrowed: one step, a substring (`qi=true`: case-insensitive), or one JSON object per line.
api "/repos/$repo/actions/jobs/<job id>/logs?step=3"
api "/repos/$repo/actions/jobs/<job id>/logs?q=error&qi=true"
api "/repos/$repo/actions/jobs/<job id>/logs?format=ndjson"
```

`GET /repos/{owner}/{repo}/actions/jobs/{job_id}` gives one job and its steps, and
`GET /repos/{owner}/{repo}/actions/runs/{run_id}/logs` a zip of every job's log. A plain log
supports `Range:` (the end of a long log); `q` and `format=ndjson` do not.

**What the account needs**: a token with `read:repository` (`write:repository` includes it) and
read access to the repository's **Actions** unit through its team. Dev, Renovate and `release`
have both (table above); **Ops has no Actions unit, so it cannot read logs**, nor list runs, on a
private repository: giving it the unit is a change of its rights in `forge-config`, for the owner
to decide. Rerunning a job (`POST .../actions/jobs/{job_id}/rerun`) needs write access to the
Actions unit, which no agent has.

## Repositories move

Step 9 of the migration, once the accounts and their tokens exist (step 8):
`technocomplex forge migrate --all` moves the instance's repositories from GitHub to the forge, one
at a time, and makes each GitHub repository the mirror of its forge copy
([factory command](factory-command.md#technocomplex-forge-migrate)). The instance lists them, in
the order they move, in its `values/forge-config/mirrors.yaml` (`factory.yaml` from step 3):

```yaml
github:
  owner: example-org          # the GitHub organization (or user) of the mirrors
  rulesetsOnPrivate: false    # true when its plan enforces rulesets on private repositories
repositories:                 # in order: the projects first, the instance repository last
  - project-a
  - ai-factory
  - instance
```

For each repository, the command (a repository that fails its import, rulesets or mirror is
reported, and the run goes on with the next ones, which do not depend on it; a failure of its
protections, which the accounts' CronJob applies to every repository, stops the run):

1. **Imports it** with Forgejo's migration from GitHub ([`scripts/forge/forge-migrate.py`](../scripts/forge/forge-migrate.py)):
   code, issues, pull requests with their comments and reviews, labels, milestones and releases, into
   the forge's organization, as a private repository (the forge is not public, whatever the
   mirror's visibility). It reads GitHub with the read-only token. A repository already on the forge
   is left untouched; `--resync` imports it again only when the forge copy has nothing of its own (no
   branch head that GitHub lacks, no issue or pull request changed since the import), else keeps it.

   **Before Forgejo 16, the import failed when GitHub listed a multiple of 45 issues and pull requests**
   (both count, open or closed): its GitHub migration reads them 45 at a time, reads the first page
   again after a full last one, and fails on a duplicate issue number (`UNIQUE constraint failed:
   issue.repo_id, issue.index`); Forgejo 16 fixes it
   ([forgejo#13331](https://codeberg.org/forgejo/forgejo/pulls/13331)). On a forge older than 16
   (it reads the version), the command sees it first
   and changes nothing on the forge, not even with `--resync`: open one more issue on GitHub
   (closed at once if it is not needed), then run again.
2. **Replaces its GitHub rulesets**, before any push mirror exists, on a public mirror (on every
   mirror with `rulesetsOnPrivate`): two rulesets, branches and tags, that forbid creating,
   updating, deleting and force-pushing any ref except to the organization's admins, the owner
   whose fine-grained token is the mirror identity. The rulesets of before the forge are deleted:
   their required checks (`gitleaks`, `commitlint`), which only the forge runs from then on, would
   refuse every push of the mirror to the default branch, and the agents' branch rules would let
   others push. Writing them needs a GitHub token with Administration write, which the command asks
   for before the first repository, for this run only and never stored; without it, such a
   repository fails after its import, before its mirror (`--resync` with the token then completes it). GitHub Free has no rulesets on
   private repositories: there the mirror token is the only write access, and the agents' GitHub
   Apps go at step 14.
3. **Sets up its push mirror** to GitHub, with the mirrors' token, on every push and every hour:
   every branch and tag, whether the GitHub repository is public or private (owner, 2026-12-28: a
   public repository is simply public, as it was on GitHub; no branch filter). A repository moved
   by an earlier version, whose mirror has a branch filter, is reported with the next action
   `--resync`, which replaces its mirror.

   A push mirror force-updates GitHub's refs, so it is set up only when GitHub has nothing the forge
   lacks (a branch or a commit pushed to GitHub after the import): the command stops and says which.
4. **Applies its protections now**: it runs the accounts' CronJob (`forge-config`), which protects
   every repository of the organization, and checks that the default branch is protected.

**Until then, ai-factory keeps its `gitleaks` and `commitlint` workflows on GitHub**
(`.github/workflows/secret-scan.yaml` and `pr-title.yaml`): its GitHub ruleset requires both checks
on every pull request, with no bypass, so they run there until the command replaces that ruleset;
they go afterwards.

It ends with a summary (import, mirror, protections, ruleset, CI of each repository) and the next
actions.

**CI on the forge**: each repository's workflows move to `.forgejo/workflows/` in a pull request
of their own, merged on the forge once the repository is there; Forgejo then ignores
`.github/workflows/`, and GitHub, which reads only `.github/workflows/`, runs nothing on the
mirrors but what stays there (the installer test of `ai-factory` on macOS). Once a repository's
checks are green on the forge, the instance adds it to `requiredChecks.repositories`
(`values/forge-config/values.yaml`). Two limits of Forgejo (15, still in 17) shape these workflows: a reusable
workflow of another repository is found only when that repository is public, and an Actions secret
reaches every workflow run of a branch of the same repository.

**The agents switch at once** (step 10): a push to a private GitHub mirror is overwritten by the
next mirror sync, and the rulesets refuse it on a public one.

**External pull requests** on a public GitHub mirror (product-spec.md#public-publication-and-backup):
the owner reviews it on GitHub, then brings its commits to a branch of the forge, keeping the
author, and opens the pull request there; the GitHub pull request is closed with a link to it:

```sh
git fetch https://github.com/example-org/ai-factory.git pull/<n>/head:fix/<issue>-<topic>
git push forge fix/<issue>-<topic>   # `forge`: the remote of the forge's copy
```

## Actions runner

Docker-in-Docker, decided by the owner on 2026-12-28 ("simple, a bit less secure, we are not a
bank"; [product spec](product-spec.md#actions-runner)), in place of host mode with rootless
BuildKit. Each runner pod has its own Docker daemon, a privileged Docker-in-Docker sidecar
(`docker:<version>-dind`). The checks run on **warm runners**, which keep their Docker images
between jobs; a job that reads a secret or publishes runs in a **fresh pod**, with label `fresh`
(owner, 2026-12-28, after the measurements of issue #100). The labels:

| Label | Where the steps run | Docker |
| --- | --- | --- |
| `docker` (the default for workflows) | In a container of the pod's daemon: `data.forgejo.org/oci/node:24-trixie` (Debian with node, git, curl; root, no `sudo`, none of the tools GitHub preinstalls), or the job's `container:` image | `container:`, `services:`, Docker actions; the daemon's socket is mounted at `/var/run/docker.sock`, so `docker build`, `docker run` and `docker compose` work with a client in the image |
| `host` | Directly in the runner's container, from the pinned tools image | The same daemon, through `DOCKER_HOST` |
| `fresh` | As `docker`, in a fresh pod: for a job that reads a secret or publishes (a release, a push) | As `docker`, an empty daemon |

```yaml
jobs:
  test:
    runs-on: docker
    container: { image: python:3.14 }  # optional
    services:
      db: { image: postgres:18, env: { POSTGRES_PASSWORD: test } }
    steps:
      - uses: actions/checkout@v5
      - run: ./test.sh  # reaches the database as `db:5432`
```

The tools image [`images/forge-runner`](../images/forge-runner/Dockerfile) (node 26, helm,
gitleaks, lychee, commitlint and semantic-release at the versions of the factory's presets, the
`docker` client with buildx, yq, kubeconform, crane, shellcheck, git, jq, python3) is the
runner's container, where `host` jobs run; a job that wants those tools without installing them
says `runs-on: host`. A job container reaches the daemon's socket when it runs as root or with
UID or GID 1000, the group the socket belongs to. Job containers are not privileged
(`container.privileged: false`), and a workflow cannot bind-mount paths of the daemon's container
(`valid_volumes` is empty). A `docker` job installs what its image lacks with the image's package
manager, as root, without `sudo`: the factory's checks call `scripts/ci/runner-tools.sh`, which
first points apt at the Debian mirrors over https (the image has ca-certificates), so that a
network that drops port 80 to the mirror does not break them.

**Mounting the workspace in a nested container** (`docker run -v "$PWD:/w"`): the daemon resolves
the path on its own filesystem, not in the job's container.

- On `host`, it works as is: the runner's HOME (the work directories) and `/tmp` are mounted in
  the daemon's container at the same paths.
- On `docker`, the workspace is a volume of the job's container (Forgejo's runner 12 has no
  `bind_workdir` setting), so a nested container takes it with `--volumes-from`:
  `docker run --volumes-from "$HOSTNAME" -w "$PWD" image ...` (the job container's hostname is its
  ID unless its `options` set another).

**Two tiers.** With KEDA (`mode: keda`, the default once the `keda` Application is on):

- **Warm runners**, for `docker` and `host`: a StatefulSet of runner pods (`forgejo-runner
  daemon`, one job at a time each) that KEDA scales with the queue. A `ScaledObject` asks Forgejo
  every 10 seconds for the organization's jobs whose `runs-on` labels are all `docker` or `host`,
  waiting or running, and wants one runner per job, up to `warm.maxRunners` (2); after
  `warm.idleMinutes` (15) without a job it stops one runner, and the last one, so an idle forge
  runs none. A runner that stops (scaled down, or a chart change) takes no new job and finishes its
  running one first (`shutdown_timeout` and the pod's grace period, `warm.stopTimeoutSeconds`, at
  least `jobTimeout`). Each warm runner keeps its Docker daemon's data (`/var/lib/docker`: images,
  build cache) on a volume of its own (`warm.cache.size`, 40 GiB), kept while the runner is scaled
  down and deleted with the StatefulSet, so the next job, even after a quiet night, finds the label
  image and the images it built; its HOME (the cloned actions, npm's cache) and `/tmp` are
  `emptyDir`s kept for the life of the pod. Each job still gets a new job container, network and
  volumes, removed after it. The commitlint jobs (`pr-title`, `project-checks`) run on `host` and
  install nothing when they can: [`scripts/ci/npm-ci-cached.sh`](../scripts/ci/npm-ci-cached.sh)
  links the tools image's copy of the preset when its lock file is the one under test, or the copy
  an earlier job of the same runner installed in its HOME, read-only and under the SHA-256 of its
  `package.json` and lock file (the last three are kept). Like the cloned actions and the daemon's
  images, a job of the same runner could change that copy on purpose: the accepted risk of the
  warm runners ([product spec](product-spec.md#actions-runner)).
- **Fresh pods**, for `fresh`: a `ScaledJob` starts one pod per waiting `fresh` job, up to
  `fresh.maxJobs` (1); the pod runs `forgejo-runner one-job --wait`, takes that job and exits with
  its daemon, whose data and the runner's writable paths are `emptyDir`s: nothing a previous job
  wrote, pulled or built reaches it. A change of the chart never cuts its job short (rollout
  `gradual`). A job cancelled before a pod took it leaves that pod waiting: it takes the next
  `fresh` job, and counts in the cap meanwhile.

| `mode` | Warm runners | Fresh pods | Needs |
| --- | --- | --- | --- |
| `keda` | StatefulSet and `ScaledObject`, 0 to `warm.maxRunners` (2) | `ScaledJob`, up to `fresh.maxJobs` (1) | The `keda` Application, `keda.organization`, the scaler's token ([tokens](#tokens)) |
| `cronJob` (fallback) | None | A CronJob, a pod every minute unless one runs (`concurrencyPolicy: Forbid`), for every label: one job at a time | Nothing more |
| `auto` (default) | `keda` once the cluster serves KEDA's API, `cronJob` before | | |

So turning the `keda` Application on switches the runner (Argo CD gives Helm the cluster's API
versions). Turning it off does not switch it back: KEDA keeps running, unmanaged, with its CRDs
(no `pruneOnDisable`); the way back is `mode: cronJob`. The ExternalSecret of the scaler's token, too,
exists only once the cluster serves KEDA's API (`requiresApi` of
[`component-secrets`](../charts/component-secrets/values.yaml)). The switch deletes the CronJob,
and with it a job it may be running: switch while CI is idle. In order:

1. the scaler's token in the store, while the runner still runs its CronJob:
   `technocomplex forge-accounts --runner-only` (`technocomplex forge init` issues it too);
2. `keda.organization` in the instance's `forgejo-runner/values.yaml`;
3. `applications.keda.enabled=true`.

To stay on the CronJob, or go back to it, with KEDA in the cluster, the instance sets
`mode: cronJob` in its
`forgejo-runner/values.yaml` (and `forgejo-runner-scaler: null` in its
`forgejo-runner/external-secrets.yaml`). Going back deletes the warm runners and their volumes.

**Two registrations, one secret.** Forgejo keeps the labels a runner declares last, so the warm
runners and the fresh pods register as two runners: `forge-runner` (`docker`, `host`; the
CronJob too, with `fresh` added) and `forge-runner-fresh` (`fresh`, values `fresh.name`). Forgejo
registers both (the `register-runner` sidecar of Forgejo's pod), each with a secret derived from
the shared one by a one-way hash (`printf 'main:%s' "$shared" | sha1sum | cut -c1-40`, and `fresh:`
for the other, the same commands on both sides, checked by the [tests](#tests)), so no other secret
is needed. Each pod's init container, the only one that mounts the shared secret, writes its
runner's registration file: a job can read that file, but neither the shared secret nor so the
other runner's registration, so a check on a warm runner cannot pose as the fresh runner and take
a `fresh` job (short of taking root on the node through the privileged daemon, the risk accepted
below). All the pods of one registration share it: Forgejo 15 assigns each waiting job to one
fetch only, whatever the number of processes with the same registration (a limit applies to
*ephemeral* runners only), so the pods never take the same job. Forgejo's ephemeral registration
(one runner per pod, deleted after its job) is not used: each pod would have to register itself
with a token that may register runners, which a job of that pod could read.

**The runners' share of the node**: a `ResourceQuota` on the namespace bounds every runner pod at
once (values `quota`: by default 4 CPUs and 6 GiB of requests, 12 CPUs and 24 GiB of limits,
100 GiB of volumes, 4 volume claims), and every container declares its requests and limits:

| Container | Requests | Limits |
| --- | --- | --- |
| `runner` (and the steps of `host` jobs) | 250m, 512 MiB | 1 CPU, 2 GiB |
| `dind` (and the job containers of `docker` and `fresh` jobs) | 750m, 1 GiB | 2 CPUs, 4 GiB |
| `install-runner`, `janitor` | 10m, 32 MiB | 100m, 128 MiB |

A pod beyond the quota is not created (KEDA and the StatefulSet try again), and the tests check
that the default quota fits `warm.maxRunners` warm runners and `fresh.maxJobs` fresh pods at once.
When the node grows, raise `warm.maxRunners`, the containers' resources and `quota` together in
the instance's `forgejo-runner/values.yaml`; read what the node has free with
`kubectl describe node` (*Allocated resources*). On one node, beyond its CPUs, more runners only
share them.

**What the warm runners keep, and its bound**: a provisioner such as local-path does not enforce a
volume's size, so a janitor beside each warm runner
([`files/janitor.sh`](../charts/forgejo-runner/files/janitor.sh), every
`warm.cache.janitorIntervalMinutes`) removes the containers and networks a job left behind and the
files of `/tmp` once older than `warm.stopTimeoutSeconds` (no job can still use them), and, once
the daemon holds more than `warm.cache.pruneAboveGB` (30), the images, volumes and build cache no
container uses, while no container runs. When the runner starts, it removes every container,
network and unused volume a previous runner process left. Its HOME and `/tmp` (`workSizeLimit`,
20 GiB each) are not pruned beyond that: they start empty with each pod, and a warm runner lives
from a burst of jobs to `warm.idleMinutes` after it; a pod that filled one would be evicted, and
its job fail. Costs and limits:

- the first job after a runner starts pulls its images (about a minute and a half for the 442 MB
  label image, issue #100), and a job that only a pruned or new runner takes does too;
- a job that runs no container may be pulling an image when the janitor prunes: it pulls it again,
  or fails in the rare case where the image goes between its pull and its container;
- a pod starts for each `fresh` job (about the poll interval plus the pod's start; up to a minute in
  `cronJob` mode, between the jobs of a workflow too), and pulls its images again; the default
  image comes from Forgejo's registry `data.forgejo.org`, not Docker Hub and its rate limit, and an
  instance may give the daemon a registry mirror (`dind.extraArgs`, such as
  `--registry-mirror=https://mirror.example.com`);
- a job runs at most three hours (`jobTimeout`); a fresh pod may wait for a job as long as needed
  (no `activeDeadlineSeconds` by default, so a job picked up late is never cut short);
- KEDA counts the organization's jobs for these labels whoever runs them: another runner of the
  same organization with the same labels would make it start pods for jobs that runner takes.

The Docker daemon is a native sidecar (an init container with `restartPolicy: Always`): it starts
first, and stops after the runner. The runner waits up to two minutes for `docker version` to
answer; a daemon that never does fails the runner (a fresh pod is replaced, KEDA at its next poll,
the CronJob a minute later; a warm runner's container restarts). The daemon's networks take the
pod's MTU (`--mtu` and the default MTU of new networks), since a cluster's overlay is often below
1500.

**Security, as accepted by the owner**: the Docker daemon is privileged, so a job, which reaches
its socket, can take root on the node. The limits are those of the decision: the namespace
`forgejo-runner` alone is labelled Pod Security `privileged`; the daemon is its only privileged
container, held so by the [tests](#tests), which hold every other container there to
`restricted`; it listens only on a Unix socket in a volume shared with the runner (no TCP port,
nothing reachable from the network); and the runner only takes jobs of the forge's own
repositories, whose code comes from the owner and the agents (external pull requests are brought
over by the owner after review). A pull request of an agent runs its workflows before the owner
reviews it, so a workflow changed by an agent, for example after a planted instruction in an
issue, runs with that access; the agents' instructions and the owner's review are the limits
there.

The runner binary comes from its official image, copied into the pod by an init container, which
also writes the runner's registration file from the shared secret; the tools image does not pin
the runner. A job can read that registration (the pod has nothing else to protect it from its own
steps): the same trust as above.

### Docker-in-Docker on Talos

From Talos's defaults, as of 2026-12-27 (not yet checked on the owner's cluster): the nodes
need nothing. Talos enforces Pod Security through the API server's admission, with `baseline` as the
cluster default and namespace labels taking precedence, so a namespace labelled `privileged`
admits privileged pods. The rootful daemon needs no user namespace (unlike rootless BuildKit),
its kernel needs (overlayfs, bridge, netfilter, IP forwarding) are those of Kubernetes itself,
and its `/var/lib/docker` is on the node's `/var` (a warm runner's volume, with a provisioner
such as local-path, or a fresh pod's `emptyDir`), on which `overlay2` works. Native
sidecars need Kubernetes 1.29 or later. To check when the forge is turned on: that the daemon
starts (its log names the storage driver and the iptables backend; the image picks `nft` or
`legacy` by what works) and that a job's `services:` are reachable.

## Image builds

The jobs build images with the pod's Docker daemon by default (`docker build`, `docker buildx
build`, `docker login`, `docker push`), on either label. BuildKit stays available, but no longer
required: an instance that keeps the `buildkit` Application on lets jobs build there, with the
buildx `remote` driver, without the daemon:

```yaml
- run: forge-buildx  # creates and selects the builder `forge` from the pod's client certificate
- run: printf '%s' "$REGISTRY_TOKEN" | forge-registry-login forge.example.com dev
- run: |
    docker buildx build --push \
      --tag forge.example.com/org/app:1.0.0 \
      --cache-from type=registry,ref=forge.example.com/org/app:buildcache \
      --cache-to type=registry,ref=forge.example.com/org/app:buildcache,mode=max .
```

- **Mutual TLS**: BuildKit accepts only clients with a certificate signed by the forge's
  BuildKit CA; only the runner's namespace receives one. A NetworkPolicy also limits who may
  connect, where the cluster's network plugin enforces it.
- **Cache per repository**, in the registry, next to the image (`--cache-to type=registry`); the
  service's own cache is an `emptyDir`, lost when its pod restarts.
- **Registry login without a daemon**: `forge-registry-login` writes the credentials file that
  buildx and crane read (`docker login` works too now that the pod has a daemon).
- **Architecture**: builds are for the node's architecture (the tools image is `linux/amd64`). A
  multi-architecture build needs QEMU from the node OS or a second BuildKit service
  (product-spec, to decide when a project needs it).

### BuildKit certificates

[`scripts/forge/buildkit-certs.sh`](../scripts/forge/buildkit-certs.sh) generates a CA, the
server certificate (for `buildkit.buildkit.svc`) and the runner's client certificate, valid five
years. `technocomplex forge-secrets` runs it and puts the five files in the store under their keys;
`ca-key.pem` is not kept, since it only signs new certificates. To renew: generate the five again
(`technocomplex forge-secrets --replace BUILDKIT`), then restart BuildKit's pod.

### BuildKit on Talos

Only while the optional `buildkit` Application is on. Checked on 2026-12-26 against the sources
(not yet on the owner's cluster):

- **User namespaces are off on Talos by default.** Talos's kernel hardening sets
  `user.max_user_namespaces` to `0` (`pkg/kernel/kspp/kspp.go` in siderolabs/talos); its own
  user namespace test patch sets it to `11255`. rootlesskit, which rootless BuildKit runs under,
  creates a user namespace, so the cluster layer must set the sysctl, for example with a Talos
  `SysctlConfig` document (`user.max_user_namespaces: "11255"`).
- **The runtime's default seccomp profile forbids rootless BuildKit.** containerd's default
  profile allows `unshare`, `mount`, `umount2`, `setns` and `clone` with namespace flags only to
  a container that has `CAP_SYS_ADMIN` (`contrib/seccomp/seccomp_default.go` in
  containerd/containerd). BuildKit's rootless examples run with `Unconfined` seccomp and
  AppArmor, which Pod Security `baseline` forbids. `--oci-worker-no-process-sandbox` alone is
  not enough: it removes the PID namespace and `/proc` mount of the build steps, but rootlesskit
  still needs those calls. Adding `CAP_SYS_ADMIN`, even in a pod with `hostUsers: false`, breaks
  `baseline` too, and BuildKit's user namespace example runs `privileged: true`.
- **What keeps the pod unprivileged and `baseline`**: a `Localhost` seccomp profile, which
  `baseline` allows. The node provides it: Talos writes each `SeccompProfileConfig` document to
  `/var/lib/kubelet/seccomp/profiles/<name>`. The factory ships the profile,
  [`charts/buildkit/seccomp/buildkit-rootless.json`](../charts/buildkit/seccomp/buildkit-rootless.json):
  every call allowed except a deny list (kernel modules, kexec, BPF, perf, keyrings, `ptrace`,
  `process_vm_*`, io_uring, clock and swap changes, ...), weaker than the runtime's default and
  stronger than `Unconfined`. The cluster layer adds it as:

  ```yaml
  apiVersion: v1alpha1
  kind: SeccompProfileConfig
  name: buildkit-rootless.json
  profile:  # the content of charts/buildkit/seccomp/buildkit-rootless.json, as YAML
    defaultAction: SCMP_ACT_ALLOW
    ...
  ```

  Without the file on the node, BuildKit's pod does not start (the container runtime reports the
  missing profile); nothing else is affected.
- **`--oci-worker-no-process-sandbox`** stays on: Kubernetes cannot give an unprivileged pod an
  unmasked `/proc` (`procMount: Unmasked` needs `hostUsers: false`, and `baseline` refuses it).
  Its cost, from BuildKit's documentation: a build step can signal (and, under a profile that
  allows it, `ptrace`, which this one does not) the other processes of BuildKit's container, and
  BuildKit cannot kill a step's processes that outlive it. The container holds no secret but its
  TLS key, and only the forge's own repositories build there.
- **To check when the forge is turned on** (step 7): that the pod starts with the profile and
  passes its readiness probe; that rootlesskit's `newuidmap` works with the default capabilities
  (the chart keeps them and allows privilege escalation, as BuildKit's example does; `baseline`
  allows both); and whether the node's AppArmor or SELinux mode blocks rootlesskit (Talos's
  kernel has both; the CI test runs BuildKit with AppArmor unconfined, see [Tests](#tests)). If
  one of them fails, the fallback is the namespace `buildkit` at Pod Security `privileged` with
  `Unconfined` seccomp, still without a privileged pod, which needs the owner's decision.

## The tools image

The runner's tools image ([`images/forge-runner`](../images/forge-runner/), label `host`) lives in
the forge's own container registry, `<forge domain>/<organization>/forge-runner:<VERSION>`, the
default of `charts/forgejo-runner` (`registry.host` and `keda.organization`; an instance may set
its own `toolsImage.repository`). Nobody pushes it by hand, and no workflow holds a token.

**Publication.** The [`images`](../.forgejo/workflows/images.yaml) workflow runs on a push to
`main` that touches `images/`, when an owner starts it (`workflow_dispatch`, on `main`), and on a
release tag `v*`. On a `fresh` pod, on `main` it builds each directory of `images/` that has a
`VERSION` at that `VERSION`, and on a release tag `v<version>` each one without (Dev's images,
[dev.md](dev.md#images)) at `<version>`; it runs the directory's `smoke-test.sh` if any, and pushes
([`scripts/ci/publish-image.sh`](../scripts/ci/publish-image.sh)), unless the registry already has
that tag: a published tag is never rebuilt. The forge's pull request checks (`forge`
workflow) refuse a change of the directory without a new `VERSION`.

**Through Forgejo's Service, not its public address** (#141). The job reaches Forgejo the way the
runner does, at `forgejo.url` (`http://forgejo-http.forgejo.svc:3000`): the public address may be
behind a login page (Cloudflare Access answers a job with a redirect to its login), and a proxy
such as Cloudflare's caps uploads below an image layer. So the job asks for its ID token on the
Service (the runner names it on the public address, Forgejo's `ROOT_URL`), gets the registry's
token from the Service's `/v2/token`, and hands it to Docker as a ready token (Forgejo's challenge
would send Docker to the public address for it); it pushes to the registry at the Service's host,
in clear HTTP inside the cluster, which the runner's Docker daemon allows for that host and the
loopback only (`--insecure-registry`, from `forgejo.url`). The loopback is Docker's default, which
Docker 29 drops once any insecure registry is set, so the runner sets `127.0.0.0/8` and `::1/128`
too, for the jobs whose tests push to a registry on `127.0.0.1`. The package is the organization's whatever the host:
the cluster pulls it as `<forge domain>/<organization>/<name>`.

**Its login: an Authorized Integration, no secret** (Forgejo 16 and later). The job asks Forgejo
for its OpenID Connect token (`enable-openid-connect`), and exchanges it for a registry token at
Forgejo's `/v2/token` (the Basic password), which Docker then uses to push. The
forge accepts that token for the integration of the `release` account only when its claims match
the integration's rules, all of them:

| Claim | Rule |
| --- | --- |
| `repository` | `<organization>/<factory repository>` |
| `workflow_ref` | `<organization>/<factory repository>/.forgejo/workflows/images.yaml@refs/heads/main`, or `@refs/tags/v*` |
| `ref` | `refs/heads/main` or `refs/tags/v*` |
| `event_name` | `push` or `workflow_dispatch` |

It grants `write:package` only, on the packages the `release` account may write (its access is
not limited to one repository: Forgejo refuses a repository-specific integration with a package
scope, #139). Its arguments are defined once, in
[`scripts/forge/publish-integration-args.sh`](../scripts/forge/publish-integration-args.sh), which the
permission tests run against a throwaway Forgejo ([tests](#tests)). Every job of every branch can ask for a token, but a token of
another branch, workflow, repository or pull request matches no rule and the registry refuses it;
only the owners push `main` and the tags `v*` (with `release`), so only a merged workflow
publishes. A change of `images.yaml` by Dev runs on its branch, where its token is refused.

`technocomplex forge-accounts` creates the integration once the accounts exist and the factory's
repository is on the forge, with `forgejo admin user create-authorized-integration` in Forgejo's
pod, and stores its audience (which integration the token is for; not a secret) in the
repository's Actions variable `FORGE_PUBLISH_AUDIENCE`, which the workflow reads. It creates it
only when that variable is missing; `--replace publish` creates a new one (after renaming the
workflow, for example; the previous integration stays in the `release` account's settings until
the forge's admin deletes it). Without the variable, the workflow fails and says so.

**Pull.** The organization is private and the forge requires a login to read anything, so the
cluster pulls with a Secret: `forgejo-registry`, of type `kubernetes.io/dockerconfigjson`, built by
External Secrets from `FORGE_REGISTRY_PULL_TOKEN` (the `read:package` token of the account
`registry`, whose team reads the organization's packages and nothing else) and
`FORGE_REGISTRY_HOST` (the runner's `registry.host`), both written by `technocomplex
forge-accounts`; every runner pod names it (`registry.pullSecretName`, empty for a registry that
needs no login). `forge init` writes them as soon as Forgejo runs (`forge-accounts
--runner-only`), creating the account `registry` first when the accounts are not on yet;
`forge-config` gives it its team later. The nodes pull from the forge's domain over https: they
must resolve it and trust its certificate (the forge's access path, with the factory's
certificates, [certificates.md](certificates.md)), with no insecure registry setting; a path that
needs a login in front of Forgejo (Cloudflare Access) must let `/v2/` through.

**A forge with an empty registry.** A fresh pod runs its runner from the Docker image of its
daemon, not from the tools image, since its jobs run in containers: so the `images` workflow runs
on a forge whose registry has no tools image yet, and publishes it (step 8 of
[turn it on](#turn-it-on-in-an-instance)). Until then, the `host` and `docker` jobs wait (the
warm runners cannot pull their image; in `cronJob` mode, every job waits, since its pods all run
the tools image: turn KEDA on first).

**From the GHCR image** (an instance turned on before this change): in this order,

1. `technocomplex update`, then `technocomplex forge-accounts`: the pull token, the registry's host
   (the forge's `DOMAIN` while the instance has no `registry.host` yet) and the Authorized
   Integration;
2. start the `images` workflow on `main` (*Actions > images > Run workflow*): it publishes the
   current `VERSION`;
3. in the instance repository, in one pull request: `registry.host` in
   `forgejo-runner/values.yaml`, and the pin of the factory's release that brings this change.

## Upgrade

The `forgejo` Application runs **Forgejo 17** (`image.tag` in
[`values/forgejo/values.yaml`](../values/forgejo/values.yaml)), ahead of the chart, whose
`appVersion` follows Forgejo's LTS releases (15): the chart's README allows a newer tag, and its
maintainers keep the chart on the LTS. The owner chose 17 on 2026-12-28 for the
[job logs of the API](#job-logs-through-the-api), knowing that 17 is supported until 2027-01-28:
the forge then follows 18, and 19, the next LTS (2027-04-15). The same version is pinned for the
sidecar `register-runner`; `test/forge/check.sh` fails when they differ, and Renovate updates the
latter, the first by hand in its pull request. The backup runs `forgejo dump` inside the running
container, whatever its version.

**A new major cannot be undone**: Forgejo migrates its database at the first start, and refuses to
start on a database of a newer version. Read the release notes of every major in between
([Forgejo's upgrade guide](https://forgejo.org/docs/latest/admin/upgrade/)). With its backup on,
an upgrade of the forge is **a merge**: the factory's [copy before an
upgrade](backup.md#the-copy-before-an-upgrade) takes a backup of the forge right before Argo CD
applies a new Forgejo, and a [rollback](backup.md#rollback) puts it back with the previous version,
in one command. The forge declares only its version (`backup.preUpgrade.versionKeys: [image.tag]`)
and its restore (`backup.restore.script`), in [`values/forgejo/backup.yaml`](../values/forgejo/backup.yaml):
nothing else of the mechanism is the forge's own.

1. **The merge**: the instance's pull request that changes Forgejo's version (its pin of a factory
   release with a new `image.tag`, or its own `image.tag` in `forgejo/values.yaml`). Merge it at a
   quiet moment: a CI job running when Forgejo restarts loses its connection, and is run again (the
   runners do not mount Forgejo's volume, retry until Forgejo answers, and keep their registration,
   which is in the database). Optional, as Forgejo's guide advises, empty Forgejo's queues just
   before: `kubectl -n forgejo exec deploy/forgejo -c forgejo -- forgejo manager flush-queues`.
2. **The copy, by itself**: Argo CD's sync of `forgejo` runs the hook `forgejo-pre-upgrade-copy`
   first. It sees the image tag change against the version of the forge's data
   (`forgejo-data-version`), and takes a K8up backup of the running forge, `forgejo dump` (tags
   `pre-upgrade`, `forgejo-<old tag>`, `upgrade-to-<new tag>`), recorded in the ConfigMap
   `forgejo-pre-upgrade`. Its log: `kubectl -n forgejo logs job/forgejo-pre-upgrade-copy`. **If the
   copy fails**, Argo CD applies nothing: the old Forgejo keeps running, `PreUpgradeCopyFailed`
   fires; fix the backup, then sync `forgejo` again ([backup.md](backup.md#the-copy-before-an-upgrade)).
3. **The new version**: then the sync applies it, and Forgejo starts on the new version, which
   migrates the database (a few minutes on a small forge).
4. **Checks**, before anyone uses the forge:
   - the pod is Running and Ready, and its log ends without error:
     `kubectl -n forgejo logs deploy/forgejo -c forgejo | grep -iE 'migrat|error|fatal'`;
   - `kubectl -n forgejo exec deploy/forgejo -c forgejo -- forgejo doctor check --all --log-file /tmp/doctor.log`
     reports no error (Forgejo's upgrade guide asks for it);
   - `curl -fsS https://<forge host>/api/v1/version` gives the new version; `technocomplex status`:
     every Application Synced and Healthy;
   - in the web UI: sign in through single sign-on, and with the local admin's password; open a
     repository, an issue, a pull request; the registry's packages are listed;
   - `kubectl -n forgejo logs deploy/forgejo -c register-runner` says
     `Runner forge-runner registered.` and `Runner forge-runner-fresh registered.`; the warm
     runners take jobs again (KEDA starts one for a waiting job); a pull request's checks run and go
     green; the [job log](#job-logs-through-the-api) of one of them reads through the API;
   - a Job of `forge-config` succeeds (`kubectl -n forgejo create job --from=cronjob/forge-config
     "forge-config-manual-$(date +%s)"`) and changes nothing;
   - a push mirror syncs to GitHub (the repository's *Settings > Mirror settings*, or its last
     update on GitHub).

**If a check fails** and the forge cannot be fixed forward, go back to the copy, which loses
everything done on the forge since it was taken (`--dry-run` says since when, and a copy of what
the forge holds then is taken first, tagged `pre-rollback`):

```sh
technocomplex rollback forgejo --dry-run
technocomplex rollback forgejo --confirm
```

It holds Argo CD's automatic sync (the instance's own Application, `root`, `forgejo`), puts the
pre-upgrade snapshot on Forgejo's volume inside the cluster ([`restore-snapshot.sh`](../scripts/forge/restore-snapshot.sh):
the [restore](#restore), nothing large through the owner's link), then syncs `forgejo` to its deployment before the upgrade,
which starts the old Forgejo on the restored data. Then the checks above, on the old version; then
the revert of the instance's pull request, merged on the forge and pushed to its GitHub mirror,
and `technocomplex rollback forgejo --finish` ([backup.md](backup.md#the-instances-pin-after-a-rollback)).

**From Forgejo 15 to 17**, the instance's path (main holds Forgejo 17; the instance still runs
15):

1. **A release** of the factory with Forgejo 17, the K8up backups and this mechanism. The instance
   moves its pin to it **and stays on 15** in the same pull request, with its own
   `forgejo/values.yaml`: `image.tag: 15.0.<patch>-rootless` (its running version), and the
   sidecar `register-runner` on the same image (a Helm list is replaced as a whole: the instance
   copies `extraContainers` from [`values/forgejo/values.yaml`](../values/forgejo/values.yaml) with
   the 15 image; the sidecar's `forgejo-cli` reads Forgejo's database, so it must not run a newer
   version than Forgejo). Nothing migrates; `forgejo` is synced with Forgejo 15.
2. **The backups on**, still on 15 ([turn it on](#turn-it-on-in-an-instance)): K8up and
   `applications.forgejo.backup: true`. The first sync with the backup on takes no copy (no record
   yet) and writes `forgejo-data-version: 15.0.<patch>-rootless`. Then [try the restore
   once](#try-it-once).
3. **The upgrade, a merge**: the instance's pull request that removes its two 15 overrides
   (`image.tag` and `extraContainers`). Once Argo CD reads it (through the GitHub mirror, when the
   instance reads GitHub), the sync of `forgejo` runs the hook: `15.0.<patch>-rootless` against
   `17.0.5-rootless`, so a copy of the running 15 (tags `pre-upgrade`, `forgejo-15.0.<patch>-rootless`,
   `upgrade-to-17.0.5-rootless`), then Forgejo 17, which migrates the database; then the checks
   above. If the copy fails: still 15, `PreUpgradeCopyFailed`. If a check fails: `technocomplex
   rollback forgejo`, then the revert of that pull request (the overrides back), then `--finish`.

What the release notes of 16.0 and 17.0 change for this package is handled in the package itself
(Forgejo 16 keeps the Git hooks in one place, which the restore leaves to Forgejo). Two optional
clean-ups of the upgrade guide are left out: the old per-repository Git hooks and `description`
files (16), and the `pulls` directories of migrated repositories (17), which Forgejo no longer
reads.

**A cold copy by hand**, without the backup (Forgejo stopped, the whole volume as a tar on the
owner's machine, which the old version starts on again as is), stays possible with
[`scripts/forge/forge-volume.sh`](../scripts/forge/forge-volume.sh), each step with `--dry-run`:
`stop` (Argo CD's automatic sync held, Forgejo scaled to 0), `backup FILE` (a helper pod, Forgejo's
image, read-only mount, `restricted`; checks the tar holds every entry of the volume, writes
`FILE.sha256`), `restore FILE --confirm` (empties the volume, but `lost+found`, extracts the copy),
`start` (the automatic sync back). Both `backup` and `restore` refuse while another pod mounts the
volume.

## Backup

The forge is backed up by K8up like any service of the factory ([backup.md](backup.md)): its
declaration, [`values/forgejo/backup.yaml`](../values/forgejo/backup.yaml), turned on with
`applications.forgejo.backup: true`, is all it adds. Its Schedule `forgejo` (namespace `forgejo`):

1. **nightly at 02:17**, K8up runs the backup command of Forgejo's pod, the annotation of the
   declaration, in its container `forgejo`: `forgejo dump --type tar --file -`, the forge's own
   command, whatever its version, while Forgejo keeps running. K8up streams what it prints into
   restic, to the forge's R2 bucket, as one file `/forgejo-forgejo.tar` of host `forgejo`, tagged
   `forgejo` and `scheduled`. The dump is an uncompressed tar, so that restic deduplicates it from
   night to night; it holds the SQL export of the database, the repositories, LFS, attachments,
   packages, Actions logs and artifacts, and `app.ini`; it leaves out the logs, the search index
   and the archive cache, which Forgejo rebuilds. Its temporary files go to the pod's `/tmp`;
2. **weekly**, `restic check` (Sundays 05:43, once the night's backup has surely ended), then the
   retention, **7 daily and 4 weekly snapshots** of the `scheduled` ones, and `restic prune`
   (Sundays 06:13).

Why `forgejo dump` through K8up's backup command, rather than a copy of the volume: it is a
consistent copy of a running forge, with no downtime. The SQL export (`forgejo-db.sql`) is what a
restore imports; the SQLite file a live copy reads may be caught mid-write. A cold copy (Forgejo
stopped) would be consistent too, but would stop the forge every night; a copy of the volume while
Forgejo runs could hold a torn database. The repositories are copied as they are on disk: a push
during the dump lands in the next night's snapshot.

K8up's jobs run in `forgejo` at Pod Security `restricted`; the dump itself runs inside Forgejo's
container, as Forgejo's user. A dump cut short (Forgejo stopped during the backup) fails the backup
(`K8upJobFailed`), and the restore refuses such a snapshot before it changes anything. The alerts
are the factory's common ones ([backup.md](backup.md#alerts)): `K8upBackupMissing` (critical) when
no backup of `forgejo` succeeded for 36 hours, `K8upJobFailed` when the last backup, check or prune
failed.

### A backup now

What `technocomplex backup` will do ([backup.md](backup.md#a-backup-now)):

```sh
technocomplex shell /run/technocomplex/ai-factory/scripts/backup/backup-now.sh forgejo forgejo
```

It prints the snapshot's ID last. Before a Forgejo upgrade, nothing to do by hand: the [copy
before an upgrade](backup.md#the-copy-before-an-upgrade) takes one, which the weekly prune never
forgets ([upgrade](#upgrade)). To list the snapshots: `kubectl -n forgejo get snapshots.k8up.io`.

### Size

The forge's backup against R2's free tier (10 GB-month): **well below, a few hundred MB today and
about 1 to 2 GB at most with container images**. Measured on 2026-12-28 through the forge's API:
its 7 repositories take 12.5 MB; a `forgejo dump` of a test forge with the same layout (an account,
an organization, a repository, a package of 100 kB) takes 6.6 MB, mostly Forgejo's own files. Not
measurable from outside the cluster: the registry's packages (container images), Actions logs and
artifacts, and the database. The owner measures them once:

```sh
kubectl -n forgejo exec deploy/forgejo -c forgejo -- du -sh /data/git /data/packages /data/actions_log /data/actions_artifacts /data/lfs /data/forgejo.db
```

The restic repository holds one full copy (compressed: the repositories, the database and the logs
shrink, container image layers do not) plus what changed over the retention, about a month of daily
changes. Container images are what could make it grow; the registry's cleanup rules are the lever.
After the first backup, the real figure: `restic stats --mode raw-data` with the values of the
Secret `k8up-repo`, or the bucket's size in Cloudflare.

## Restore

The forge's restore, from a snapshot of its K8up backup, **inside the cluster**: it replaces the
whole volume `forgejo-data` and loses what the forge did since the snapshot. Nothing large crosses
the owner's link to the cluster: a long `kubectl exec` stream through a VPN may be cut (as seen on an
instance: a dump of about 96 MB cut after about 50 s, every try), so the dump is fetched and laid
out by a Job next to the volume. `technocomplex restore-forge` will drive the same steps
([recovery](product-spec.md#recovery)).

```sh
technocomplex shell /run/technocomplex/ai-factory/scripts/forge/restore-snapshot.sh <snapshot ID or latest> --dry-run
technocomplex shell /run/technocomplex/ai-factory/scripts/forge/restore-snapshot.sh <snapshot ID or latest> --confirm
technocomplex shell /run/technocomplex/ai-factory/scripts/forge/forge-volume.sh start
```

The IDs: `backup-now.sh` prints one, `kubectl -n forgejo get snapshots.k8up.io` lists them.
[`restore-snapshot.sh`](../scripts/forge/restore-snapshot.sh), in order:

1. **Stops Forgejo**: wait until CI is idle first. `forge-volume.sh stop` holds Argo CD's automatic
   sync of `forgejo` and of the Applications above it ([`root` and the instance's
   own](backup.md#automatic-sync-held)) and scales Forgejo to 0; `forge-volume.sh check` then makes
   sure no other pod mounts the volume;
2. **Runs the Job `forge-restore`** in `forgejo`, at Pod Security `restricted`, as Forgejo's user,
   with the scripts of the owner's clone in the ConfigMap `forge-restore-scripts`, restic's binary
   (its image, as `snapshot-fetch.sh`) and Python (the pre-upgrade hook's image). It mounts the
   volume, a scratch `emptyDir` (20 GiB at most, `FORGE_RESTORE_SCRATCH`: the dump and its layout,
   about twice the forge's data, on the node's disk) and reads the Secret `k8up-repo` only.
   [`restore_in_cluster.py`](../scripts/forge/restore_in_cluster.py):
   - finds the snapshot (one, with one path: the dump) and `restic dump`s it to the scratch;
   - lays it out with [`restore_layout.py`](../scripts/forge/restore_layout.py): checks the dump is
     a whole tar with a database export, rebuilds the SQLite database from that export (the SQLite
     file the dump copied live may be torn), maps the dump onto the volume's layout. It also deletes
     the Actions rows whose run, task or step the dump lacks (a run's jobs; a task's steps, outputs
     and step summaries), and keeps the next id of runs, jobs, tasks and steps above every id the
     database names. `forgejo dump` reads each table on its own and leaves SQLite's
     `sqlite_sequence` out, so a dump taken while CI creates a run or a task may hold its jobs or
     steps without it. Kept, they would make every next task fail (`UNIQUE constraint failed:
     action_task_step.task_id, action_task_step.index`) and no runner could take a job. The log
     says `Deleted <n> rows of ...` when it removed some;
   - only then replaces the volume's content (`lost+found` kept) and checks the number of entries.
     A failure before that leaves the volume as it was; its log says `Replacing the volume's
     content` when it started.
3. **Prints the Job's log**, and deletes the Job and its ConfigMap. On a failure it keeps them, for
   their log, and Forgejo stays stopped: fix the cause, run it again (it starts over);
4. leaves **Forgejo stopped**: `forge-volume.sh start` starts it, on the version Git holds, which
   must be the version the dump was taken with (the version of the snapshot's day; a newer one
   migrates it). Then the checks below. Before a mirror pushes the restored, older state to
   GitHub, compare with the mirrors ([recovery](product-spec.md#recovery)).

It is the restore the forge declares for [`technocomplex rollback`](backup.md#rollback), which
starts the previous version itself. A copy of the dump on the owner's machine is no longer needed;
`snapshot-fetch.sh` still fetches one (checked against restic's own checksum), and
`forge-volume.sh from-dump` still lays one out locally, for a look at it.

What comes back: the repositories, issues, pull requests, accounts and organizations, packages, LFS
objects, attachments, Actions history, and the runners' registrations (in the database, with their
UUIDs; the sidecar registers them again with the same secret); `app.ini` with its `SECRET_KEY`,
which decrypts the credentials the database holds. Single sign-on comes back too: its
authentication source is in the database, and Forgejo's init container sets it again from the
Secret `forgejo-oidc` at each start.

### Try it once

When the backups are turned on (owner, 2026-12-28: no monthly restore test), the owner tries the
restore once, on the live forge, at a quiet moment, right after a backup, so that nothing is lost:
CI idle (no run *Running* or *Waiting*, every runner *Idle* in *Site administration > Actions >
Runners*), [a backup now](#a-backup-now), then the restore above with its snapshot ID, and
`forge-volume.sh start`. A backup taken while a job starts loses that job, and can hold its task's
steps without the task, which the restore deletes (step 2). Then
check, and note the result in an issue of the instance repository:

- the web UI: sign in through single sign-on and with the local admin; the repositories, a few
  issues and pull requests, the organization's members, the registry's packages are there;
- `kubectl -n forgejo logs deploy/forgejo -c register-runner` says both runners registered, and a
  pull request's checks run (the runners kept their registration);
- a push mirror syncs to GitHub, a Job of `forge-config` succeeds and changes nothing.

The same steps, without a cluster, run on every pull request with Forgejo's own binary
([tests](#tests)): the dump of a forge with content, put on a volume by the restore Job's script
(with a stub of restic), gives back the same repositories, branches, pull requests, issues,
accounts, runners and packages.

## Rescue

`technocomplex forge-rescue` ([recovery](product-spec.md#recovery)) needs nothing in the
cluster: it turns off the automatic sync of the `forgejo` Application, points its sources at the
GitHub mirrors (read with the read-only GitHub token of the store), syncs it at the last revision
under which the forge was healthy, and gives it back to the forge and to automatic sync once the
revert is merged.

## What `technocomplex` must add

The command is developed apart ([#67](https://github.com/technocomplex-corp/cro-magnon/issues/67));
these subcommands drive what this package ships:

- `backup`: run [`scripts/backup/backup-now.sh`](../scripts/backup/backup-now.sh) `forgejo forgejo`
  ([a backup now](#a-backup-now)), then list the last snapshots (`kubectl -n forgejo get
  snapshots.k8up.io`).
- `restore-forge [--snapshot <id>] [--from-mirror]`: the [restore](#restore) sequence (the
  snapshot fetched and laid out, Forgejo stopped, the volume replaced, Forgejo started with
  mirroring and Actions off), then the reconcile with the mirrors and the return to the
  Application's values; `install` calls it when a dump exists.
- `forge-rescue`: the [rescue](#rescue) sequence.
- `status`: the age of the last successful backup (K8up's Backups in `forgejo`) and of the last
  successful Job of `forge-config`.
- `forge-config`: create a Job `forge-config-manual-<timestamp>` from the CronJob `forge-config`
  and follow its logs ([accounts and protections](#accounts-and-protections)).
- `install`: issue Argo CD's token with `scripts/forge/forge-tokens.py argocd` (step 11). The
  owner's commands that store the forge's secrets and the other tokens are already here:
  `forge-secrets` and `forge-accounts` ([tokens](#tokens)).

## Tests

On pull requests, the `forge` workflow (nothing runs on a cluster):

- [`test/forge/check.sh`](../test/forge/check.sh): renders every Application of the forge,
  checks the CronJobs the command needs; the runner's warm runners (a StatefulSet without
  `replicas`, its `ScaledObject` from 0 to a cap, its volumes deleted with it, a grace period and
  `shutdown_timeout` that cover `jobTimeout`), its fresh pods (a `ScaledJob`, none at rest, a cap,
  rollout `gradual`, registered as the fresh runner), the labels of each tier and of the fallback
  CronJob (one job at a time, every label), Forgejo's registration of both runners with the same
  derived secret, and that the quota fits every runner at once, each container declaring its
  requests and limits; validates the manifests with kubeconform (strict) and
  [`test/lib/pod_rules.py`](../test/lib/pod_rules.py) (rules of the API server that schemas do
  not carry: unique container, volume and port names in a pod, volume mounts that resolve; a
  name used twice is refused when Argo CD syncs), applies [`test/forge/policies.yaml`](../test/forge/policies.yaml)
  (no privileged container but the runner's Docker-in-Docker sidecar, no host namespace; Pod
  Security `restricted` for `forgejo` and `renovate`, and for every container of
  `forgejo-runner` but the sidecar, `baseline` for `buildkit`) with the Kyverno CLI and checks that
  the policies refuse a privileged pod, the runner's pod outside its namespace, a privileged runner
  container, a privileged sidecar of another image and a privileged janitor; checks that the
  namespace `forgejo-runner` is labelled `privileged` and the daemon is a native sidecar in every
  tier, that pinned versions agree (the Deployment, the sidecar and the backup run the same Forgejo
  image), lints the scripts, tests the restore layout on a synthetic
  dump, the branch protection globs of `forge-config`
  ([`test/forge/forge_config_globs_test.py`](../test/forge/forge_config_globs_test.py): they
  protect exactly the names outside the agents' prefixes, each fits in 255 characters, and Dev's
  prefixes are the commitlint preset's types and `tune/`), the warm runners' janitor against a stub `docker`
  ([`test/forge/runner-janitor.sh`](../test/forge/runner-janitor.sh): old leftovers removed, those
  of a running job kept, a prune above the bound only while no container runs) and the CI's path
  filter ([`test/ci/changed.sh`](../test/ci/changed.sh)) and npm cache
  ([`test/ci/npm-ci-cached.sh`](../test/ci/npm-ci-cached.sh)), and generates BuildKit certificates.
  The helper pods of `forge-volume.sh` ([upgrade](#upgrade)) go through the same API rules and
  policies, and [`test/forge/forge-volume.sh`](../test/forge/forge-volume.sh) runs the script
  against a stub of kubectl: its refusals (Forgejo running, Argo CD's sync on, no `--confirm`, a
  damaged copy), `--dry-run` changing nothing, a copy that restores the volume as it was, and
  `stop` and `start` holding and giving back the automatic sync of `root` and `forgejo`
  ([`sync-hold.sh`](../scripts/backup/sync-hold.sh), tested with the [rollback](backup.md#tests)).
  The [restore](#restore)'s Job goes through them too (and mounts only the volume, its scratch, its
  scripts, restic's binary and `/tmp`, reads only `k8up-repo`, is not retried by Kubernetes);
  `test/forge/forge-volume.sh` runs `restore-snapshot.sh` against the same stub (Forgejo stopped,
  the Job with the clone's scripts, its log, both deleted, nothing streamed through `exec`; a
  failed Job kept), and [`test/forge/restore_in_cluster_test.py`](../test/forge/restore_in_cluster_test.py)
  the Job's script with a fake restic (the snapshot found, dumped, laid out, the volume replaced
  with `lost+found` kept; no snapshot, two, two paths, a failing restic or dump, a dump cut short:
  the volume unchanged);
- [`test/forge/accounts.sh`](../test/forge/accounts.sh): starts a throwaway Forgejo in a
  container (the package's image and `app.ini` settings), applies the rendered configuration of
  `forge-config`, issues every token with `forge-tokens.py` (the runner scaler's too: it reads the
  organization's CI queue and is refused a repository, a change and the admin API), and runs
  [`test/forge/accounts_test.py`](../test/forge/accounts_test.py): for each account, what it may
  do and what it is refused (Dev pushes its prefixes, opens a pull request, and is refused the
  default branch, other branches, tags, merges, repositories and forks, and lists the Actions
  runs; Ops reads the code, opens and comments on issues, and is refused every push, tag, pull
  request, fork and the Actions runs; Renovate,
  `release`, Argo CD and the owner likewise), that the owner's approval and the required checks
  gate a merge and that a new push dismisses the approval, that a second run changes nothing, that
  a change by hand is undone, and that a new repository is not writable by an agent before it is
  protected; that `release` publishes a package of the organization, which `registry` reads and is
  refused to publish; and that Forgejo creates the publication's Authorized Integration with the
  arguments `technocomplex forge-accounts` gives it (`publish-integration-args.sh`);
- when the tools image, BuildKit or the runner's chart change (`scripts/ci/changed.sh`; the job
  succeeds at once otherwise, keeping its name for the branch protections), the tools image is
  built, and [`test/forge/dind.sh`](../test/forge/dind.sh) runs the runner's
  Docker-in-Docker sidecar in Docker with its rendered command, privileged, beside the tools image
  as UID 1000, on a network with an MTU of 1400: the runner reaches the daemon on its Unix socket
  (no TCP listener), a `host` job's `docker run -v "$PWD:/w"` sees its work directory, a `docker`
  job's container reaches the daemon through the mounted socket, shares its workspace with a nested
  container through `--volumes-from` and reaches a service by name, and the job's network has the
  pod's MTU;
- [`test/forge/buildkit-build.sh`](../test/forge/buildkit-build.sh) runs rootless BuildKit in
  Docker with the nodes' seccomp profile and mutual TLS, checks that a client without a
  certificate is refused, then builds and pushes an image with its registry cache from the tools
  image, without any Docker daemon. AppArmor is unconfined there, and the CI host's
  `kernel.apparmor_restrict_unprivileged_userns` is set to `0`: Ubuntu 24.04 blocks the user
  namespaces of rootlesskit otherwise.

`test/bootstrap/render.sh` also renders and validates the five Applications with the others, and
`keda`, Forgejo with its backup declaration and charts/backup,
`test/lib/pod_rules.py` included. The backup's own checks are in the `backup` workflow
([backup.md](backup.md#tests)): K8up, the backup switch and the forge's declaration, Pod Security
of K8up's job pods, the alerts' unit tests, and the forge's backup command and restore, run against
Forgejo's own binary, for its pinned version and for 15. The first real backup and the restore,
[tried once](#try-it-once), run when the forge's backup is turned on (step 7).
