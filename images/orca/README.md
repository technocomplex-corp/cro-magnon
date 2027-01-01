# images/orca

Dev's runtime image ([docs/dev.md](../../docs/dev.md#images)): the [Orca](https://github.com/stablyai/orca)
server (`orca-ide serve`) with Claude Code, and the operator console, the same image with another
command (`python3 /opt/orca-console/app.py`). Its preview proxy is
[`images/orca-preview`](../orca-preview/). It takes over the owner's former Orca deployment
(orca-deploy), which built it on the host that ran it; see [NOTICE](NOTICE).

| Path | Role |
| --- | --- |
| [`Dockerfile`](Dockerfile) | Ubuntu 24.04 (pinned by digest), Orca's AppImage extracted without FUSE, Claude Code, gh, tea, the scripts below, the console |
| [`docker/`](docker/) | The entrypoint (git over SSH, the pairing address, `orca-ide serve`), the health check, `orca-pair`, and the optional self-hosted forge and kubeconfig helpers (`ORCA_FORGE_HOST`, the Infisical identity: unused by `charts/dev`, which gives the forge through its environment) |
| [`console/`](console/) | The operator console (Python, stdlib only) and its tests; `agents.py`, its *Agents* card ([docs/dev.md](../../docs/dev.md#agents)); `gitaccounts.py`, its Git accounts page, with `orca-git-credential` (installed as `/usr/local/bin/orca-git-credential`) and `forge-clis.json`, the catalog of the forge CLIs it installs |
| [`smoke-test.sh`](smoke-test.sh) | Starts the image as `charts/dev` runs it: the runtime's health check, the pinned versions, the console |
| [`bump.sh`](bump.sh) | Pins a new Orca or Claude Code release with its checksums |

**Published with each factory release**: no `VERSION` file here, so the
[`images`](../../.forgejo/workflows/images.yaml) workflow builds it on a release tag `v<version>`
and pushes `<forge domain>/<organization>/orca:<version>`, after its smoke test; a published tag is
never rebuilt. The [`dev-images`](../../.forgejo/workflows/dev-images.yaml) workflow builds and
smoke-tests it on every pull request that touches it. An instance takes the release's tag in its
`dev/values.yaml` ([docs/dev.md](../../docs/dev.md#images)).

**Pinned, and checked**: every download is pinned by version and SHA-256, and the build fails on a
mismatch or a missing checksum: Orca's AppImage (`ORCA_VERSION`, `ORCA_APPIMAGE_SHA256_*`), Claude
Code (`CLAUDE_CODE_VERSION`, `CLAUDE_CODE_SHA256_*`), gh and tea. Only `linux/amd64` is built (the
nodes' architecture); the `arm64` checksums keep an `arm64` build possible.

**Updates blocked**: Claude Code's binary is the image's, and every update path is off
(`DISABLE_UPDATES=1`, `DISABLE_AUTOUPDATER=1`): an upgrade is a new image. Orca does not update
itself from an extracted AppImage. A newer Claude Code can still be put in `~/.local/bin` on the
home volume, which comes first in the agents' `PATH`: the console's *Agents* card installs it there
at a chosen version, running Claude Code's installer without `DISABLE_UPDATES`, which would block it.

## Bump Orca or Claude Code

In a pull request, one per upgrade:

```sh
images/orca/bump.sh orca              # Orca's latest release (or: images/orca/bump.sh orca v1.4.320)
images/orca/bump.sh claude-code       # Claude Code's latest stable (or: ... claude-code 2.1.340)
```

The script rewrites the version and both checksums in the `Dockerfile`, from the publisher's own
list: GitHub's release assets for Orca, the release manifest for Claude Code. Check the release
notes, open the pull request: `dev-images` builds the image, which verifies the checksum, and
smoke-tests it. Once merged, the next factory release publishes it, and the instance moves to that
release's tag.

gh and tea are bumped by hand the same way: the version and the SHA-256 of each architecture's
download (`GH_*` from the release's assets, `TEA_*` from the `.sha256` file next to each binary).
The base image's digest is Renovate's.

## The forge CLIs' catalog

The console installs gh, glab and tea into the home from
[`console/forge-clis.json`](console/forge-clis.json) ([git accounts](../../docs/dev.md#git-accounts)):
per CLI, its `version`, the download `url` (`{version}` and `{arch}`, `amd64` or `arm64`, filled
in), the archive's `member` holding the binary (none for tea, a bare binary), the `sha256` of each
architecture's download, where it goes (`dest`), and the image's own copy (`image`), used while
none is installed. A bump changes the version and both checksums, from the publisher's list:
`gh_<version>_checksums.txt` on gh's release, `checksums.txt` on glab's
(`https://gitlab.com/gitlab-org/cli/-/releases/v<version>/downloads/checksums.txt`), and the
`.sha256` file next to each tea binary. The console refuses an install whose checksum differs.
