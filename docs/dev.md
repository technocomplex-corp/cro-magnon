# Dev in the cluster

Dev, the factory's builder agent, is the [Orca](https://github.com/stablyai/orca) server
(`orca-ide serve`, from Orca's official Orca Server package) with its coding agents
([Ops and Dev agents](product-spec.md#ops-and-dev-agents)), installed from its console.
The `dev` component ([`charts/dev`](../charts/dev/)) runs it in the cluster, deployed by Argo CD
like the other components, with its operator console and its preview proxy. It is off by default.

It is the direct target of the move of Dev into the factory (transformation 003): until an
instance turns it on, Dev keeps running outside the cluster, as the
[build plan](product-spec.md#build-plan) of v1 has it. Its images are built and published by the
factory ([images](#images)).

| Part | Container | Port | Role |
| --- | --- | --- | --- |
| Runtime | `runtime` | 6768 | `orca-ide serve`: the desktop app and Orca Mobile pair to it (no browser client); the agents run in it |
| Console | `console` | 8093 | Pairing links, paired devices, [git accounts](#git-accounts) and the forge CLIs, the git SSH key, the [agents](#agents) installed in the home; checks the Cloudflare Access token of every request itself |
| Preview | `preview` | 8094 | Caddy, in front of whatever an agent runs on port 8080 in the pod: a web app seen from a browser; it does not authenticate |

The three containers share one pod, as they shared one host before: one network (a dev server on
`localhost` is reachable by the preview), one home volume, and one process namespace (the pod's
pause process is PID 1 and reaps what the agents leave behind, as Docker's `init` did).

| Resource | Role |
| --- | --- |
| Deployment `dev` | The pod, one replica, replaced with `Recreate` (its volume is `ReadWriteOnce`) |
| PersistentVolumeClaim `dev-home` | Orca's home ([below](#the-home)); kept when the release or the Application is deleted, never pruned by Argo CD (`Prune=false,Delete=false`) |
| Service `dev` | The three ports, inside the cluster (the Ingresses) |
| Ingresses `dev-console`, `dev-preview` | One per host the instance sets ([access](#access)); none for the runtime |
| Service `dev-pairing` (optional) | The runtime only, for the native clients ([access](#access)) |
| ConfigMap `dev-backup-script` | The home's backup command ([backup](#backup)) |

The namespace `dev` enforces Pod Security `restricted`.

## Images

Built and published to the forge's registry by the factory with each release, from
[`images/orca`](../images/orca/) (the runtime and the console) and
[`images/orca-preview`](../images/orca-preview/) (the preview proxy): a release tag `v<version>`
publishes `<forge domain>/<organization>/orca:<version>`, `.../orca-dev:<version>` and
`.../orca-preview:<version>` ([images](../images/README.md)).

| Image | What it is | For |
| --- | --- | --- |
| `orca` | Ubuntu 24.04, Orca's Orca Server package (`/opt/orca-server`), git, SSH, curl, python3 and a usable terminal, the console and the scripts; no agent, no forge CLI, no desktop library | An Orca server that does not build native code (about 0.58 GB unpacked, against about 2 GB for the former AppImage image) |
| `orca-dev` | The same, plus `build-essential` and `zlib1g-dev` (Rust, native npm and pip modules need a C compiler, which cannot be installed at run time: no root) | The factory's Dev (about 0.95 GB unpacked) |

Orca's version is pinned with the SHA-256 of its tarball (the build fails on a mismatch or a
missing checksum); [bump it](../images/orca/README.md#bump-orca) in a pull request, which builds and
smoke-tests both images. The agents and the forge CLIs are not in the image: the console installs
them into the home ([agents](#agents), [git accounts](#git-accounts)). The chart takes the images
from the instance's values, with no default, since the registry is the instance's:

```yaml
# <infra>/values/dev/values.yaml
images:
  runtime:
    repository: forge.example.com/example-org/orca-dev   # orca-dev for the factory's Dev
    tag: 1.2.3                 # the factory release that published it; never latest
    # digest: sha256:...       # optional: pinned by content too
  preview:
    repository: forge.example.com/example-org/orca-preview
    tag: 1.2.3
  # console: same repository and tag as the runtime when empty
imagePullSecrets:
  - name: forge-registry       # when the registry needs a login to pull
```

The forge's registry requires a login: the pull Secret is a `kubernetes.io/dockerconfigjson` with a
`read:package` token, as the runner's (`forgejo-registry`, [the tools image](forge.md#the-tools-image)).
The render fails without a repository or a tag, or with `latest`. An Orca upgrade is a new tag here.

### Orca's version

**Orca on the server is the image's** ([design](orca-server-image.md#orcas-own-updates)). Orca
Server updates itself by default (into `~/.config/orca/.orca-remote/`, whatever the image's
version); its setting **Update <server> automatically** turns that off, and it is saved in the
home, so it holds across restarts and new images. No flag or variable sets it:

- **Turn it off once**, from the desktop app: *Settings → General → Updates*, select the server,
  *Update <server> automatically* off (Orca Mobile: *Edit computer*). A server that starts on a
  home without the setting (the [migration](#migration-to-the-orca-server-image), a new
  installation, a [restore](#restore) onto an empty volume) has it on until then: turn it off right
  after the first start.
- **Check it** at the migration, after a restore and when Dev is turned on: the setting off, the
  running version the image's, and no `~/.config/orca/.orca-remote/` (the entrypoint logs a
  warning when it exists). The running version is the server's own (`orca-ide status --json`,
  `result.runtime.appVersion`, or the server's row in the desktop app's *Settings → Remote hosts*),
  not `orca-ide --version`, which is the image's copy even when the server booted an update.
- **Never click *Update*** for the server in the desktop app or Orca Mobile: that update lives in
  `.orca-remote/` and stays ahead of the image until an image with a newer Orca replaces it. If it
  happened, bump the image past it, or delete `~/.config/orca/.orca-remote/` and restart Dev.
- **The desktop app at another version**: it updates itself and is usually newer than the server.
  They speak a versioned protocol: a feature the server is too old for says so where it is used,
  and a server too old altogether shows as incompatible in *Settings → Remote hosts*. Ignore the
  server's update in the desktop's updates pill. **Upgrade both**: keep the desktop app on
  automatic updates, and bump the image ([`bump.sh orca`](../images/orca/README.md#bump-orca))
  when the desktop starts asking for a newer server, or with each factory release; if the server is
  reported incompatible, bump the image to the desktop's version first, then reconnect. For a long
  freeze, set the desktop app to *Check* instead of *Install*, and update it right after the image.

**The machine ID follows the home**: Orca Server seals the credentials it saves (integrations, MCP
sign-ins) with a key mixed with `/etc/machine-id`. The image links `/etc/machine-id` to
`<home>/.config/orca-machine-id`, which the entrypoint writes once, with a random ID, when it is
missing; `home.path` must stay the image's home (`/srv/orca`). Deleting that file makes Orca refuse
its saved credentials until they are entered again.

### Agents

No agent is in the image. The console's *Agents* card installs Claude Code, Codex, OpenCode, Gemini CLI and Mistral Vibe in
the home, with their publishers' official installers, at the version typed in or the latest
([design](orca-server-image.md#versions-and-updates)). The latest is looked up first and the installer
always gets that number, never a channel. None of them updates by itself: the chart sets
`DISABLE_AUTOUPDATER=1` (Claude Code) and `OPENCODE_DISABLE_AUTOUPDATE=1` (OpenCode), the console
writes `general.enableAutoUpdate: false` into `~/.gemini/settings.json`, and Codex installed at a
release does not arm its own updates; Mistral Vibe's is not verified yet, and the card says so. An
agent stays at its version until *Update*; *Remove* deletes its program, and its login and history
only when asked. Gemini CLI brings Node.js (the current LTS from nodejs.org, checked against
`SHASUMS256.txt`) into `~/.local/share/node`, Mistral Vibe brings uv. Nothing runs without a click,
one action at a time, each logged in the console's log.

On **each paired desktop**, switch Orca's *Settings → Agents → Auto-update* to reminders, and
install or update agents from the console, not with Orca's *Set up* or *Update*: they install from
the latest channel, which turns Codex's own updates back on. `DISABLE_UPDATES` is set neither by
the chart nor by the image (it would block `claude install`, which Claude Code's installer runs),
and the console runs the installers without it. The backup leaves every
`node_modules` out: after a [restore](#restore), install Gemini CLI again from the console.

## The home

One volume, mounted at the image's home (`home.path`, `/srv/orca`, which the image's
`/etc/passwd` names), holds everything Orca owns: the projects and their worktrees, Orca's state
and chats, the agents and their logins (`~/.claude`, `~/.codex`, ...), the toolchains installed in
`$HOME`, the forge CLIs and their logins, the console's [git accounts](#git-accounts)
(`~/.config/orca-git`), Orca's setting that keeps its version the image's
([Orca's version](#orcas-version)), the machine ID (`~/.config/orca-machine-id`), and the git SSH
identity (`~/.ssh`, generated at the first start).
Its size is the instance's (`persistence.size`, 50 GiB by default; `persistence.storageClass`).

The pod runs as Orca's user (UID and GID 1000); the volume's group is set only when its root is not
already the pod's (`fsGroupChangePolicy: OnRootMismatch`), so a large home does not slow down
every start.

**Moving an existing home in**: before the first start, copy the home of the former host into the
volume, as UID 1000, with the same layout (for example a temporary pod that mounts `dev-home` and
receives a `tar` stream, with Dev stopped on the former host). Orca's state names paths: the home
path must stay the same.

## Secrets

From the secret store through the ExternalSecrets of
[`values/dev/external-secrets.yaml`](../values/dev/external-secrets.yaml), in the store of Dev's
scope, `dev`: a ClusterSecretStore of the instance, on the Infisical project where Dev's secrets
already are (`FORGE_DEV_TOKEN`, `AGENT_KUBECONFIG`), with `conditions` that let the namespace `dev`
alone read it (see [secrets](secrets.md#turn-it-on-in-an-instance)). An instance with another store
name sets it in its own `dev/external-secrets.yaml`; an instance without a store creates the two
Secrets itself.

| Store key | Secret (namespace `dev`) | Use |
| --- | --- | --- |
| `FORGE_DEV_TOKEN` | `dev-forge`, key `token` | Dev's forge token ([forge.md](forge.md#tokens)): Orca's forge integration (environment) and git (a read-only file, [the forge](#the-forge)). Required: the pod waits for it |
| `DEV_CONSOLE_CF_ACCESS_TEAM_DOMAIN` | `dev-console`, key `team-domain` | The console's Cloudflare Access team domain, `https://<team>.cloudflareaccess.com` |
| `DEV_CONSOLE_CF_ACCESS_AUD` | `dev-console`, key `aud` | The audience (AUD) tag of the console's Access application. Required with the console: the pod waits for them, which the console reads at its start only |

**The agents' logins stay on the volume**: sign in once from the desktop app (*Add account* for
Claude Code and Codex) or from a terminal in Orca (`claude`, `opencode auth login`, ...). An instance that prefers a token in the store adds it itself: an
entry in its `dev/external-secrets.yaml`, read through `extraEnv`:

```yaml
# <infra>/values/dev/external-secrets.yaml (merged over the factory's)
externalSecrets:
  dev-claude:
    data:
      token: DEV_CLAUDE_CODE_OAUTH_TOKEN
# <infra>/values/dev/values.yaml
extraEnv:
  - name: CLAUDE_CODE_OAUTH_TOKEN
    valueFrom:
      secretKeyRef: {name: dev-claude, key: token}
```

A GitHub token for `gh` goes the same way (`GH_TOKEN`), or through the console's
[git accounts](#git-accounts), which keep several.

### Git accounts

The console's *Git accounts* page holds the accounts git and the forge CLIs use over HTTPS, on
GitHub, GitLab, Gitea and Forgejo, bots included, and picks one per host, organization or
repository ([design](orca-server-image.md#git-accounts)):

- **Sign-in**: GitHub with a link and a code (`gh auth login`), GitLab with a link and a code
  (`glab auth login --device`, GitLab 17.9 or later) or a token, Gitea and Forgejo with a token
  pasted in the page. *Remove* signs the account out of its CLI and deletes its token.
- **Tokens**: where their CLI keeps them (`~/.config/gh`, `~/.config/glab-cli`, plain files with
  mode 0600: there is no keyring in the container); gh holds several accounts per host, glab one.
  The tokens no CLI can give back next to another account of the same host (a second GitLab
  account, Gitea and Forgejo, which tea cannot give back per account) are kept in
  `~/.config/orca-git/tokens/`, mode 0600. A GitHub account added after another does not become
  gh's active account: the agents' `gh` and Orca's pull request panel keep the first one.
- **Rules** (`~/.config/orca-git/accounts.json`): a URL prefix (`https://github.com/`,
  `https://github.com/acme-bots/`, `https://gitlab.example.com/team/repo`) names the account, and
  optionally the commit author (`includeIf "hasconfig:remote.*.url:<prefix>/**"`). The longest
  prefix wins, on a path boundary and without regard to case (the author's `includeIf` does
  regard it: write the prefix as the remotes do). The console writes git's settings into
  `~/.config/orca-git/gitconfig`, included from the end of `~/.gitconfig` (moved back there at
  each change, so that it comes after what gh, glab or `git config --global` add): for each host
  with a rule, the image's `orca-git-credential` is its only credential helper, with
  `credential.useHttpPath`. A URL of that host no rule covers gets no credentials; a covered URL
  whose token cannot be read stops git, rather than trying another account. A host without rules
  keeps gh's or glab's own helper (set up at their sign-in), with their active account.
- **Forge CLIs**: gh, glab and tea are installed into the home from the image's catalog
  ([`forge-clis.json`](../images/orca/console/forge-clis.json)), pinned by version and SHA-256 per
  architecture; a checksum mismatch installs nothing. gh and glab go to `~/.local/bin`, first in
  the agents' `PATH`; tea goes to `~/.local/share/orca-git/bin/tea`, run by the image's `tea`
  wrapper, which adds the factory forge's login. The image has none of its own.
- **The factory's forge** is not on this page: its token stays in the secret store, given to git
  for the forge's Service only ([the forge](#the-forge)), never written to the home. The console refuses its host, and
  the helper never answers for it.

**No other factory credential**: the pod mounts no Kubernetes token
(`automountServiceAccountToken: false`). The agents keep what Orca has today: Dev's forge token, and
the read-only kubeconfig of [agent-reader](agent-reader.md#agents-outside-the-cluster), if the
instance gives it to them as before. Their gateway to the factory comes later.

## The forge

Orca reaches the forge through its Service in the cluster (`forge.url`,
`http://forgejo-http.forgejo.svc.cluster.local:3000`), not through its external address: no
dependency on the outside path, no pinned certificate.

- **Orca's forge integration** (pull requests of a branch, their checks): `ORCA_GITEA_API_BASE_URL`
  (`<forge.url>/api/v1`) and `ORCA_GITEA_TOKEN` (Dev's token), in the environment of the runtime,
  where the server reads them. Orca removes `ORCA_GITEA_TOKEN` from the environment of the
  terminals and agents it starts ([tested](orca-server-image.md#orcas-own-forge-integrations)): git
  cannot read it there.
- **git**: the runtime and the console mount the key `token` of `forge.tokenSecret` read-only at
  `/run/secrets/orca-forge/token` (a Secret volume: in memory, owned by root, mode 0440 for the
  pod's group, the runtime's user, only). A credential helper set in the environment
  (`GIT_CONFIG_*`), the image's `orca-forge-file-credential`, reads that file at each use and gives
  the token to the forge's Service only, as the account `forge.username` (`dev`): git picks up a
  rotated token without a restart (Orca's forge integration, which reads the environment, only
  after the pod restarts). A missing, empty or malformed file gives git no password and a
  warning (`orca-forge-file-credential: ...`), never the token. The token is never written to the
  home, and another helper (a credential store a login set up) is dropped for that address, so it
  cannot keep it. With `forge.externalURL` (the instance's `https://<forge host>`), git rewrites
  that address to the Service (`url.<Service>.insteadOf`): remotes cloned with the external address
  keep working. The traffic stays in the cluster, in clear HTTP to Forgejo's pod.
- The chart's helper is in the image from v0.21.1: run the chart with an image of the same release
  or later. Before it (v0.21.0), git's helper read `ORCA_GITEA_TOKEN`, which Orca's terminals do not
  have, and `git clone` of a forge repository failed with *Credentials are incorrect or have
  expired*.
- Links Orca shows keep the forge's external address (Forgejo's `ROOT_URL`), for the owner's browser.

An instance whose Forgejo is not the `forgejo` Application sets `forge.url`; `forge.enabled: false`
leaves the forge out.

## Access

There is **no browser client**: the Orca Server package has none (`webClientUrl` is null), so the
runtime has no Ingress; the desktop app and Orca Mobile pair on the LAN or VPN. Orca's browser
panes do not run on the server either; a web app an agent runs is seen through the preview.

Every host is set by the instance, and each goes behind **Cloudflare Access** (the same single
sign-on as the forge, [single sign-on](single-sign-on.md)): one self-hosted Access application per
host, with the owner's Allow policy. With `ingress.enabled`, each part whose host is set gets its
Ingress, with a Let's Encrypt certificate when the instance runs cert-manager
([certificates](certificates.md)):

```yaml
# <infra>/values/dev/values.yaml
ingress:
  enabled: true
  hosts:
    console: orca-console.example.com  # the console: its Access application's AUD in the store
    preview: orca-preview.example.com  # it does not authenticate: Access is its only gate
runtime:
  pairingAddress: orca.vpn.example.com # what the native clients dial (LAN or VPN)
```

The values of the former image's browser client, `ingress.hosts.runtime` and
`runtime.publicAddress`, and its `shmSize`, are refused: remove them
([migration](#migration-to-the-orca-server-image)).

- **The native clients** (desktop app, Orca Mobile) dial `runtime.pairingAddress` (required), a LAN
  or VPN address, never published on the internet. To reach the runtime there, the instance
  turns on `pairingService` (a `LoadBalancer`, or a `NodePort` with its `nodePort`, on the
  runtime's port only; `loadBalancerSourceRanges` limits who connects), or routes its own way.
  The address may carry a port (`host:port`, `[IPv6]:port`) or be a URL (`ws://host:port`, which
  must carry its port): it is then kept as is. Without one, the chart adds the pairing Service's port (the node port of a
  `NodePort`; the runtime's port without the Service), and brackets an IPv6 address; the port is
  never added twice. The runtime and the console get that same address, so the links from the
  console, from `orca-pair` in an Orca terminal or through `kubectl exec` all carry it. A pairing
  link grants full access to the runtime: treat it as a password.
- **The console** checks the Access token itself (`Cf-Access-Jwt-Assertion`): reached without it,
  it answers `401`; without its team domain and AUD, `503`. The proxy keeps the `Host` header, which
  its same-origin check compares.
- **The preview** forwards to port 8080 in the pod, WebSockets included; with no dev server there,
  `502`. Dev servers that check the `Host` header need the preview host allowed (Vite's
  `server.allowedHosts`, Django's `ALLOWED_HOSTS`).

`runtime.extraArgs` adds flags to `orca-ide serve`: the runtime accepts localhost, LAN and private
addresses and refuses other public ones; `--allow-public` is needed only if the runtime's log shows
refused connections.

## Resources

Several agents work at once in the one pod: each Claude Code session, its tools and the builds it
runs take memory. The defaults (runtime: 2 CPUs and 8 GiB requested, 16 GiB limit; no CPU limit)
fit a few agents; the instance sizes them for its own work in `runtime.resources`, for example
about 1 to 2 GiB per agent working at once, plus the heaviest build or test run an agent starts. An
agent that goes over the limit gets the whole pod restarted (`OOMKilled`): the limit is the
largest load the node can give it, not the average. The console and the preview need little; the console's limit (2 GiB) leaves room for the agents'
installers it runs on a click ([agents](#agents)).

## Pod Security

The pod meets Pod Security **`restricted`**, which its namespace enforces: non-root (UID 1000),
`RuntimeDefault` seccomp, no privilege escalation, every capability dropped, no Kubernetes token,
no host namespace or path. Orca Server runs no Chromium, so no sandbox setting is needed. One
consequence:

- The preview's Caddy gets `NET_BIND_SERVICE` back, the one capability `restricted` allows: its
  binary carries that file capability, and cannot run without it in the container's bounding set.

## Backup

The home is backed up nightly by K8up, like every service ([backups](backup.md)), with
[`values/dev/backup.yaml`](../values/dev/backup.yaml): `applications.dev.backup: true` adds it.

**What is copied**: a `tar` of the home, printed by
[`home-tar.sh`](../charts/dev/files/home-tar.sh), the backup command K8up runs in the runtime's
container (`k8up.io/backupcommand`) and streams into restic as one file, `/dev-runtime.tar`;
uncompressed, so restic deduplicates it from one night to the next. Not the volume as files: K8up's
own pods run as another user, which cannot read the home's private files (the git key, the logins,
mode 0600). Orca keeps running: a file that changes while it is read is copied as `tar` found it
(a live home: a worktree in the middle of a write comes back as it was then, git's objects do not
change once written). Left out: the caches the agents rebuild, `./.cache`, every `node_modules`, and
every directory with a `CACHEDIR.TAG` (Cargo's `target/`); `homeBackup.excludes`, in the instance's
`dev/values.yaml`, changes the list. A file the script cannot read fails the backup (`K8upJobFailed`).

**Its repository**: its own R2 bucket and token, as [backups](backup.md#turn-it-on-in-an-instance)
describes, under the store keys `DEV_BACKUP_S3_ENDPOINT`, `DEV_BACKUP_S3_BUCKET`,
`DEV_BACKUP_ACCESS_KEY_ID`, `DEV_BACKUP_SECRET_ACCESS_KEY` and `DEV_BACKUP_RESTIC_PASSWORD`
(generated, `openssl rand -hex 32`; copy it in the password manager: without it, no snapshot can be
read), in the store `backup.store` of the app of apps (`platform`), whose `conditions` must list
the namespace `dev`. No command writes them yet: the owner puts them in the store by hand.

There is no copy before an upgrade (`preUpgrade`): an Orca upgrade does not migrate the home in a
way a nightly snapshot does not cover, and a full copy before each new image would be long.

A backup now, and the snapshots: [backups](backup.md#a-backup-now)
(`backup-now.sh dev dev`, `kubectl -n dev get snapshots.k8up.io`).

## Restore

Inside the cluster, next to the volume, by hand; it replaces the whole home with a snapshot and
loses what Dev did since. Tried once when the backup is turned on.

1. **Stop Dev**, with Argo CD's automatic sync held so that it does not start it again
   ([automatic sync held](backup.md#automatic-sync-held)):

   ```sh
   technocomplex shell /run/technocomplex/ai-factory/scripts/backup/sync-hold.sh hold dev
   kubectl -n dev scale deployment dev --replicas 0
   kubectl -n dev wait --for=delete pod -l app.kubernetes.io/name=dev --timeout 5m
   ```

2. **Pick the snapshot**: `kubectl -n dev get snapshots.k8up.io`, or `latest`.
3. **Run the restore Job**, at Pod Security `restricted`, as Orca's user, with restic's image and
   the Secret `k8up-repo`. It extracts the snapshot into `.restore` on the volume first, and only
   when the whole snapshot came out, moves the current home aside into `.pre-restore` and the
   restored one in its place (the volume needs room for both: delete `.pre-restore` once Dev is
   checked):

   ```sh
   SNAPSHOT=latest   # or an ID
   kubectl -n dev apply -f - <<EOF
   apiVersion: batch/v1
   kind: Job
   metadata:
     name: dev-restore
   spec:
     backoffLimit: 0
     template:
       spec:
         restartPolicy: Never
         automountServiceAccountToken: false
         securityContext:
           runAsNonRoot: true
           runAsUser: 1000
           runAsGroup: 1000
           seccompProfile: {type: RuntimeDefault}
         containers:
           - name: restore
             image: docker.io/restic/restic:0.20.0
             command: [/bin/sh, -c]
             args:
               - |
                 set -eu
                 export RESTIC_REPOSITORY="s3:\${S3_ENDPOINT%/}/\${S3_BUCKET}"
                 cd /home-volume
                 rm -rf .restore && mkdir .restore
                 rm -f /tmp/dump-failed
                 { restic dump --host dev "$SNAPSHOT" /dev-runtime.tar || touch /tmp/dump-failed; } | tar -x -f - -C .restore
                 [ ! -e /tmp/dump-failed ] || { echo "restic dump failed: the home is unchanged"; exit 1; }
                 [ -d .restore/.config ] || { echo "the snapshot holds no home: the home is unchanged"; exit 1; }
                 rm -rf .pre-restore && mkdir .pre-restore
                 for f in .[!.]* ..?* *; do
                   case \$f in .restore|.pre-restore|lost+found) ;; *) [ ! -e "\$f" ] || mv "\$f" .pre-restore/ ;; esac
                 done
                 for f in .restore/.[!.]* .restore/..?* .restore/*; do [ ! -e "\$f" ] || mv "\$f" .; done
                 rmdir .restore
                 echo "Home restored from snapshot $SNAPSHOT; the former home is in .pre-restore"
             envFrom:
               - secretRef: {name: k8up-repo}
             env:
               - {name: AWS_DEFAULT_REGION, value: auto}
               - {name: HOME, value: /tmp}
               - {name: RESTIC_CACHE_DIR, value: /tmp/cache}
             securityContext:
               allowPrivilegeEscalation: false
               readOnlyRootFilesystem: true
               capabilities: {drop: [ALL]}
             volumeMounts:
               - {name: home, mountPath: /home-volume}
               - {name: tmp, mountPath: /tmp}
         volumes:
           - name: home
             persistentVolumeClaim: {claimName: dev-home}
           - name: tmp
             emptyDir: {sizeLimit: 2Gi}
   EOF
   # Until it succeeds or fails, then its log.
   until [ -n "$(kubectl -n dev get job dev-restore -o jsonpath='{.status.succeeded}{.status.failed}')" ]; do sleep 10; done
   kubectl -n dev logs job/dev-restore
   ```

   On a failure, the home is unchanged until the line `Home restored`: read the log, fix the cause,
   delete the Job and run it again.
4. **Start Dev**: `kubectl -n dev delete job dev-restore`, then
   `technocomplex shell /run/technocomplex/ai-factory/scripts/backup/sync-hold.sh release dev`
   (Argo CD scales it back to one). Check that the console lists the paired devices, that the
   projects and their worktrees are there, and that an agent starts; check
   [Orca's version](#orcas-version): *Update <server> automatically* still off (a snapshot taken
   before it was turned off brings it back on), the running version the image's, no
   `~/.config/orca/.orca-remote/`; then `rm -rf .pre-restore` from a terminal in Orca, in the home.

What comes back: everything in the home but the caches left out (the agents rebuild them). Paired
devices keep working (their records are in Orca's state); the agents and their logins, the forge
CLIs' logins, the machine ID (so Orca's saved credentials open) and the git SSH key come back with
it.

## Turn it on in an instance

1. **Images**: a factory release that publishes Dev's images; the instance's `dev/values.yaml`
   names them ([images](#images)), with its pairing address, hosts and resources.
2. **Secrets**: the store `dev` in the instance's `secret-stores` values, readable by the namespace
   `dev` only; its keys ([secrets](#secrets)): Dev's forge token (already there if
   `technocomplex forge-accounts` issued it) and the console's Access settings.
3. **Cloudflare Access**: one self-hosted application per host, the owner's Allow policy; the
   console's AUD into the store.
4. **The home**: moved in from the former host, if any ([the home](#the-home)), Dev stopped there.
5. **Turn it on**: `applications.dev.enabled=true` on the root application (keep its release name,
   `dev`: the backup selects the pod by it). Dev syncs in the agents'
   wave, after the forge.
6. **Backup**: its bucket and keys in the store, then `applications.dev.backup=true` (with
   `applications.k8up.enabled`); a backup now, then the restore, tried once ([restore](#restore)).
7. **Pair** the clients again from the console, and point the remotes at the forge (or set
   `forge.externalURL`).
8. **Orca's version and the agents**: turn *Update <server> automatically* off right after the
   first start and check it ([Orca's version](#orcas-version)); switch *Settings → Agents →
   Auto-update* to reminders on each paired desktop; install the agents and the forge CLIs from the
   console ([agents](#agents), [git accounts](#git-accounts)).

## Migration to the Orca Server image

From an image built on Orca's desktop AppImage (up to the release before the Orca Server image) to
the Orca Server image ([design](orca-server-image.md#migration-from-todays-image)). Once, in this
order, with the factory release that publishes `orca` and `orca-dev`:

1. **Before**, still on the AppImage image (with the console's *Agents* and *Git accounts* pages,
   already deployed):
   - install the agents wanted from the console's *Agents* card (Claude Code at the latest, or at
     the image's version), and gh and tea from *Git accounts → Forge CLIs*: the new image has none
     of its own;
   - on **each paired desktop**, switch *Settings → Agents → Auto-update* to reminders;
   - check that a backup ran (`kubectl -n dev get snapshots.k8up.io`);
   - from a terminal in Orca, **copy today's machine ID onto the volume**, so that Orca's saved
     credentials keep opening: `cat /etc/machine-id > ~/.config/orca-machine-id`;
   - check that `~/.config/orca/.orca-remote/` **does not exist** (`ls -d ~/.config/orca/.orca-remote`
     answers "No such file"): if it does, Orca would keep booting the newer copy in it after the
     migration; delete it with Dev stopped, or bump the image past its version.
2. **Deploy**, in the private infra repository's `dev/values.yaml`, with the new release's tag:
   `images.runtime.repository` to `.../orca-dev` (the factory's Dev), and remove
   `ingress.hosts.runtime`, `runtime.publicAddress` and `shmSize` (the chart refuses them). The home
   is unchanged: Orca's state, pairings, projects and worktrees stay.
3. **Machine ID**: the entrypoint finds the ID copied in step 1 and keeps it. Check that
   `cat /etc/machine-id` in an Orca terminal prints the same value as before, and that a saved
   integration or MCP sign-in still opens.
4. **Orca's updates**, right after the first start: in the desktop app, *Settings → General →
   Updates*, select the server, turn *Update <server> automatically* off. Restart Dev
   (`kubectl -n dev rollout restart deployment dev`), then check the setting is still off, the
   running version is the image's (`orca-ide status --json | jq -r .result.runtime.appVersion` in
   an Orca terminal, or *Settings → Remote hosts*), `command -v orca-ide` is
   `/opt/orca-server/bin/orca-ide` (no copy of the former image's left in `~/.local/bin`), and
   `~/.config/orca/.orca-remote/` does not exist ([Orca's version](#orcas-version)). Check *Settings → Agents → Auto-update* is still on
   reminders.
5. **Agents**: the image's Claude Code (`/usr/local/bin/claude`) is gone; the one installed in step
   1 takes over, with its login in `~/.claude`. Check the console's *Agents* card lists every agent
   at its version, and that an agent starts.
6. **Forge CLIs**: gh and tea from step 1 take over, with their logins in `~/.config`; the image's
   `tea` wrapper runs the tea in the home. Check `tea login list` and `gh auth status`.
7. **Pairing**: paired desktops and phones keep working (their records are in Orca's state). The
   browser client's pairing stops: revoke it in the console's *Paired devices*.
8. **Cloudflare Access**: delete the runtime host's Access application and its DNS record, in the
   private infra repository and at Cloudflare.
9. **cro-magnon#144** (the browser client's terminal) is moot without a browser client: close it.

**Rollback**: the previous factory release as a whole (its chart and its image tag, with the
instance's previous values: the runtime's Ingress and public address come back with them). The home
is compatible both ways (the agents installed in the home come first in the `PATH`). Check the
running version after a rollback: an update someone clicked in `.orca-remote/` would keep booting.
Orca's state is not migrated back: roll back soon, or from the nightly backup ([restore](#restore)).

## Turn it off

`applications.dev.enabled=false`. The Application has no `pruneOnDisable`: its resources keep
running, and the home's claim is kept even when they are deleted (`helm.sh/resource-policy: keep`,
and Argo CD's `Prune=false,Delete=false`).
To stop Dev, delete its Deployment by hand once the Application is gone; delete the claim only
after its last snapshot is checked.

## Tests

On pull requests, with no cluster: [`test/dev/check.sh`](../test/dev/check.sh) (workflow `dev`):
the Application off by default and not rendered, turned on with its chart, namespace
`restricted`, wave after the forge, no finalizer, its ExternalSecrets and its backup; the chart
rendered and validated with the factory's defaults and an instance's values, and refused without
its images, with `latest`, or without a pairing address, and with the former browser client's
values (the runtime's Ingress, `runtime.publicAddress`, `shmSize`); the console's image, the parts
turned off, one Ingress per host and none for the runtime, no public address, shared memory or
Chromium setting, the pairing address, the forge's Service; Pod Security `restricted` on every
render with the Kyverno CLI; every Secret the pod reads written by an
ExternalSecret; the forge's Secret mounted read-only (0440, the pod's group) by the runtime and the
console; git run with the pod's environment and the image's helper, without `ORCA_GITEA_TOKEN`
(Dev's token read from the Secret's file, for the forge's Service only, never stored, no password
and no token shown when the file is missing or malformed, the external address rewritten); the backup command in a container that mounts it, the
Schedule selecting the pod, and the script run on a home (the caches left out, `tar`'s
file-changed status accepted, its errors not). [`test/bootstrap/render.sh`](../test/bootstrap/render.sh)
renders it with the other Applications, with and without its backup.

The images ([`dev-images`](../.forgejo/workflows/dev-images.yaml)): Orca pinned by version and
SHA-256 and nothing else downloaded, no agent, forge CLI or former update switch in the
Dockerfile; both targets built and smoke-tested with Docker
([`smoke-test.sh`](../images/orca/smoke-test.sh)): the runtime healthy, the version the running
server reports equal to the pinned one, git set up as the chart does getting a random token from a
read-only Secret-like file (0440, root and group 1000) for the forge's URL only, never printed, no
desktop library, the console up, `/etc/machine-id` on the home, the C toolchain in `orca-dev` only,
the image's size printed.

On the cluster, by hand: after a new image or Orca version, `git clone` of a forge repository from
a terminal of Orca (Orca filters its terminals' environment, which no test above goes through); the
restore, tried once when the backup is turned on; once, after the
[migration](#migration-to-the-orca-server-image): the server's update setting still off after a
restart, the running version the image's, saved credentials still open, paired devices still
working.
