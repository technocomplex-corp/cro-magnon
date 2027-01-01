# syntax=docker/dockerfile:1
#
# Dev's runtime image (docs/dev.md#images): the Orca server (`orca-ide serve`) from Orca's official
# Orca Server tarball, and the operator console (the same image, another command). No agent, no
# forge CLI and no browser client in it: the console installs the agents and the forge CLIs into
# the home, on demand (docs/orca-server-image.md). Built from the repository root, in two targets:
#   docker build -f images/orca/Dockerfile .                     # the light image (`orca`, default)
#   docker build -f images/orca/Dockerfile --target orca-dev .   # plus the C toolchain, for Dev
# The `images` workflow publishes both with each factory release (docs/forge.md#the-tools-image).
#
# Orca is pinned by version and by the SHA-256 of each architecture's tarball, and the build fails
# on a mismatch or a missing checksum. Orca's own automatic updates do not move it: the server's
# *Update <server> automatically* setting is turned off once, from the desktop app, and an upgrade
# is a new image (images/orca/README.md, "Bump Orca"). The base image is pinned by Renovate.
#
# Upstream reference: https://github.com/stablyai/orca/blob/main/docs/site/content/docs/remote-servers.mdx
#
# Design notes (all deliberate):
#   * Ubuntu 24.04 is the base: it is on Orca's supported list (glibc 2.28 or newer).
#   * The tarball is downloaded and checked in a separate stage, so curl's download never lands in
#     a layer of the final image; only the unpacked server is copied.
#   * The container runs as an unprivileged user, never as root.

# Ubuntu 24.04, pinned by digest (Renovate updates it).
ARG UBUNTU_IMAGE=docker.io/library/ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09


# ---------------------------------------------------------------------------
# Stage 1: download, check and unpack the Orca Server tarball
# ---------------------------------------------------------------------------
# On the build platform: unpacking reads the archive, it never runs it.
FROM --platform=${BUILDPLATFORM} ${UBUNTU_IMAGE} AS fetch

# The pinned Orca release (images/orca/README.md, "Bump Orca"; images/orca/bump.sh orca).
ARG ORCA_VERSION="v1.4.329"
# SHA-256 of each architecture's orca-server-linux-<arch>.tar.gz, from that release's
# orca-server-sha256sums.txt. Update both with every version bump. The build fails without the
# hash of the architecture being built, or on a mismatch: the check cannot be lost silently.
ARG ORCA_SERVER_SHA256_AMD64="89c52084f26cd86fb73d9b83814c097b2831b7fbbf7f77461690c52ff1f2f9b9"
ARG ORCA_SERVER_SHA256_ARM64="dc1b5f2b71019f106ab02c471a9aca4e527b24a78bb16de4c975fcaf8ca77036"
# Provided automatically by BuildKit for multi-platform builds.
ARG TARGETARCH

SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    case "${TARGETARCH:-amd64}" in \
      amd64) arch="x64";   expected="${ORCA_SERVER_SHA256_AMD64}"; hashvar=ORCA_SERVER_SHA256_AMD64 ;; \
      arm64) arch="arm64"; expected="${ORCA_SERVER_SHA256_ARM64}"; hashvar=ORCA_SERVER_SHA256_ARM64 ;; \
      *) echo "FATAL: unsupported TARGETARCH '${TARGETARCH:-}'" >&2; exit 1 ;; \
    esac; \
    case "${ORCA_VERSION}" in v[0-9]*.[0-9]*.[0-9]*) ;; *) echo "FATAL: ORCA_VERSION must be a pinned release, not '${ORCA_VERSION}'" >&2; exit 1 ;; esac; \
    [ -n "${expected}" ] || { echo "FATAL: no SHA-256 for orca-server-linux-${arch} (set ${hashvar})" >&2; exit 1; }; \
    url="https://github.com/stablyai/orca/releases/download/${ORCA_VERSION}/orca-server-linux-${arch}.tar.gz"; \
    echo "Downloading ${url}"; \
    curl -fL --retry 5 --retry-delay 3 --retry-all-errors -o /tmp/orca-server.tar.gz "${url}"; \
    echo "${expected#sha256:}  /tmp/orca-server.tar.gz" | sha256sum -c -; \
    mkdir -p /tmp/unpack /opt/orca-server; \
    tar -xzf /tmp/orca-server.tar.gz -C /tmp/unpack --no-same-owner; \
    # One top directory, orca-server-<version>-linux-<arch>: its content becomes /opt/orca-server.
    top="/tmp/unpack/orca-server-${ORCA_VERSION#v}-linux-${arch}"; \
    [ -x "${top}/bin/orca-ide" ] || { echo "FATAL: ${top}/bin/orca-ide not found in the tarball" >&2; ls /tmp/unpack >&2; exit 1; }; \
    cp -a "${top}/." /opt/orca-server/; \
    grep -qx "orca ${ORCA_VERSION#v}" /opt/orca-server/VERSION \
      || { echo "FATAL: the tarball is not Orca ${ORCA_VERSION}: $(head -1 /opt/orca-server/VERSION)" >&2; exit 1; }; \
    grep -q 'MIT License' /opt/orca-server/LICENSE; \
    test -s /opt/orca-server/runtimes/NODE-LICENSE; \
    printf '%s\n' "${ORCA_VERSION}" > /opt/orca-server/PINNED_VERSION; \
    chmod -R a+rX,go-w /opt/orca-server; \
    rm -rf /tmp/orca-server.tar.gz /tmp/unpack


# ---------------------------------------------------------------------------
# Stage 2: the light runtime image, shared by both targets
# ---------------------------------------------------------------------------
FROM ${UBUNTU_IMAGE} AS runtime

ARG PUID=1000
ARG PGID=1000
ARG ORCA_USER=orca
# The account's HOME (baked into /etc/passwd). MUST equal the runtime HOME env, or tools that
# resolve the home from the password database (notably ssh, which looks for ~/.ssh/known_hosts and
# identity keys there) read the wrong directory. /etc/machine-id links into it (below).
ARG ORCA_HOME=/srv/orca
# Space-separated extra apt packages.
ARG ORCA_EXTRA_PACKAGES=""

SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    # Set explicitly so it survives another user (runAsUser).
    HOME=${ORCA_HOME} \
    # /opt/orca-server/bin holds `orca-ide`; the home's ~/.local/bin (the agents and the forge CLIs
    # the console installs) comes before the system's.
    PATH=/opt/orca-server/bin:${ORCA_HOME}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    ORCA_SERVER_DIR=/opt/orca-server \
    ORCA_LOG_FILE=/tmp/orca-serve.log \
    ORCA_PORT=6768 \
    ORCA_PAIRING_ADDRESS=127.0.0.1 \
    ORCA_JSON=true

# git and SSH; what the agents' official installers need (curl, xz-utils, unzip); python3 for the
# console (standard library only) and Mistral Vibe's installer; a usable terminal (bash, less,
# procps, jq). No desktop library: the Orca Server package links none.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      bash \
      ca-certificates \
      curl \
      git \
      jq \
      less \
      openssh-client \
      procps \
      python3 \
      unzip \
      xz-utils \
      ${ORCA_EXTRA_PACKAGES}; \
    rm -rf /var/lib/apt/lists/*

# Create the unprivileged service account. UID/GID are >= 1000 by construction: the ubuntu:24.04
# base already owns 1000 for its `ubuntu` account (which is also a member of the sudo group), so
# reclaim those IDs when they collide.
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
    # These directories may be mount points of their own (volumes), and they are also the parents
    # of the mounts people add: the runtime creates a missing mount point itself, as root, and the
    # unprivileged user then cannot write next to it. `install -d` applies -o/-g only to the paths
    # it is given, so every parent is listed explicitly.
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
    # Orca Server seals the credentials it saves with a key mixed with /etc/machine-id: the ID
    # follows the home, not the image (docs/orca-server-image.md#machine-id-and-saved-credentials).
    # The entrypoint writes the file once, with a random ID, when it is missing.
    rm -f /etc/machine-id /var/lib/dbus/machine-id; \
    ln -s "${ORCA_HOME}/.config/orca-machine-id" /etc/machine-id; \
    id "${ORCA_USER}"

COPY --from=fetch /opt/orca-server /opt/orca-server

# Attribution: Orca's MIT notice and Node's license travel inside /opt/orca-server (LICENSE,
# runtimes/NODE-LICENSE); linked where the image's other notices are.
COPY images/orca/NOTICE /usr/share/licenses/orca-headless/

COPY images/orca/docker/entrypoint.sh /usr/local/bin/orca-entrypoint
COPY images/orca/docker/healthcheck.sh /usr/local/bin/orca-healthcheck
COPY images/orca/docker/orca-pair /usr/local/bin/orca-pair
COPY images/orca/docker/orca-agent-path /usr/local/bin/orca-agent-path
# Self-hosted forge (Forgejo / Gitea): setup at start, git credential helper, the tea wrapper (on
# the tea the console installs in the home).
COPY images/orca/docker/orca-forge-setup /usr/local/bin/orca-forge-setup
COPY images/orca/docker/orca-infisical-secret /usr/local/bin/orca-infisical-secret
# Read-only cluster access: the agents' kubeconfig, written at start (docs/kube.md).
COPY images/orca/docker/orca-kube-setup /usr/local/bin/orca-kube-setup
COPY images/orca/docker/orca-forge-credential /usr/local/bin/orca-forge-credential
# charts/dev's git credential helper for the forge: the token from the pod's Secret volume.
COPY images/orca/docker/orca-forge-file-credential /usr/local/bin/orca-forge-file-credential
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

RUN chmod 0755 /usr/local/bin/orca-entrypoint /usr/local/bin/orca-healthcheck \
    /usr/local/bin/orca-pair /usr/local/bin/orca-agent-path \
    /usr/local/bin/orca-forge-setup /usr/local/bin/orca-forge-credential /usr/local/bin/tea \
    /usr/local/bin/orca-forge-file-credential \
    /usr/local/bin/orca-forge-api /usr/local/bin/orca-forge-remotes \
    /usr/local/bin/orca-infisical-secret /usr/local/bin/orca-kube-setup \
    /usr/local/bin/orca-git-credential \
 && install -d /usr/share/licenses/orca \
 && ln -s /opt/orca-server/LICENSE /usr/share/licenses/orca/LICENSE \
 && ln -s /opt/orca-server/runtimes/NODE-LICENSE /usr/share/licenses/orca/NODE-LICENSE \
 # git settings for the forge are written at start to the tmpfs (orca-forge-setup); the system
 # config only includes them. git ignores a missing include, so without a forge nothing changes.
 # The persistent ~/.gitconfig is never touched.
 && printf '[include]\n\tpath = /run/orca-forge/gitconfig\n' > /etc/gitconfig \
 # `orca-ide`, deliberately not `orca` (upstream reserves the bare name for the GNOME screen
 # reader), is the tarball's launcher, on the PATH. Checked with a throwaway HOME, so that nothing
 # of root's lands in the image's home.
 && [ "$(HOME=/tmp/orca-version orca-ide --version)" = "$(sed 's/^v//' /opt/orca-server/PINNED_VERSION)" ] \
 && rm -rf /tmp/orca-version

USER ${ORCA_USER}
WORKDIR ${ORCA_HOME}

# The pairing listener.
EXPOSE 6768

# Readiness is proven by Orca's own versioned contract on stdout, not by a bare TCP connect.
# `--start-period` failures do not count towards `--retries`, which matters because first boot may
# migrate persisted state.
HEALTHCHECK --interval=15s --timeout=10s --start-period=90s --retries=3 \
  CMD ["/usr/local/bin/orca-healthcheck"]

ENTRYPOINT ["/usr/local/bin/orca-entrypoint"]


# ---------------------------------------------------------------------------
# Target `orca-dev`: the light image plus the C toolchain, for the factory's Dev
# ---------------------------------------------------------------------------
# Dev builds code: Rust links with `cc`, native npm and pip modules compile C. A system package
# cannot be installed at run time (no root) nor live on the home, so it belongs here.
FROM runtime AS orca-dev

USER root
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends build-essential zlib1g-dev; \
    rm -rf /var/lib/apt/lists/*; \
    cc --version
ARG ORCA_USER=orca
USER ${ORCA_USER}


# ---------------------------------------------------------------------------
# Target `orca` (the default, last): the light image
# ---------------------------------------------------------------------------
FROM runtime AS orca
