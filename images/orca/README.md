# images/orca

Dev's runtime image ([docs/dev.md](../../docs/dev.md#images)): the [Orca](https://github.com/stablyai/orca)
server (`orca-ide serve`) from Orca's official **Orca Server** package, and the operator console,
the same image with another command (`python3 /opt/orca-console/app.py`). Its preview proxy is
[`images/orca-preview`](../orca-preview/). Design: [docs/orca-server-image.md](../../docs/orca-server-image.md).
It takes over the owner's former Orca deployment (orca-deploy); see [NOTICE](NOTICE).

Two targets of the same [`Dockerfile`](Dockerfile), both published:

| Target | Image | Content |
| --- | --- | --- |
| `orca` (the default) | `<forge domain>/<organization>/orca` | Ubuntu 24.04 (pinned by digest), Orca Server in `/opt/orca-server` (`orca-ide` on the `PATH`), git, openssh-client, ca-certificates, curl, xz-utils, unzip, python3, bash, less, procps, jq, the console and the scripts below |
| `orca-dev` ([`TARGETS`](TARGETS)) | `<forge domain>/<organization>/orca-dev` | The same, plus `build-essential` and `zlib1g-dev`: the factory's Dev builds code |

No agent, no forge CLI, no browser client and no desktop library: the console installs the agents
and gh, glab and tea into the home, on demand ([agents](../../docs/dev.md#agents),
[git accounts](../../docs/dev.md#git-accounts)).

| Path | Role |
| --- | --- |
| [`Dockerfile`](Dockerfile) | The Orca Server tarball, pinned and checked, unpacked into `/opt/orca-server`; the light runtime; the `orca-dev` target |
| [`TARGETS`](TARGETS) | The targets published next to the default one ([`scripts/ci/publish-image.sh`](../../scripts/ci/publish-image.sh)) |
| [`docker/`](docker/) | The entrypoint (the machine ID on the home, git over SSH, the pairing address, `orca-ide serve`), the health check, `orca-pair`, the `tea` wrapper, `orca-forge-file-credential` (`charts/dev`'s git credential helper for the forge: the token from the pod's Secret volume), and the optional self-hosted forge and kubeconfig helpers (`ORCA_FORGE_HOST`, the Infisical identity: unused by `charts/dev`) |
| [`console/`](console/) | The operator console (Python, stdlib only) and its tests; `agents.py`, its *Agents* card ([docs/dev.md](../../docs/dev.md#agents)); `gitaccounts.py`, its Git accounts page, with `orca-git-credential` (installed as `/usr/local/bin/orca-git-credential`) and `forge-clis.json`, the catalog of the forge CLIs it installs |
| [`smoke-test.sh`](smoke-test.sh) | `smoke-test.sh IMAGE [orca\|orca-dev]`: starts the image as `charts/dev` runs it; the runtime's health check, the running version, git's forge token from the Secret's file, no desktop library, the machine ID, the toolchain, the console; prints the image's size |
| [`bump.sh`](bump.sh) | Pins a new Orca release with its checksums |

**Published with each factory release**: no `VERSION` file here, so the
[`images`](../../.forgejo/workflows/images.yaml) workflow builds both targets on a release tag
`v<version>` and pushes `<forge domain>/<organization>/orca:<version>` and `.../orca-dev:<version>`,
each after its smoke test; a published tag is never rebuilt. The
[`dev-images`](../../.forgejo/workflows/dev-images.yaml) workflow builds and smoke-tests both on
every pull request that touches them. An instance takes the release's tag in its `dev/values.yaml`
([docs/dev.md](../../docs/dev.md#images)).

**Pinned, and checked**: Orca is pinned by version (`ORCA_VERSION`) and by the SHA-256 of each
architecture's `orca-server-linux-<arch>.tar.gz` (`ORCA_SERVER_SHA256_*`, from the release's
`orca-server-sha256sums.txt`); the build fails on a mismatch or a missing checksum, and checks that
the tarball is that version. It is the image's only download. Only `linux/amd64` is built (the
nodes' architecture); the `arm64` checksum keeps an `arm64` build possible.

**Orca's own updates off**: Orca Server updates itself by default, into the home. Its setting
*Update <server> automatically*, turned off once from the desktop app, stops it; it lives in the
home and holds across restarts and new images ([Orca's version](../../docs/dev.md#orcas-version)).
An Orca upgrade is a new image. `orca-ide serve` runs without `--supervise`: Kubernetes restarts
the container.

**The machine ID follows the home**: `/etc/machine-id` links to `<home>/.config/orca-machine-id`,
which the entrypoint writes once, with a random ID, when it is missing. Orca Server mixes it into
the key of the credentials it saves, so a new image keeps opening them.

## Bump Orca

In a pull request, one per upgrade:

```sh
images/orca/bump.sh orca              # Orca's latest release (or: images/orca/bump.sh orca v1.4.330)
```

The script reads the release's `orca-server-sha256sums.txt` and rewrites the version and both
checksums in the `Dockerfile`. Check the release notes, open the pull request: `dev-images` builds
both images, which verify the checksum, and smoke-tests them (the running server reports the pinned
version). Once merged, the next factory release publishes them, and the instance moves to that
release's tag. The base image's digest is Renovate's.

## The forge CLIs' catalog

The console installs gh, glab and tea into the home from
[`console/forge-clis.json`](console/forge-clis.json) ([git accounts](../../docs/dev.md#git-accounts)):
per CLI, its `version`, the download `url` (`{version}` and `{arch}`, `amd64` or `arm64`, filled
in), the archive's `member` holding the binary (none for tea, a bare binary), the `sha256` of each
architecture's download, and where it goes (`dest`). A bump changes the version and both checksums, from the publisher's list:
`gh_<version>_checksums.txt` on gh's release, `checksums.txt` on glab's
(`https://gitlab.com/gitlab-org/cli/-/releases/v<version>/downloads/checksums.txt`), and the
`.sha256` file next to each tea binary. The console refuses an install whose checksum differs.
