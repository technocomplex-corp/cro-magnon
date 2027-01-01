# syntax=docker/dockerfile:1
#
# Dev's runtime image (docs/dev.md#images): the Orca server (`orca-ide serve`) with Claude Code,
# and the operator console (the same image, another command). Built from the repository root:
#   docker build -f images/orca/Dockerfile .
# The `images` workflow publishes it with each factory release (docs/forge.md#the-tools-image).
#
# Every download is pinned and checked against its SHA-256, and the build fails on a mismatch:
# Orca's AppImage, Claude Code, gh and tea. A version is updated with its checksums
# (images/orca/README.md, "Bump Orca or Claude Code"); the base image by Renovate.
#
# Upstream reference: https://github.com/stablyai/orca/blob/main/docs/reference/headless-linux-server.md
#
# Design notes (all deliberate):
#   * Ubuntu 24.04 is the base because it is on Orca's supported matrix and the
#     upstream guide publishes the exact package list for it (the `t64` names).
#   * The AppImage is downloaded and extracted in a separate stage, so the ~190 MB
#     AppImage never lands in a layer of the final image and FUSE is never needed.
#   * The container runs as an unprivileged user, never as root.

# Ubuntu 24.04, pinned by digest (Renovate updates it).
ARG UBUNTU_IMAGE=docker.io/library/ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09


# ---------------------------------------------------------------------------
# Stage 1 — download and extract the Orca AppImage
# ---------------------------------------------------------------------------
# Pinned to the BUILD platform, not the target one. The extraction only needs to
# READ the squashfs, so it never executes the AppImage — which means a
# cross-architecture build neither runs a foreign binary under QEMU nor pays for
# emulating the 192 MB download. Executing the AppImage is what broke the
# multi-arch CI build.
FROM --platform=${BUILDPLATFORM} ${UBUNTU_IMAGE} AS fetch

# The pinned Orca release (images/orca/README.md, "Bump Orca or Claude Code").
ARG ORCA_VERSION="v1.4.313"
# SHA-256 of each architecture's AppImage, as GitHub lists them on the release
# (`gh release view <tag> -R stablyai/orca --json assets`). Update both with every
# version bump. The build fails without the hash of the architecture being built, or
# on a mismatch: the supply-chain check cannot be lost silently.
ARG ORCA_APPIMAGE_SHA256_AMD64="280d0fbf7e77921cd923b10528c0281a5415d3db15b9a3bfa8582971806448ff"
ARG ORCA_APPIMAGE_SHA256_ARM64="edc2eb583f548c24fd09ce61c40bb0bb6990347f61736df6b616839f9994b905"
# Provided automatically by BuildKit for multi-platform builds.
ARG TARGETARCH

SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl file squashfs-tools \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/orca

RUN set -eux; \
    case "${TARGETARCH:-amd64}" in \
      amd64) asset="orca-linux.AppImage";       expected="${ORCA_APPIMAGE_SHA256_AMD64}"; hashvar=ORCA_APPIMAGE_SHA256_AMD64 ;; \
      arm64) asset="orca-linux-arm64.AppImage"; expected="${ORCA_APPIMAGE_SHA256_ARM64}"; hashvar=ORCA_APPIMAGE_SHA256_ARM64 ;; \
      *) echo "FATAL: unsupported TARGETARCH '${TARGETARCH:-}'" >&2; exit 1 ;; \
    esac; \
    case "${ORCA_VERSION}" in v[0-9]*.[0-9]*.[0-9]*) ;; *) echo "FATAL: ORCA_VERSION must be a pinned release, not '${ORCA_VERSION}'" >&2; exit 1 ;; esac; \
    url="https://github.com/stablyai/orca/releases/download/${ORCA_VERSION}/${asset}"; \
    echo "Downloading ${url}"; \
    curl -fL --retry 5 --retry-delay 3 --retry-all-errors -o /opt/orca/orca.AppImage "${url}"; \
    [ -n "${expected}" ] || { echo "FATAL: no SHA-256 for ${asset} (set ${hashvar})" >&2; exit 1; }; \
    echo "${expected#sha256:}  /opt/orca/orca.AppImage" | sha256sum -c -; \
    LC_ALL=C file /opt/orca/orca.AppImage | grep -q 'ELF .* executable'; \
    \
    # Extract without executing. An AppImage is an ELF runtime followed by a
    # squashfs image, so unsquashfs can read it directly — no FUSE, and no
    # foreign-architecture execution. The squashfs magic can occur by accident
    # inside the runtime, so every candidate offset is validated by extracting
    # from it; the wrong one fails immediately.
    squashfs_offset=""; \
    for candidate in $(grep -abo 'hsqs' /opt/orca/orca.AppImage | cut -d: -f1); do \
      if unsquashfs -q -o "${candidate}" -d /opt/orca/app /opt/orca/orca.AppImage >/dev/null 2>&1; then \
        squashfs_offset="${candidate}"; \
        break; \
      fi; \
      rm -rf /opt/orca/app; \
    done; \
    [ -n "${squashfs_offset}" ] || { echo "FATAL: no squashfs superblock found in the AppImage" >&2; exit 1; }; \
    echo "Extracted the squashfs payload at offset ${squashfs_offset}"; \
    test -x /opt/orca/app/AppRun; \
    rm -f /opt/orca/orca.AppImage; \
    printf '%s\n' "${ORCA_VERSION}" > /opt/orca/VERSION; \
    chmod -R a+rX /opt/orca/app

# Attribution, in its own layer on purpose: this text changes far more often than
# the 192 MB download above it, and sharing a RUN would invalidate the download
# every time the license handling is touched.
#
# Orca is MIT, and the AppImage does not ship Orca's own copyright notice. MIT
# requires the notice to accompany copies, so fetch the exact text for the
# release being packaged rather than trusting the bundle to carry it.
ARG ORCA_VERSION_LICENSE=${ORCA_VERSION}
RUN set -eux; \
    orca_ref="${ORCA_VERSION_LICENSE}"; \
    curl -fL --retry 3 --retry-all-errors \
      "https://raw.githubusercontent.com/stablyai/orca/${orca_ref}/LICENSE" \
      -o /opt/orca/LICENSE.orca; \
    grep -q 'MIT License' /opt/orca/LICENSE.orca; \
    grep -q 'Copyright' /opt/orca/LICENSE.orca


# ---------------------------------------------------------------------------
# Stage 2 — runtime image
# ---------------------------------------------------------------------------
FROM ${UBUNTU_IMAGE} AS runtime

ARG PUID=1000
ARG PGID=1000
ARG ORCA_USER=orca
# The account's HOME (baked into /etc/passwd). MUST equal the runtime HOME env, or
# tools that resolve the home from the password database (notably ssh, which looks
# for ~/.ssh/known_hosts and identity keys there) read the wrong directory.
ARG ORCA_HOME=/srv/orca
# Space-separated extra apt packages (for example agent CLIs' system deps).
ARG ORCA_EXTRA_PACKAGES=""
# No Node.js: an agent that needs one installs it under $HOME (nvm), on the home
# volume, whose bin directories come first in the agents' PATH (orca-agent-path).
# GitHub CLI, pinned by version and SHA-256: the official release tarball keeps the
# build reproducible and avoids adding a third-party apt source. Empty disables it.
#
# The agents Orca runs shell out to `gh` for forge work (PRs, issues, API). It is
# signed in from the operator console (device flow or token, stored in $HOME), or
# by GH_TOKEN in the environment.
#
# gh stays for the repositories that live on GitHub; the self-hosted forge has
# tea (below).
ARG GH_VERSION="2.106.1"
# The SHA-256 of each architecture's tarball, as GitHub lists the release's assets
# (`gh release view v<version> -R cli/cli --json assets`).
ARG GH_SHA256_AMD64="1bbab1a7006c882dcfb729ea48dd592958b0a681b38da26692018f941955266d"
ARG GH_SHA256_ARM64="b661012cb007e5bb27ddc95946c1a4280d266f93af0c99cae7623b7480b72024"
# tea, the Forgejo / Gitea CLI (issues, pull requests on the self-hosted forge),
# pinned by version AND per-architecture SHA-256, as published next to each
# binary (https://dl.gitea.com/tea/<version>/tea-<version>-linux-<arch>.sha256,
# identical to the gitea.com release assets). The image's /usr/local/bin/tea is
# a wrapper that signs it in to the forge (docker/tea). Empty disables it.
ARG TEA_VERSION="0.16.0"
ARG TEA_SHA256_AMD64="9c142c8a0b31485eea2387031c1c404f12b7141075eb4ffbd7ced49441590636"
ARG TEA_SHA256_ARM64="0e14a036322eeb1fc55e266acafeb8490e523ed99f9232034ae74861e2339879"
# Claude Code (the `claude` agent CLI), native build from Anthropic's release
# bucket — the same files the official install.sh downloads, but installed
# system-wide: install.sh writes to $HOME/.local, which the bind-mounted home
# hides at runtime. Pinned by version AND per-architecture SHA-256 (the
# manifest's `checksum`, images/orca/bump.sh claude-code), like the Orca AppImage:
# without the hash of the architecture being built, or on a mismatch, the build fails.
ARG CLAUDE_CODE_VERSION="2.1.332"
ARG CLAUDE_CODE_SHA256_AMD64="a2df1f41bb00250992926420d0063f89b127cb81abdd284dbefb80c50ff1d026"
ARG CLAUDE_CODE_SHA256_ARM64="50c305fcb8912851ce774429131d94ed6f84edbe3d8d0ed7a59dade5d893acc0"

SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    # VPS/container hosts have no GPU; force software GL or Electron aborts.
    LIBGL_ALWAYS_SOFTWARE=1 \
    # Set explicitly so it survives another user (runAsUser).
    HOME=${ORCA_HOME} \
    # `orca serve` registers the CLI into $HOME/.local/bin, which moves when
    # HOME is overridden. /opt/orca/bin is a fixed entry point that always
    # resolves, so `orca-ide` works regardless of HOME.
    PATH=/opt/orca/bin:${ORCA_HOME}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    ORCA_INSTALL_DIR=/opt/orca \
    ORCA_APP_DIR=/opt/orca/app \
    ORCA_LOG_FILE=/tmp/orca-serve.log \
    ORCA_PORT=6768 \
    ORCA_PAIRING_ADDRESS=127.0.0.1 \
    ORCA_JSON=true \
    ORCA_NO_SANDBOX=true \
    # Claude Code's pinned binary is the image's: block EVERY update path, not
    # just the background check (DISABLE_AUTOUPDATER alone leaves `claude update`
    # and `claude install` working, for the operator and for any agent). Upgrade by
    # rebuilding, or override per host with ~/.local/bin/claude (see README).
    DISABLE_UPDATES=1 \
    DISABLE_AUTOUPDATER=1

# Package list from Orca's official headless guide (Ubuntu 24.04 / Debian 13+
# naming, where the 64-bit time_t transition added the `t64` suffix), plus
# netcat-openbsd for the healthcheck, and build-essential: the agents build code,
# and toolchains installed under $HOME (rustup, nvm, pip) still need the system C
# compiler and linker (Rust links with `cc`, native npm and pip modules compile C).
# A system package cannot live on the persistent home, so it belongs here.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      build-essential \
      ca-certificates \
      curl \
      file \
      git \
      openssh-client \
      jq \
      netcat-openbsd \
      python3 \
      xvfb \
      zlib1g-dev \
      libgtk-3-0t64 \
      libnss3 \
      libatk1.0-0t64 \
      libatk-bridge2.0-0t64 \
      libgbm1 \
      libasound2t64 \
      libxtst6 \
      libcups2t64 \
      libdrm2 \
      libxkbcommon0 \
      libpango-1.0-0 \
      libcairo2 \
      libatspi2.0-0t64 \
      libxcomposite1 \
      libxdamage1 \
      libxfixes3 \
      libxrandr2 \
      libxrender1 \
      libx11-xcb1 \
      libxcb-dri3-0 \
      libxss1 \
      ${ORCA_EXTRA_PACKAGES}; \
    \
    if [ -n "${GH_VERSION}" ]; then \
      case "$(dpkg --print-architecture)" in \
        amd64) gh_arch="amd64"; gh_sha="${GH_SHA256_AMD64}" ;; \
        arm64) gh_arch="arm64"; gh_sha="${GH_SHA256_ARM64}" ;; \
        *) echo "FATAL: no GitHub CLI build for $(dpkg --print-architecture)" >&2; exit 1 ;; \
      esac; \
      gh_dir="gh_${GH_VERSION}_linux_${gh_arch}"; \
      curl -fsSL --retry 3 --retry-all-errors \
        "https://github.com/cli/cli/releases/download/v${GH_VERSION}/${gh_dir}.tar.gz" \
        -o /tmp/gh.tgz; \
      [ -n "${gh_sha}" ] || { echo "FATAL: no SHA-256 for gh linux-${gh_arch}" >&2; exit 1; }; \
      echo "${gh_sha}  /tmp/gh.tgz" | sha256sum -c -; \
      tar -xzf /tmp/gh.tgz -C /tmp; \
      install -m 0755 "/tmp/${gh_dir}/bin/gh" /usr/local/bin/gh; \
      rm -rf /tmp/gh.tgz "/tmp/${gh_dir}"; \
      gh --version; \
    fi; \
    if [ -n "${TEA_VERSION}" ]; then \
      case "$(dpkg --print-architecture)" in \
        amd64) tea_arch="amd64"; tea_sha="${TEA_SHA256_AMD64}"; tea_var=TEA_SHA256_AMD64 ;; \
        arm64) tea_arch="arm64"; tea_sha="${TEA_SHA256_ARM64}"; tea_var=TEA_SHA256_ARM64 ;; \
        *) echo "FATAL: no tea build for $(dpkg --print-architecture)" >&2; exit 1 ;; \
      esac; \
      [ -n "${tea_sha}" ] || { echo "FATAL: no SHA-256 for tea linux-${tea_arch} (set ${tea_var})" >&2; exit 1; }; \
      curl -fsSL --retry 3 --retry-all-errors \
        "https://dl.gitea.com/tea/${TEA_VERSION}/tea-${TEA_VERSION}-linux-${tea_arch}" \
        -o /tmp/tea; \
      echo "${tea_sha}  /tmp/tea" | sha256sum -c -; \
      install -d -m 0755 /opt/tea; \
      install -m 0755 /tmp/tea /opt/tea/tea; \
      rm -f /tmp/tea; \
      /opt/tea/tea --version; \
    fi; \
    [ -n "${CLAUDE_CODE_VERSION}" ] || { echo "FATAL: CLAUDE_CODE_VERSION is required" >&2; exit 1; }; \
    if [ -n "${CLAUDE_CODE_VERSION}" ]; then \
      case "$(dpkg --print-architecture)" in \
        amd64) cc_platform="linux-x64";   cc_sha="${CLAUDE_CODE_SHA256_AMD64}"; cc_var=CLAUDE_CODE_SHA256_AMD64 ;; \
        arm64) cc_platform="linux-arm64"; cc_sha="${CLAUDE_CODE_SHA256_ARM64}"; cc_var=CLAUDE_CODE_SHA256_ARM64 ;; \
        *) echo "FATAL: no Claude Code build for $(dpkg --print-architecture)" >&2; exit 1 ;; \
      esac; \
      [ -n "${cc_sha}" ] || { echo "FATAL: no SHA-256 for Claude Code ${cc_platform} (set ${cc_var})" >&2; exit 1; }; \
      curl -fsSL --retry 3 --retry-all-errors \
        "https://storage.googleapis.com/claude-code-dist-86c565f3-f756-42ad-8dfa-d59b1c096819/claude-code-releases/${CLAUDE_CODE_VERSION}/${cc_platform}/claude" \
        -o /tmp/claude; \
      echo "${cc_sha}  /tmp/claude" | sha256sum -c -; \
      install -m 0755 /tmp/claude /usr/local/bin/claude; \
      rm -f /tmp/claude; \
      claude --version; \
    fi; \
    rm -rf /var/lib/apt/lists/*

# Create the unprivileged service account. UID/GID are >= 1000 by construction:
# the ubuntu:24.04 base already owns 1000 for its `ubuntu` account (which is also
# a member of the sudo group), so reclaim those IDs when they collide.
RUN set -eux; \
    case "${PUID}" in ''|*[!0-9]*) echo "FATAL: PUID must be numeric" >&2; exit 1 ;; esac; \
    case "${PGID}" in ''|*[!0-9]*) echo "FATAL: PGID must be numeric" >&2; exit 1 ;; esac; \
    if [ "${PUID}" -lt 1000 ] || [ "${PGID}" -lt 1000 ]; then \
      echo "FATAL: PUID and PGID must be >= 1000 (got ${PUID}:${PGID})" >&2; exit 1; \
    fi; \
    reclaimed=""; \
    for id_name in "$(getent passwd "${PUID}" | cut -d: -f1)" "$(getent group "${PGID}" | cut -d: -f1)"; do \
      if [ -z "${id_name}" ] || [ "${id_name}" = "${ORCA_USER}" ]; then continue; fi; \
      case " ${reclaimed} " in *" ${id_name} "*) continue ;; esac; \
      reclaimed="${reclaimed} ${id_name}"; \
      echo "Reclaiming UID/GID ${PUID}:${PGID} from '${id_name}'"; \
      userdel -r "${id_name}" 2>/dev/null || groupdel "${id_name}" 2>/dev/null || true; \
    done; \
    groupadd --gid "${PGID}" "${ORCA_USER}"; \
    useradd --uid "${PUID}" --gid "${PGID}" --home-dir "${ORCA_HOME}" \
            --create-home --shell /bin/bash --no-log-init "${ORCA_USER}"; \
    # These directories may be mount points of their own (volumes), and they are also
    # the parents of the mounts people add. Both matter for the same reason: the
    # runtime creates a missing mount point itself, as root, and the unprivileged
    # user then cannot write next to it.
    #
    # That is not theoretical. Mounting the host's opencode session store at
    # /home/orca/.local/share/opencode creates /home/orca/.local as a root-owned
    # mount point, and opencode then dies with
    # "EACCES: permission denied, mkdir '/home/orca/.local/state'".
    #
    # `install -d` applies -o/-g only to the paths it is given, so every parent is
    # listed explicitly rather than relying on intermediate creation.
    #
    # ~/.ssh is a named volume nested inside the bind-mounted home. Docker seeds a
    # NEW named volume with the image directory's ownership and mode, so it must
    # exist here, owned by the user, or the volume comes up root-owned and the
    # entrypoint cannot write the git identity into it.
    install -d -o "${ORCA_USER}" -g "${PGID}" -m 0700 "${ORCA_HOME}/.ssh"; \
    install -d -o "${ORCA_USER}" -g "${PGID}" -m 0755 \
      "${ORCA_HOME}/.config" \
      "${ORCA_HOME}/.local" \
      "${ORCA_HOME}/.local/bin" \
      "${ORCA_HOME}/.local/share" \
      "${ORCA_HOME}/.local/state" \
      "${ORCA_HOME}/.cache" \
      "${ORCA_HOME}/orca" \
      "${ORCA_HOME}/orca/workspaces" \
      "${ORCA_HOME}/projects"; \
    id "${ORCA_USER}"

COPY --from=fetch /opt/orca/app /opt/orca/app
COPY --from=fetch /opt/orca/VERSION /opt/orca/VERSION

# Attribution. Orca's MIT notice must travel with the copy of Orca this image
# redistributes, and the AppImage does not carry it. Electron's and Chromium's
# own license files stay where Orca's bundle put them, under /opt/orca/app.
COPY --from=fetch /opt/orca/LICENSE.orca /usr/share/licenses/orca/LICENSE
COPY images/orca/NOTICE /usr/share/licenses/orca-headless/

COPY images/orca/docker/entrypoint.sh /usr/local/bin/orca-entrypoint
COPY images/orca/docker/healthcheck.sh /usr/local/bin/orca-healthcheck
COPY images/orca/docker/orca-pair /usr/local/bin/orca-pair
COPY images/orca/docker/orca-agent-path /usr/local/bin/orca-agent-path
# Self-hosted forge (Forgejo / Gitea): setup at start, git credential helper, tea.
COPY images/orca/docker/orca-forge-setup /usr/local/bin/orca-forge-setup
COPY images/orca/docker/orca-infisical-secret /usr/local/bin/orca-infisical-secret
# Read-only cluster access: the agents' kubeconfig, written at start (docs/kube.md).
COPY images/orca/docker/orca-kube-setup /usr/local/bin/orca-kube-setup
COPY images/orca/docker/orca-forge-credential /usr/local/bin/orca-forge-credential
COPY images/orca/docker/tea /usr/local/bin/tea
COPY images/orca/docker/orca-forge-api /usr/local/bin/orca-forge-api
COPY images/orca/scripts/forge-remotes.sh /usr/local/bin/orca-forge-remotes
# Operator console (sidecar). Stdlib-only Python, baked into the image, without its tests; with
# the catalog of the forge CLIs it installs (gh, glab, tea: pinned by version and SHA-256).
COPY images/orca/console/app.py images/orca/console/agents.py images/orca/console/cfaccess.py images/orca/console/gitaccounts.py \
     images/orca/console/forge-clis.json /opt/orca-console/
# git's credential helper for the console's Git accounts (the account per repository).
COPY images/orca/console/orca-git-credential /usr/local/bin/orca-git-credential
COPY images/orca/console/static/ /opt/orca-console/static/

# /opt/orca/bin is a stable CLI entry point, independent of HOME: `orca serve`
# registers the CLI into $HOME/.local/bin, which moves when HOME is overridden.
# Deliberately named `orca-ide` and not `orca` — upstream reserves the bare name
# for the GNOME screen reader.
RUN chmod 0755 /usr/local/bin/orca-entrypoint /usr/local/bin/orca-healthcheck \
    /usr/local/bin/orca-pair /usr/local/bin/orca-agent-path \
    /usr/local/bin/orca-forge-setup /usr/local/bin/orca-forge-credential /usr/local/bin/tea \
    /usr/local/bin/orca-forge-api /usr/local/bin/orca-forge-remotes \
    /usr/local/bin/orca-infisical-secret /usr/local/bin/orca-kube-setup \
    /usr/local/bin/orca-git-credential \
 # git settings for the forge are written at start to the tmpfs (orca-forge-setup);
 # the system config only includes them. git ignores a missing include, so without
 # a forge nothing changes. The persistent ~/.gitconfig is never touched.
 && printf '[include]\n\tpath = /run/orca-forge/gitconfig\n' > /etc/gitconfig \
 && mkdir -p /opt/orca/bin \
 && ln -sfn /opt/orca/app/resources/bin/orca-ide /opt/orca/bin/orca-ide \
 && /opt/orca/bin/orca-ide --version

USER ${ORCA_USER}
WORKDIR ${ORCA_HOME}

# The pairing listener.
EXPOSE 6768

# Readiness is proven by Orca's own versioned contract on stdout, not by a bare
# TCP connect. `--start-period` failures do not count towards `--retries`, which
# matters because first boot may migrate persisted state. The 15s interval means
# the first probe lands well inside the ~5s real startup time, so `depends_on:
# condition: service_healthy` does not wait on a 30s default tick.
HEALTHCHECK --interval=15s --timeout=10s --start-period=90s --retries=3 \
  CMD ["/usr/local/bin/orca-healthcheck"]

ENTRYPOINT ["/usr/local/bin/orca-entrypoint"]
