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
  | bash -s -- --instance-file ~/src/<instance-repo>/factory.yaml --context <context>
```

The options are optional: they only fill the config file the installer writes when there is none
(see [Configuration](#configuration)). Then, from any directory:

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

| Key | Option | Default |
| --- | --- | --- |
| `instance.file` | `--instance-file PATH` | none: `instance.repositories` is used |
| `instance.repositories` | `--instance-repository URL`, repeated; replaces the whole list | none |
| `kubeconfig` | `--kubeconfig PATH` | the first file of `$KUBECONFIG`, else `~/.kube/config` |
| `context` | `--context NAME` | the kubeconfig's current context |
| (the file itself) | `--config PATH` | `${XDG_CONFIG_HOME:-~/.config}/technocomplex/config.yaml`, when it exists |

An option wins over the config file, and the config file over the defaults, so the command runs
with no config file at all when the options give what it needs. In the config file, `~` is your
home directory and a relative path is relative to the config file's directory; in an option, a
relative path is relative to the current directory. Unknown keys and wrong types are errors. The
kubeconfig must embed its certificates and keys (the usual case): only the kubeconfig file itself
is mounted in the toolbox.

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
| `technocomplex shell [CMD...]` | A shell in the toolbox, or CMD run in it, for debugging: the current directory is mounted read-write, the kubeconfig read-only |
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

## Toolbox

Every tool (kubectl, helm, yq, git, sops, age) runs in the toolbox image,
[`technocomplex/toolbox/Dockerfile`](../technocomplex/toolbox/Dockerfile), built locally on first
use and never pushed to a registry. Its tag is a hash of `technocomplex/toolbox/`, so a change
there rebuilds it. It runs as your user, with the host network (LAN and VPN routes), no
capabilities, and only the paths a command needs mounted, at the same path as on the host.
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

```sh
test/install/factory.sh
test/technocomplex/command.sh
```

To try `install` on a real cluster, start with `technocomplex install --dry-run`.
