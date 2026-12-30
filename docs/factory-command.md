# The factory command: technocomplex

`technocomplex` is the owner's command for the factory layer: it installs and operates a factory
on an existing Kubernetes cluster, from the owner's desktop or laptop (on the LAN or the VPN of the
cluster). It manages the factory only: it never creates, upgrades or destroys the cluster, which
is created outside the factory (see [The factory command](product-spec.md#the-factory-command)
in the product specification, which wins over this page).

It lives in this repository, in [`technocomplex/`](../technocomplex/), and is generic: one
installation is described only by its configuration and its instance repository. It replaces the
`factory` command of the instance repository (step 2 of the
[migration to the three layers](product-spec.md#migration-to-the-three-layers)), without its `vm`,
`cluster` and `secret set` commands.

## Install

On a machine with bash, git and Docker:

```sh
curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
  | bash -s -- --instance-file ~/src/<instance-repo>/factory.yaml \
      --kubeconfig-secret-domain https://infisical.example.com --kubeconfig-secret-project <project ID>
```

The options are optional: they fill the config file the installer writes when there is none (see
[Configuration](#configuration)); on an existing config file, only the `--kubeconfig-secret-*`
options act, adding their `kubeconfigSecret` block when it has none. Then, from any directory:

```sh
technocomplex doctor
```

### What the installer does

1. **Checks the prerequisites**, and installs nothing on the host. When one is missing, it lists
   every missing one with what to do, then stops before changing anything: git; Docker, with its
   daemon reachable by your user (on Linux, your user in the `docker` group); read access to
   ai-factory.
2. **Clones** ai-factory (public, over HTTPS) into `~/.local/share/technocomplex/<repo name>`. A
   repository without `technocomplex/technocomplex` is refused and leaves nothing behind. When the
   clone already exists, **updates** it with `git pull --ff-only`. It never discards local work:
   it stops and explains when the clone has uncommitted changes to tracked files, is not on a
   branch tracking a remote branch, has diverged from it, or is a clone of another repository (the
   same repository spelled differently, for example with or without `.git`, is accepted).
   Untracked files are left alone. Commits not pushed yet are kept, with a warning.
   `TECHNOCOMPLEX_REPO` clones another repository instead (a fork, or the forge later).
3. **Writes the launcher** `~/.local/bin/technocomplex`, a small script that runs
   `<clone>/technocomplex/technocomplex` with the same arguments. It never overwrites a
   `~/.local/bin/technocomplex` it did not write.
4. **Writes the config file** `${XDG_CONFIG_HOME:-~/.config}/technocomplex/config.yaml` when none
   exists, from its options (`--instance-file`, `--instance-repository`, `--kubeconfig`,
   `--context`; a lone argument is an instance repository, as with the former installer). An
   existing config file is kept as it is.
5. **Removes the launcher of the former `factory` command**, `~/.local/bin/factory`, when the
   former installer wrote it (it never removes another file of that name). The instance clone it ran,
   under `~/.local/share/factory/`, is left alone, with a warning: remove it once nothing local is
   left in it.
6. **Warns** when `~/.local/bin` is not in your `PATH`, with the line to add to your shell startup
   file.

Running the one-liner again updates the clone and the launcher: it is idempotent. It works on
Ubuntu and macOS (bash 3.2). The whole script is read before anything runs, so an interrupted
download runs nothing. `technocomplex update` updates the clone the same way.

## Configuration

The command reads its config file, `${XDG_CONFIG_HOME:-~/.config}/technocomplex/config.yaml`, or
the file given with `--config <path>`. The config file names `factory.yaml`; it is not
`factory.yaml`. It holds nothing secret (keys **Proposed** in the product specification):

```yaml
instance:
  file: ~/src/instance/factory.yaml          # in a local clone of the instance repository
  repositories:                              # when there is no local clone, tried in order
    - https://forge.example.com/org/instance.git
    - https://github.com/example/instance.git  # GitHub mirror, when the forge is down
kubeconfig: ~/.kube/config
context: example
```

Or, instead of `kubeconfig`, the Infisical project that holds the cluster's kubeconfig (for the
owner's installation, the project of the cluster credentials that the cluster repository writes):

```yaml
kubeconfigSecret:
  domain: https://infisical.example.com
  projectId: <project ID>                   # Project Settings > Project ID in Infisical
  environment: prod                          # the default
  key: KUBECONFIG                            # the default
```

| Key | Option | Default |
| --- | --- | --- |
| `instance.file` | `--instance-file PATH` | none: `instance.repositories` is used |
| `instance.repositories` | `--instance-repository URL`, repeated; replaces the whole list | none |
| `kubeconfig` | `--kubeconfig PATH` | the first file of `$KUBECONFIG`, else `~/.kube/config` |
| `kubeconfigSecret.projectId` | `--kubeconfig-secret-project ID` | none: the kubeconfig is a file |
| `kubeconfigSecret.domain` | `--kubeconfig-secret-domain URL` | none (required with the project) |
| `kubeconfigSecret.environment` | `--kubeconfig-secret-environment SLUG` | `prod` |
| `kubeconfigSecret.key` | `--kubeconfig-secret-key NAME` | `KUBECONFIG` |
| `context` | `--context NAME` | the kubeconfig's current context |
| (the file itself) | `--config PATH` | `${XDG_CONFIG_HOME:-~/.config}/technocomplex/config.yaml`, when it exists |

An option wins over the config file, and the config file over the defaults, so the command runs
with no config file at all when the options give what it needs. In the config file, `~` is your
home directory and a relative path is relative to the config file's directory; in an option, a
relative path is relative to the current directory. Unknown keys and wrong types are errors. The
kubeconfig must embed its certificates and keys (the usual case): only the kubeconfig file itself
is mounted in the toolbox.

**The kubeconfig from Infisical**: with `kubeconfigSecret`, the command reads the kubeconfig in
the toolbox with your own Infisical login, into the toolbox's `/tmp`, a tmpfs: no file on the host,
nothing to decrypt. `--kubeconfig` still wins over it, and a config file may not set both
`kubeconfig` and `kubeconfigSecret`.

**The Infisical session** is kept on this machine, as the cluster repository's recipes keep theirs:
the login (browser or not, asked in the terminal) is stored in
`${XDG_STATE_HOME:-~/.local/state}/technocomplex/infisical` (mode 0700, never in a repository or
the image) and reused while it is valid, by every command that reads Infisical (the kubeconfig,
`forge init`, `forge migrate`, `forge-secrets`, `forge-accounts`, `secrets`). Only the session is kept there: the CLI's
encrypted backup of what it read stays on the tmpfs. `technocomplex logout` revokes it on the
server and removes the directory.

`instance.file` takes precedence over `instance.repositories`: the instance repository is the
root of the Git clone that holds it. Until the instance has a `factory.yaml` (step 3 of the
migration), the file need not exist: the command reads the instance repository as it is today,
its `bootstrap/` and `values/`.

## Commands

| Command | What it does |
| --- | --- |
| `technocomplex doctor` | Checks bash, git, Docker and the toolbox image (built when missing), the configuration, the instance repository (local clone, or a readable repository) and whether the Kubernetes API answers. Changes nothing else. Exits non-zero when a required item is missing |
| `technocomplex install [--dry-run] [--wait-timeout SECONDS]` | Installs the factory on the cluster, or completes an existing installation: see below |
| `technocomplex update` | Updates the command: `git pull --ff-only` of its ai-factory clone (refuses on local changes or a divergence, warns about local commits), then rebuilds the toolbox image if it changed |
| `technocomplex status` | The state of the factory and of its forge in a few lines: see below |
| `technocomplex forge init [--timeout SECONDS]` | Brings the forge from turned on to running with its secrets and tokens, in one guided run: see below |
| `technocomplex forge migrate (--all \| REPO...) [--resync] [--dry-run]` | Moves the instance's repositories from GitHub to the forge, one at a time, each GitHub repository made its mirror: see below |
| `technocomplex logout` | Ends the Infisical session kept on this machine |
| `technocomplex forge-secrets [--without-backup] [--replace NAME]... [--admin-username NAME]`, `--show` | Generates the forge's secrets and writes the missing ones to the secret store, with the owner's own Infisical login: see below |
| `technocomplex forge-accounts [--github-only \| --runner-only] [--replace NAME]...` | Issues the forge tokens of Dev, Ops, Renovate and the forge's MCP server, the token of the runner's KEDA scaler and the registry's pull token, and stores them, with the GitHub tokens the owner types; creates the Authorized Integration of the `images` workflow: see below |
| `technocomplex secrets [--replace NAME]...` | Stores the factory's secrets that the owner creates at a provider, cert-manager's Cloudflare API token and the client of Forgejo's Cloudflare Access application, with where and how to create them: see below |
| `technocomplex rollback SERVICE [--dry-run \| --confirm] [--without-copy]`, `--finish` | Rolls a stateful service back to its copy taken before its last upgrade, then to its previous version: see below |
| `technocomplex shell [CMD...]` | A shell in the toolbox, or CMD run in it, for debugging: the current directory is mounted read-write (at `/run/technocomplex/work` when it is under `/tmp`, the toolbox's own tmpfs), the kubeconfig read-only; a kubeconfig of Infisical that cannot be read is only a warning here |
| `technocomplex help` | The usage |

The other subcommands of the product specification (`validate`, `status`, `upgrade`, `backup`,
`restore-forge`, `restore-test`, `forge-rescue`) come with the later steps of the migration.

### technocomplex install

`install` covers today's [bootstrap](bootstrap.md) (Argo CD and the root application), still
reading from GitHub; the full sequence of the product specification (External Secrets, the forge,
the root ApplicationSet) replaces it step by step. It:

1. renders the root application from the instance repository's `bootstrap/` (a kustomization,
   which reads ai-factory's `bootstrap/root-app.yaml` on GitHub), or takes ai-factory's generic
   `bootstrap/root-app.yaml` when the instance has none (a factory on its defaults);
2. fetches ai-factory at the root application's revision (the tag the instance pins) and renders
   its `apps/` chart with the root application's parameters, so that it installs Argo CD exactly
   as the `argocd` Application describes it: same chart, version, release name, namespace and
   value files (ai-factory's, then the instance's), so that Argo CD adopts the release;
3. creates **what is missing, and only that**: the Argo CD namespace; while the instance keeps
   SOPS (it has a `.sops.yaml`), the `sops-age` Secret and the repository credentials the instance
   keeps SOPS-encrypted under `bootstrap/` (a `Secret` labelled
   `argocd.argoproj.io/secret-type: repository`), with the age key asked at a prompt that does not
   echo it, used in memory and never written to disk; the Argo CD release (`helm install`); then
   each resource of the rendered bootstrap (`kubectl apply`). It stops when Argo CD has no
   credentials for a private (SSH) instance repository (a `repository` Secret with its URL, or a
   `repo-creds` template whose URL is a prefix of it) and the instance keeps none;
4. waits until every Argo CD Application is Synced and Healthy (900 seconds by default,
   `--wait-timeout 0` does not wait).

What exists is left as it is: Argo CD manages it from then on, its own release included. So a
second run, or a run on a factory installed by hand, changes nothing and says so (`Nothing
changed: the factory was already installed.`). `--dry-run` says what would be done and changes
nothing; it never asks for the age key.

`factory.yaml` is not validated yet: ai-factory ships its schema in step 3 of the migration.

### technocomplex status

Reads only, and prints a few lines: whether the Kubernetes API answers; the Argo CD Applications
(how many, and those not Synced and Healthy); and when the forge is on, the health of its
Applications, its runner (its pods, and when the last job of a fresh pod ended: the warm runners
leave no Job behind),
when the accounts were last applied (`forge-config`), and `Backup: not set up` (no forge backup for
now, owner, 2026-12-28). It exits non-zero when an Application is not Synced and Healthy.

```text
Cluster:      the Kubernetes API answers (context example)
Applications: 24, all Synced and Healthy
Forge:        forgejo Healthy, runner Healthy, buildkit Healthy
Runner:       connected, 2 pod(s) waiting for a job or running one (last fresh-pod job ended 30m ago)
Accounts:     last applied 5m ago
Backup:       not set up
```

### technocomplex forge init

The one command of the owner for the forge, once it is turned on in the instance repository. In
order, each step skipped when it is already done, so running it again only does what is left:

1. **Secrets**: `forge-secrets --without-backup`, which generates and writes the forge's secrets
   that are missing from the store; it asks nothing but the Infisical login when no session is
   kept, and, when it wrote new values, whether to show those to copy into the password manager
   (Enter: later, with `forge-secrets --show`). The backup's keys are left out: the forge's backup
   is turned on apart, once its R2 bucket exists (`forge-secrets` without `--without-backup`, then
   `applications.forgejo.backup`, [backup.md](backup.md#turn-it-on-in-an-instance)).
2. **The forge running**: the ExternalSecrets of the forge's namespaces are refreshed, so that new
   secrets are read now rather than at their next refresh. It waits until `forgejo` is Synced and
   Healthy, then issues what the runner reads from the store and lacks, the token of its KEDA
   scaler and the registry's pull token with its host (`forge-accounts --runner-only`: only a
   running Forgejo can issue them, and the runner's Application is not Healthy without them), and
   refreshes the ExternalSecrets again. Then it waits
   (`--timeout`, 1800 seconds by default, for the whole step) until `forgejo` and
   `forgejo-runner` are Synced and Healthy, and `buildkit` too when the instance turns it on (it
   is optional).
3. **Tokens**: `forge-accounts`, which issues the forge tokens that are missing, once the accounts
   are turned on (the Application `forge-config`); skipped before that. It asks for the GitHub
   tokens of the mirrors and of Renovate when they are missing (Enter skips them).

It ends with a short summary: what is done, what was skipped, what failed, and the one next action
(for example: turn the forge on in the instance repository, then run it again).

### technocomplex forge migrate

Step 9 of the migration ([repositories move](forge.md#repositories-move)): the one command of the
owner to move the repositories, once the accounts and their tokens exist. `--all` takes every
repository of the instance's `values/forge-config/mirrors.yaml`, in its order; named repositories
are taken in that order too, and each must be listed there. In order:

1. **The GitHub tokens**: `forge-accounts --github-only`, which asks for the mirrors' token and the
   read-only token when the store does not have them, showing the page that creates each one and the
   exact permissions to give it:

   | Store key | Created at `https://github.com/settings/personal-access-tokens/new` |
   | --- | --- |
   | `FORGE_MIRROR_GITHUB_TOKEN` | Fine-grained, resource owner the mirrors' organization, only the repositories that move; Repository permissions: Contents and Workflows: Read and write |
   | `FORGE_GITHUB_READ_TOKEN` | Same owner and repositories; Contents, Issues and Pull requests: Read-only |

   Both are kept in the platform project: GitHub issues them again if lost, so they need no copy in
   the password manager. Renew one with `forge-accounts --replace MIRROR` (or `READ`).
2. **The GitHub rulesets** that must be replaced (a public mirror's): it asks for one more token,
   for this run only and never stored (fine-grained, the same owner, only those repositories,
   Administration: Read and write, one day). Without it, such a repository fails after its import,
   before its mirror: its old ruleset, which requires checks that only the forge runs, would refuse the mirror.
3. **Each repository**, one at a time: the import, its GitHub rulesets, the push mirror, the
   protections (a Job from the CronJob `forge-config`, then a check that the default branch is
   protected); a repository already on the forge is left untouched unless `--resync`
   ([details](forge.md#repositories-move)). A repository that fails its import, rulesets or mirror
   is reported and the run goes on with the next ones, which do not depend on it; a failure of the
   protections, which the CronJob applies to every repository, stops the run.
4. **A summary**: for each repository its import, mirror, protections, ruleset and CI, then the next
   actions (move the CI to `.forgejo/workflows/` where it is not yet, add the repository to
   `requiredChecks.repositories`, point the agents at the forge).

`--dry-run` says what it would do and changes nothing; it asks for no token. Forgejo's API is
reached through `kubectl port-forward` as the forge's admin, whose login comes from the store; the
tokens reach `scripts/forge/forge-migrate.py` through its environment only, and no value is ever
printed.

```text
==> Summary
photo-game: imported (14 branches and tags, 3 open issues, 2 open pull requests)
    mirror:      push mirror of every branch and tag, synced
    protections: applied (5 branch rules, main protected)
    ruleset:     none: the GitHub plan has no rulesets on private repositories; the mirror token is the only write access
    CI:          on the forge (.forgejo/workflows)

Next:
  - add each repository whose CI is green on the forge to requiredChecks.repositories (values/forge-config/values.yaml of the instance repository)
  - point the agents at the forge (step 10): pushes to a private GitHub mirror are overwritten by the next mirror sync
```

### technocomplex forge-secrets

Generates the forge's secrets ([forge](forge.md#secrets)) and writes them to the Infisical project
of the platform store, with the owner's own Infisical login (a browser login that answers on
`127.0.0.1` of this machine; the session stays in the container). The Infisical instance, project
and environment come from the instance repository's `values/secret-stores/values.yaml` (store
`platform`; `factory.yaml` from step 3 of the migration).

- **Generated**: `FORGEJO_ADMIN_USERNAME` (`forge-admin` by default, `--admin-username` otherwise;
  Forgejo reserves `admin`), `FORGEJO_ADMIN_PASSWORD`, `FORGEJO_SECRET_KEY`,
  `FORGEJO_RUNNER_SECRET` (40 hexadecimal characters), `FORGE_BACKUP_RESTIC_PASSWORD`, and the five
  `BUILDKIT_*` certificates and keys from
  [`scripts/forge/buildkit-certs.sh`](../scripts/forge/buildkit-certs.sh) of the same clone
  (`ca-key.pem` is not kept).
- **Asked** (not shown): the S3 API URL of the forge's R2 bucket
  (`https://<account-id>.r2.cloudflarestorage.com/<bucket>`) and its token, written as
  `FORGE_BACKUP_S3_ENDPOINT` and `FORGE_BACKUP_S3_BUCKET` (split from the URL),
  `FORGE_BACKUP_ACCESS_KEY_ID` and `FORGE_BACKUP_SECRET_ACCESS_KEY`: the keys of the forge's K8up
  repository ([backup.md](backup.md#declare-a-services-backup)). An empty answer skips them for
  now. `--without-backup` leaves out every backup key (these four and
  `FORGE_BACKUP_RESTIC_PASSWORD`): neither generated nor asked; `forge init` passes it.

It writes **only the keys that are missing**: `--replace NAME` writes one again (a key above,
`BUILDKIT` for the five certificates, `R2` for the four bucket values); replacing
`FORGEJO_SECRET_KEY` or `FORGE_BACKUP_RESTIC_PASSWORD` asks for a typed confirmation, since the
running forge or the existing snapshots depend on them. A group present in part (some `BUILDKIT_*`
or R2 keys) stops it. It never prints a value: it lists the keys to copy into the password manager
and shows them once if asked (`--show` shows them later, then clears the screen).

### technocomplex forge-accounts

Issues the forge tokens of the accounts that the `forge-config` package creates
([tokens](forge.md#tokens)), with
[`scripts/forge/forge-tokens.py`](../scripts/forge/forge-tokens.py) of the same clone, through
Forgejo's API reached with `kubectl port-forward` (the kubeconfig and context of the
[configuration](#configuration)) as the forge's admin, whose login it reads from the platform
project (written by `forge-secrets`). It writes, with the owner's own Infisical login:

| Key | Infisical project |
| --- | --- |
| `FORGE_DEV_TOKEN` | `agents-dev` of the instance's `values/forge-config/tokens.yaml` |
| `FORGE_OPS_TOKEN` | `agents-ops` of the same file |
| `RENOVATE_FORGE_TOKEN`, `FORGE_MCP_TOKEN`, `FORGEJO_RUNNER_SCALER_TOKEN`, `FORGE_REGISTRY_PULL_TOKEN`, `FORGE_REGISTRY_HOST`, `FORGE_MIRROR_GITHUB_TOKEN`, `FORGE_GITHUB_READ_TOKEN`, `RENOVATE_GITHUB_COM_TOKEN` | the platform store's |

`FORGEJO_RUNNER_SCALER_TOKEN` is the forge admin's own token, named `runner-scaler`, with the scope
`read:organization` only: KEDA reads the organization's CI queue with it to start the runner's
pods, and Forgejo lets only an owner of the organization or an admin read that queue
([actions runner](forge.md#actions-runner)). It needs no account of `forge-config`.
`FORGE_REGISTRY_PULL_TOKEN` is the `read:package` token of the account `registry`, and
`FORGE_REGISTRY_HOST` the forge's domain (the instance's `registry.host` of
`forgejo-runner/values.yaml`, else its forge's `DOMAIN`): the runner's pull Secret of the forge's
registry ([the tools image](forge.md#the-tools-image)). The account is created first when
`forge-config` has not created it yet. `--runner-only` writes these three alone, as `forge init`
does before it waits for the runner.

Once the accounts exist and the factory's repository (the name of the command's clone) is on the
forge, it also creates the **publication's Authorized Integration** of the account `release`, with
`forgejo admin user create-authorized-integration` in Forgejo's pod (`kubectl exec`), and writes its
audience to the repository's Actions variable `FORGE_PUBLISH_AUDIENCE`: the `images` workflow then
publishes with no stored secret ([the tools image](forge.md#the-tools-image)). Only when that
variable is missing; `--replace publish` creates a new one.

`FORGE_MCP_TOKEN` is the token of the forge MCP server's account `forge-mcp`
([MCP servers](mcp-servers.md#forge)), which came after the others: while `forge-config` has not
created that account yet, the run skips its token with a warning and issues the others; the next
run issues it. `--replace forge-mcp` fails instead.

The three GitHub tokens are created by the owner on GitHub, as the prompt says (the page and the
permissions of each), and typed here (not shown; an empty answer skips one), before any forge token
is issued. `--github-only` asks only for them: no forge token, no cluster. Account names come from the instance's
`values/forge-config/values.yaml` (`accounts.<role>.username`), the package's defaults otherwise.
It writes **only what is missing**: `--replace NAME` issues or asks one again (`dev`, `ops`,
`renovate`, `forge-mcp`, `runner-scaler`, `registry`, `MIRROR`, `READ`, `RENOVATE_GITHUB`; `publish`: the Authorized Integration); issuing a forge token again revokes the previous one at
once. Without a readable kubeconfig, only the GitHub tokens are written. It never prints a value.

### technocomplex secrets

Stores the factory's secrets that the owner creates at a provider and types once, in the Infisical
project of the platform store, with the owner's own Infisical login:

| Key | Use | Created at |
| --- | --- | --- |
| `CLOUDFLARE_DNS_API_TOKEN` | cert-manager's DNS-01 challenge for the Let's Encrypt certificates of the factory's host names ([certificates](certificates.md)) | `https://dash.cloudflare.com/profile/api-tokens`, Create Token, Custom token: Zone / DNS / Edit and Zone / Zone / Read, Zone Resources: Include / Specific zone / the instance's zone only |
| `FORGEJO_SSO_CLIENT_ID`, `FORGEJO_SSO_CLIENT_SECRET` | The client of Forgejo's single sign-on through Cloudflare Access ([single sign-on](single-sign-on.md#forgejo)) | `https://one.dash.cloudflare.com/`, Access > Applications > Add an application > SaaS: OIDC, redirect URL `<ROOT_URL>/user/oauth2/cloudflare-access/callback`, scopes `openid`, `email`, `profile`, PKCE off, an Allow policy for the owner only |
| `TRAEFIK_DEFAULT_TLS_CERT`, `TRAEFIK_DEFAULT_TLS_KEY` | Transitional: Traefik's fixed default certificate and its private key, for the clients that pin it ([certificates](certificates.md#fixed-default-certificate-transitional)) | Generated by the command itself, on request |

Before asking, it prints the page and the permissions, naming the zone of the instance's
`values/cluster-issuers/values.yaml` (`cloudflare.dnsZones`). The token is typed (not shown; an
empty answer skips it), then checked with Cloudflare's API before anything is written: the token
must be active, and must find that zone as cert-manager does (`GET /zones?name=<zone>`, which needs
Zone / Zone / Read). It writes **only what is missing**: `--replace CLOUDFLARE` asks it again. It
never prints a value. No copy goes to the password manager: Cloudflare issues a new token.

For Forgejo, it prints the steps above with the redirect URL built from the instance's
`values/forgejo/values.yaml` (`gitea.config.server.ROOT_URL`), then asks the client ID and the
client secret, which are written together; an empty client ID skips both. `--replace FORGEJO_SSO`
asks them again. No copy goes to the password manager: Cloudflare issues a new secret.

Transitional, for Traefik's fixed default certificate
([certificates](certificates.md#fixed-default-certificate-transitional)): when either key is
missing, it asks whether to generate it (Enter: no, and it asks again on the next run). Its names are the host names of the
instance's values (Forgejo's `ROOT_URL` and Ingress hosts, Grafana's Ingress hosts, Argo CD's
`global.domain`), plus the host names or IP addresses typed (the node's address, for example). It
generates an ECDSA P-256 key and a self-signed certificate valid 10 years with openssl, into files
on the tmpfs, never on a command line, writes both keys together, and prints the pin of the key
(`sha256//...`, not a secret), its names and its expiry; a later run prints the pin of the stored
one again. `--replace TRAEFIK_TLS` generates a new one, which changes the pin. No copy goes to the
password manager: a new one can be generated, at the cost of a new pin in its clients.

These three commands run in the toolbox with `/tmp` (its `HOME`) on a tmpfs, so the session and every
value stay in memory; the instance repository, the ai-factory clone and the kubeconfig are mounted
read-only under `/run/technocomplex/`.

### technocomplex agent-kubeconfig

Creates or renews the read-only kubeconfig of the agents that run outside the cluster, for the
ServiceAccount of [`agent-reader`](agent-reader.md) (turned on in the instance), with the owner's
own Infisical login and the cluster's kubeconfig:

| Key | Infisical project |
| --- | --- |
| `AGENT_KUBECONFIG` | `agents-dev` of the instance's `values/forge-config/tokens.yaml`, as `FORGE_DEV_TOKEN`; the kubeconfig base64-encoded on one line |

Each run creates a new long-lived token, checks the kubeconfig with the cluster (it must list
pods, and must not read Secrets, exec, create or delete), writes it, then revokes the previous
token: running it again renews it. A failure before the write keeps the previous token, and a
kubeconfig it could not check from this machine (an address of the agents' network) keeps it too. `--server
URL` sets the API server's address as the agents reach it; by default, the one of the kubeconfig
already stored, else the owner's, unless that one is an address of this machine only
(`127.0.0.1`, `localhost`: a tunnel). It never prints the token. See
[agents outside the cluster](agent-reader.md#agents-outside-the-cluster).

### technocomplex rollback

```sh
technocomplex rollback forgejo --dry-run
technocomplex rollback forgejo --confirm
# ... the version reverted in Git, then:
technocomplex rollback forgejo --finish
```

Runs [`scripts/backup/rollback.sh`](../scripts/backup/rollback.sh) in the toolbox, with the
kubeconfig and the current directory mounted (as `shell` does: a service's restore may write
there; the forge's runs in the cluster). For a stateful service whose upgrade went wrong: a copy of what it holds now,
Argo CD's automatic sync held (the instance's own Application, `root`, the service's), the copy
taken before the upgrade put back, then the previous version synced. It refuses without a
pre-upgrade copy and says what is lost; `--dry-run` changes nothing; `--without-copy` skips the
first copy when the new version does not run. `--finish`, once the version is reverted in Git,
gives the automatic sync back. Never run automatically. The steps and the instance's pin:
[backup.md](backup.md#rollback).

## Toolbox

Every tool (kubectl, helm, yq, git, sops, age, the Infisical CLI, openssl, python3) runs in the
toolbox image,
[`technocomplex/toolbox/Dockerfile`](../technocomplex/toolbox/Dockerfile), built locally on first
use and never pushed to a registry. Its tag is a hash of `technocomplex/toolbox/`, so a change
there rebuilds it. It runs as your user, with the host network (LAN and VPN routes), no
capabilities, and only the paths a command needs mounted, at the same path as on the host (under
`/run/technocomplex/` for `forge-secrets`, `forge-accounts` and `secrets`).
Renovate updates the pinned versions.

## Test

- [`test/install/factory.sh`](../test/install/factory.sh) runs the installer against a local bare
  repository instead of GitHub, in a temporary `HOME`, with a stub `docker`. The `installer`
  workflow runs it on Ubuntu and on macOS, with shellcheck.
- [`test/technocomplex/command.sh`](../test/technocomplex/command.sh) runs the command with stubs
  of docker, kubectl, helm and sops ([`test/technocomplex/stubs/`](../test/technocomplex/stubs/)):
  the configuration, doctor, install on an empty cluster and again with nothing to change, update
  and the launcher. It needs git, yq, kubectl and helm on the host (for `kustomize` and `template`
  only). The `technocomplex` workflow runs it, with shellcheck, hadolint and a build of the toolbox
  image; no job reaches a cluster.
- [`test/technocomplex/forge-init.sh`](../test/technocomplex/forge-init.sh) runs `forge init` and
  `status` against a fake cluster (a kubectl stub answering from JSON files), with stubs of the two
  scripts below: the steps, what is skipped, the summary and the lines of `status`.
- [`test/technocomplex/forge-secrets.sh`](../test/technocomplex/forge-secrets.sh) and
  [`test/technocomplex/forge-accounts.sh`](../test/technocomplex/forge-accounts.sh) run the two
  scripts against a stubbed Infisical CLI and API (and, for the tokens, a fake Forgejo API behind a
  stubbed `kubectl port-forward`), with a test instance: what is written where, only what is
  missing, and no value printed. They need yq, openssl and python3.
- [`test/technocomplex/secrets.sh`](../test/technocomplex/secrets.sh) runs `secrets` against a
  stubbed Infisical CLI and API and a stubbed Cloudflare API: a token refused, one that cannot find
  the zone, or Cloudflare down writes nothing; Enter skips; a good token is checked, then written;
  a second run asks nothing; `--replace`; no value printed. It needs yq.
- [`test/technocomplex/agent-kubeconfig.sh`](../test/technocomplex/agent-kubeconfig.sh) runs
  `agent-kubeconfig` against a stubbed cluster and Infisical: a new token at each run, the
  kubeconfig checked and written base64 on one line, the previous token revoked, failures that
  keep it, and no token printed nor on a command line. It needs yq.
- [`test/technocomplex/forge-migrate.sh`](../test/technocomplex/forge-migrate.sh) runs
  `forge migrate` and `scripts/forge/forge-migrate.py` against a fake Forgejo API and a fake GitHub
  API ([`fake-forge-github.py`](../test/technocomplex/fake-forge-github.py)) whose Git repositories
  are local: the order, the import, the push mirrors, the protections, the rulesets, a repository
  already moved left untouched, `--resync`, a mirror refused when GitHub has work the forge lacks,
  and no token printed. It needs git, yq and python3.

```sh
test/install/factory.sh
test/technocomplex/all.sh            # every test of test/technocomplex/, in parallel, as CI does
test/technocomplex/forge-migrate.sh  # or one of them
```

To try `install` on a real cluster, start with `technocomplex install --dry-run`.
