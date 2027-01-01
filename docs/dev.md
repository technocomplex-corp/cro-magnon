# Dev in the cluster

Dev, the factory's builder agent, is the [Orca](https://github.com/stablyai/orca) server
(`orca-ide serve`) with Claude Code agents ([Ops and Dev agents](product-spec.md#ops-and-dev-agents)).
The `dev` component ([`charts/dev`](../charts/dev/)) runs it in the cluster, deployed by Argo CD
like the other components, with its operator console and its preview proxy. It is off by default.

It is the direct target of the move of Dev into the factory (transformation 003): until an
instance turns it on, Dev keeps running outside the cluster, as the
[build plan](product-spec.md#build-plan) of v1 has it. Its images are built and published by the
factory ([images](#images)).

| Part | Container | Port | Role |
| --- | --- | --- | --- |
| Runtime | `runtime` | 6768 | `orca-ide serve` and its web client: the desktop app, the browser and Orca Mobile pair to it; the agents run in it |
| Console | `console` | 8093 | Pairing links, paired devices, [git accounts](#git-accounts) and the forge CLIs, the git SSH key, Claude Code's version, the [agents](#agents) installed in the home; checks the Cloudflare Access token of every request itself |
| Preview | `preview` | 8094 | Caddy, in front of whatever an agent runs on port 8080 in the pod: a web app seen from a browser; it does not authenticate |

The three containers share one pod, as they shared one host before: one network (a dev server on
`localhost` is reachable by the preview), one home volume, and one process namespace (the pod's
pause process is PID 1 and reaps what the agents leave behind, as Docker's `init` did).

| Resource | Role |
| --- | --- |
| Deployment `dev` | The pod, one replica, replaced with `Recreate` (its volume is `ReadWriteOnce`) |
| PersistentVolumeClaim `dev-home` | Orca's home ([below](#the-home)); kept when the release or the Application is deleted, never pruned by Argo CD (`Prune=false,Delete=false`) |
| Service `dev` | The three ports, for the Ingresses |
| Ingresses `dev-runtime`, `dev-console`, `dev-preview` | One per host the instance sets ([access](#access)) |
| Service `dev-pairing` (optional) | The runtime only, for the native clients ([access](#access)) |
| ConfigMap `dev-backup-script` | The home's backup command ([backup](#backup)) |

The namespace `dev` enforces Pod Security `restricted`.

## Images

Built and published to the forge's registry by the factory with each release (one image for the
runtime and the console, [`images/orca`](../images/orca/), one for the preview proxy,
[`images/orca-preview`](../images/orca-preview/)): a release tag `v<version>` publishes
`<forge domain>/<organization>/orca:<version>` and `.../orca-preview:<version>`
([images](../images/README.md)). Orca's and Claude Code's versions are pinned with their SHA-256 (the
build fails on a mismatch) and their update paths blocked; [bump them](../images/orca/README.md#bump-orca-or-claude-code)
in a pull request, which builds and smoke-tests the images. The chart takes them from the instance's
values, with no default, since the registry is the instance's:

```yaml
# <infra>/values/dev/values.yaml
images:
  runtime:
    repository: forge.example.com/example-org/orca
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
The render fails without a repository or a tag, or with `latest`. An Orca or Claude Code upgrade
is a new tag here; Claude Code can still be overridden from inside, in `~/.local/bin` on the home
volume, as before.

### Agents

The console's *Agents* card installs Claude Code, Codex, OpenCode, Gemini CLI and Mistral Vibe in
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
the latest channel, which turns Codex's own updates back on. `DISABLE_UPDATES` is not set by the
chart (it would block `claude install`, which Claude Code's installer runs); today's image sets it
for its own Claude Code, and the console runs the installers without it. The backup leaves every
`node_modules` out: after a [restore](#restore), install Gemini CLI again from the console.

## The home

One volume, mounted at the image's home (`home.path`, `/srv/orca`, which the image's
`/etc/passwd` names), holds everything Orca owns: the projects and their worktrees, Orca's state
and chats, the agents' memory, the toolchains installed in `$HOME`, Claude Code's login
(`~/.claude`), the forge CLIs and their logins, the console's [git accounts](#git-accounts)
(`~/.config/orca-git`), and the git SSH identity (`~/.ssh`, generated at the first start).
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
| `FORGE_DEV_TOKEN` | `dev-forge`, key `token` | Dev's forge token ([forge.md](forge.md#tokens)): Orca's forge integration and git. Required: the pod waits for it |
| `DEV_CONSOLE_CF_ACCESS_TEAM_DOMAIN` | `dev-console`, key `team-domain` | The console's Cloudflare Access team domain, `https://<team>.cloudflareaccess.com` |
| `DEV_CONSOLE_CF_ACCESS_AUD` | `dev-console`, key `aud` | The audience (AUD) tag of the console's Access application. Required with the console: the pod waits for them, which the console reads at its start only |

**Claude Code's login stays on the volume**, as before: sign in once from a terminal in Orca
(`claude`, then the login link). An instance that prefers a token in the store adds it itself: an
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
  wrapper, which adds the factory forge's login (and falls back to the image's tea while it has
  one).
- **The factory's forge** is not on this page: its token stays in the secret store, given to git
  for the forge's Service only (above), never written to disk. The console refuses its host, and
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
  (`<forge.url>/api/v1`) and `ORCA_GITEA_TOKEN` (Dev's token).
- **git**: a credential helper, in the environment (`GIT_CONFIG_*`), gives Dev's token to the
  forge's Service only, as the account `forge.username` (`dev`); the token is never written to
  disk, and another helper (a credential store a login set up) is dropped for that address, so it
  cannot keep it. With `forge.externalURL` (the instance's `https://<forge host>`), git rewrites
  that address to the Service (`url.<Service>.insteadOf`): remotes cloned with the external address
  keep working. The traffic stays in the cluster, in clear HTTP to Forgejo's pod.
- Links Orca shows keep the forge's external address (Forgejo's `ROOT_URL`), for the owner's browser.

An instance whose Forgejo is not the `forgejo` Application sets `forge.url`; `forge.enabled: false`
leaves the forge out.

## Access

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
    runtime: orca.example.com          # the browser client (WebSockets)
    console: orca-console.example.com  # the console: its Access application's AUD in the store
    preview: orca-preview.example.com  # it does not authenticate: Access is its only gate
runtime:
  pairingAddress: orca.vpn.example.com # what the native clients dial (LAN or VPN)
  # publicAddress: https://orca.example.com   # default: https://<hosts.runtime>
```

- **The browser client** pairs against `wss://<runtime host>` (`runtime.publicAddress`, by default
  `https://<ingress.hosts.runtime>`).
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
addresses and refuses other public ones; the Ingress controller's pod address is private, so
`--allow-public` is needed only if the runtime's log shows refused connections.

## Resources

Several agents work at once in the one pod: each Claude Code session, its tools and the builds it
runs take memory. The defaults (runtime: 2 CPUs and 8 GiB requested, 16 GiB limit; no CPU limit)
fit a few agents; the instance sizes them for its own work in `runtime.resources`, for example
about 1 to 2 GiB per agent working at once, plus the heaviest build or test run an agent starts. An
agent that goes over the limit gets the whole pod restarted (`OOMKilled`): the limit is the
largest load the node can give it, not the average. `shmSize` (1 GiB) is Chromium's shared memory.
The console and the preview need little; the console's limit (2 GiB) leaves room for the agents'
installers it runs on a click ([agents](#agents)).

## Pod Security

The pod meets Pod Security **`restricted`**, which its namespace enforces: non-root (UID 1000),
`RuntimeDefault` seccomp, no privilege escalation, every capability dropped, no Kubernetes token,
no host namespace or path. Two consequences, both as on the former host:

- Chromium's sandbox is off (`ORCA_NO_SANDBOX`): it needs user namespaces or a setuid helper, which
  `restricted` forbids; the pod is the boundary.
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
   projects and their worktrees are there, and that an agent starts; then
   `rm -rf .pre-restore` from a terminal in Orca, in the home.

What comes back: everything in the home but the caches left out (the agents rebuild them). Paired
devices keep working (their records are in Orca's state); Claude Code's and gh's logins, and the git
SSH key, come back with it.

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
its images, with `latest`, or without a pairing address; the console's image, the parts turned off,
one Ingress per host, the public and pairing addresses, the forge's Service; Pod Security
`restricted` on every render with the Kyverno CLI; every Secret the pod reads written by an
ExternalSecret; git run with the pod's environment (Dev's token for the forge's Service only, never
stored, the external address rewritten); the backup command in a container that mounts it, the
Schedule selecting the pod, and the script run on a home (the caches left out, `tar`'s
file-changed status accepted, its errors not). [`test/bootstrap/render.sh`](../test/bootstrap/render.sh)
renders it with the other Applications, with and without its backup.

On the cluster, by hand: the restore, tried once when the backup is turned on.
