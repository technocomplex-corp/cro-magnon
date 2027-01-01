#!/usr/bin/env bash
#
# Entrypoint of the Orca headless container.
#
#   * refuse a home directory Orca cannot use (it would crash later, obscurely);
#   * keep the machine ID on the home (/etc/machine-id links to it), written once;
#   * put agents installed under $HOME on PATH;
#   * bootstrap git over SSH (known_hosts + a persistent identity);
#   * translate ORCA_* variables into `orca-ide serve` arguments;
#   * mirror the output into a log file the healthcheck reads;
#   * exec the server, without --supervise: the container's restart policy (Kubernetes) restarts it.
#
# Reference: https://github.com/stablyai/orca/blob/main/docs/site/content/docs/remote-servers.mdx

set -euo pipefail

ORCA_SERVER_DIR="${ORCA_SERVER_DIR:-/opt/orca-server}"
ORCA_LAUNCHER="${ORCA_SERVER_DIR}/bin/orca-ide"
ORCA_LOG_FILE="${ORCA_LOG_FILE:-/tmp/orca-serve.log}"
ORCA_PORT="${ORCA_PORT:-6768}"
# Port published on the host; it goes into the advertised address.
ORCA_HOST_PORT="${ORCA_HOST_PORT:-$ORCA_PORT}"
ORCA_PAIRING_ADDRESS="${ORCA_PAIRING_ADDRESS:-127.0.0.1}"
ORCA_JSON="${ORCA_JSON:-true}"
ORCA_GIT_SSH_HOSTS="${ORCA_GIT_SSH_HOSTS:-github.com}"

log() { printf '[entrypoint] %s\n' "$*" >&2; }
fail() { printf '[entrypoint] FATAL: %s\n' "$*" >&2; exit 1; }
uid="$(id -u)"; gid="$(id -g)"

# --- sanity checks ---------------------------------------------------------

[ -x "$ORCA_LAUNCHER" ] || fail "Orca launcher not found or not executable: ${ORCA_LAUNCHER}"

# An unusable home makes Orca fail later with an error that names no permission. Stop here with
# the actual cause.
if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then fail "home directory '${HOME:-}' does not exist."; fi
if [ ! -x "$HOME" ] || [ ! -w "$HOME" ]; then
  fail "'${HOME}' is owned by $(stat -c '%u:%g mode %a' "$HOME") and uid ${uid} cannot write it.
       A root owner usually means Docker created the bind-mount source itself because
       it did not exist on the host. Fix it on the host, then recreate the container:
         sudo mkdir -p ${HOME}/projects ${HOME}/orca/workspaces && sudo chown -R ${uid}:${gid} ${HOME}"
fi

for pair in "ORCA_PORT:${ORCA_PORT}" "ORCA_HOST_PORT:${ORCA_HOST_PORT}"; do
  name="${pair%%:*}"; value="${pair#*:}"
  case "$value" in ''|*[!0-9]*) fail "${name} must be numeric (got '${value}')" ;; esac
  if [ "$value" -lt 1 ] || [ "$value" -gt 65535 ]; then fail "${name} must be between 1 and 65535 (got '${value}')"; fi
done

for dir in "${HOME}/.config" "${HOME}/orca/workspaces" "${HOME}/projects"; do
  if [ -d "$dir" ] && [ ! -w "$dir" ]; then
    log "WARNING: '${dir}' is not writable by uid ${uid}: Orca cannot persist state or create"
    log "         worktrees there. chown it on the host to ${uid}:${gid}."
  fi
done

# --- machine ID ----------------------------------------------------------------
# Orca Server seals the credentials it saves (integrations, MCP sign-ins) with a key mixed with
# /etc/machine-id. The image links that file into the home (its /etc/passwd home, which the chart's
# home.path must equal), so the ID follows the home, not the image: written once here, with a
# random ID, when it is missing; the migration from the AppImage image copies the old one there
# first (docs/dev.md#migration-to-the-orca-server-image).
machine_id_file="$(readlink /etc/machine-id 2>/dev/null || true)"
case "$machine_id_file" in
  '' | "${HOME%/}"/*) : ;;
  *)
    log "WARNING: /etc/machine-id links to ${machine_id_file}, outside the home ${HOME}: the home is not"
    log "         the image's (set home.path to it), and the machine ID, with Orca's saved credentials,"
    log "         is lost with this container." ;;
esac
if [ -n "$machine_id_file" ]; then
  if [ ! -s "$machine_id_file" ]; then
    mkdir -p "$(dirname "$machine_id_file")" 2>/dev/null || true
    if tr -d '-' </proc/sys/kernel/random/uuid >"${machine_id_file}.tmp" 2>/dev/null \
       && mv "${machine_id_file}.tmp" "$machine_id_file"; then
      log "machine ID: written to ${machine_id_file} (a new home)"
    else
      rm -f "${machine_id_file}.tmp" 2>/dev/null || true
      log "WARNING: cannot write the machine ID to ${machine_id_file} (is the home at $(dirname "$(dirname "$machine_id_file")")?):"
      log "         Orca's saved credentials will not open after a restart."
    fi
  fi
  case "$(cat /etc/machine-id 2>/dev/null)" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) : ;;
    *) log "WARNING: /etc/machine-id (${machine_id_file}) does not hold a machine ID." ;;
  esac
fi

# --- PATH for agents installed under $HOME -----------------------------------
# The image's PATH names the build-time home; agents installed later by hand
# (~/.local/bin, bun, nvm) are only found if their bin directories are added.
PATH="$(/usr/local/bin/orca-agent-path)"
export PATH

# --- git over SSH ------------------------------------------------------------
# Orca clones on this machine, so the container needs a trusted host key and an
# identity the git host knows. ~/.ssh is on the persistent home (or a volume of its own): it survives
# redeploys and workspace resets, so the key is authorised once.
ssh_dir="${HOME}/.ssh"
mkdir -p "$ssh_dir" 2>/dev/null || true
if [ ! -w "$ssh_dir" ]; then
  fail "'${ssh_dir}' is owned by $(stat -c '%u:%g' "$ssh_dir") and uid ${uid} cannot write it.
       Its volume was created root-owned (by an older image, or before the pod's fsGroup).
       Fix it once: chown -R ${uid}:${gid} the directory on the volume, from a container
       that mounts it as root."
fi
chmod 700 "$ssh_dir"

if [ ! -s "${ssh_dir}/known_hosts" ]; then
  for h in ${ORCA_GIT_SSH_HOSTS}; do
    if [ "$h" = "github.com" ]; then
      # GitHub's published host keys (https://api.github.com/meta, "ssh_keys"),
      # pinned rather than trusted on first use. Fingerprints:
      # https://docs.github.com/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
      cat >> "${ssh_dir}/known_hosts" <<'EOF'
github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=
EOF
    elif ssh-keyscan -T 8 "$h" >> "${ssh_dir}/known_hosts" 2>/dev/null; then
      log "WARNING: host key of ${h} trusted on first use (ssh-keyscan); check its fingerprint."
    else
      log "WARNING: could not fetch the host key of ${h}; cloning from it will fail."
    fi
  done
  chmod 644 "${ssh_dir}/known_hosts"
  log "known_hosts seeded for: ${ORCA_GIT_SSH_HOSTS}"
fi

if [ ! -f "${ssh_dir}/id_ed25519" ]; then
  ssh-keygen -q -t ed25519 -N "" -C "orca@$(hostname)" -f "${ssh_dir}/id_ed25519" \
    || fail "could not generate the git identity in ${ssh_dir}"
  log "generated the git identity; authorise this public key at your git host:"
  log "  $(cat "${ssh_dir}/id_ed25519.pub")"
fi

# --- GitHub CLI --------------------------------------------------------------
# Signed in from the operator console (stored in $HOME), or by GH_TOKEN, which
# then takes precedence over anything stored.
if command -v gh >/dev/null 2>&1; then
  if [ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]; then
    gh auth setup-git >/dev/null 2>&1 || true
    log "gh: using GH_TOKEN from the environment (the console cannot override it)"
  fi
fi

# --- advertised address ------------------------------------------------------
# Orca advertises this address to clients; it does not change the bind address.
# The checks read its host, without a scheme, path, port or IPv6 brackets (charts/dev gives the
# address with its port).
pairing_host="${ORCA_PAIRING_ADDRESS#*://}"
pairing_host="${pairing_host%%/*}"
case "$pairing_host" in
  \[*\]*) pairing_host="${pairing_host#\[}"; pairing_host="${pairing_host%%\]*}" ;;
  *:*:*) : ;;                                                         # bare IPv6
  *:*) pairing_host="${pairing_host%:*}" ;;
esac
case "$pairing_host" in
  ''|'*'|'0.0.0.0'|'::')
    fail "ORCA_PAIRING_ADDRESS='${ORCA_PAIRING_ADDRESS}' cannot be advertised. Set it to the
       address clients use to reach this host (LAN IP, DNS name, Tailscale address)." ;;
  127.0.0.1|localhost|'::1')
    log "WARNING: ORCA_PAIRING_ADDRESS is '${ORCA_PAIRING_ADDRESS}': pairing links will only"
    log "         work from inside this container." ;;
esac

# Without a port, Orca appends the port it bound inside the container; make the
# published host port explicit instead. IPv6 patterns must be tested first.
case "$ORCA_PAIRING_ADDRESS" in
  *://*|\[*\]:*|*:*:*|*:*) : ;;                                       # port given, URL or bare IPv6
  *) ORCA_PAIRING_ADDRESS="${ORCA_PAIRING_ADDRESS}:${ORCA_HOST_PORT}" ;;
esac
case "$ORCA_PAIRING_ADDRESS" in
  \[*\]) ORCA_PAIRING_ADDRESS="${ORCA_PAIRING_ADDRESS}:${ORCA_HOST_PORT}" ;;
esac

# --- command -------------------------------------------------------------------

# No --supervise: Kubernetes restarts the container. Orca's own updates stay off by its
# serverAutomaticUpdates setting (docs/dev.md#orcas-version), not by a flag.
args=(serve --port "$ORCA_PORT" --pairing-address "$ORCA_PAIRING_ADDRESS")
[ "$ORCA_JSON" = "true" ] && args+=(--json)
if [ -n "${ORCA_EXTRA_ARGS:-}" ]; then
  # shellcheck disable=SC2206 # word-split on purpose: a list of flags
  args+=(${ORCA_EXTRA_ARGS})
fi

: >"$ORCA_LOG_FILE" 2>/dev/null || fail "cannot write log file ${ORCA_LOG_FILE}"
exec > >(tee -a "$ORCA_LOG_FILE")
exec 2> >(tee -a "$ORCA_LOG_FILE" >&2)

# --- self-hosted forge (Forgejo / Gitea) ----------------------------------------
# With ORCA_FORGE_HOST set, orca-forge-setup fetches the forge account's token
# (Infisical machine identity, or ORCA_GITEA_TOKEN) into the /run/orca-forge tmpfs
# and writes the git settings for that URL only. Orca's own Gitea integration
# reads ORCA_GITEA_API_BASE_URL and ORCA_GITEA_TOKEN; Orca strips the token from
# the agents' environment, so they use the credential helper and the tea wrapper,
# which read the tmpfs. A failure only warns: GitHub repositories keep working.
# After the tee above, so its [forge] lines also land in the log file.
if [ -n "${ORCA_FORGE_HOST:-}" ]; then
  if /usr/local/bin/orca-forge-setup; then
    forge_dir="${ORCA_FORGE_RUN_DIR:-/run/orca-forge}"
    ORCA_GITEA_API_BASE_URL="$(cat "${forge_dir}/url")"
    ORCA_GITEA_TOKEN="$(cat "${forge_dir}/token")"
    export ORCA_GITEA_API_BASE_URL ORCA_GITEA_TOKEN
    # Orca's runtime (Node) trusts the forge through its usual roots only: a
    # certificate fetched at start is never made a root (docs/forge.md).
    log "forge: ${ORCA_GITEA_API_BASE_URL}, certificate $(cat "${forge_dir}/tls") (git over HTTPS, tea, Orca's Gitea integration)"
  else
    log "WARNING: the forge is NOT available (see the [forge] lines above); Orca starts without it."
    unset ORCA_GITEA_TOKEN
  fi
fi

# --- read-only cluster access (kubectl) ------------------------------------------
# With the Infisical identity configured, orca-kube-setup writes the agents'
# read-only kubeconfig (secret ORCA_KUBECONFIG_SECRET, default AGENT_KUBECONFIG) to
# the /run/orca-kube tmpfs, and KUBECONFIG points the agents at it. A missing
# secret or any failure only warns: Orca starts without cluster access
# (docs/kube.md). An empty ORCA_KUBECONFIG_SECRET turns it off.
# KUBECONFIG is set even then: once the secret exists, `docker exec orca
# orca-kube-setup` writes the file and the running agents use it, no restart.
if [ -n "${INFISICAL_CLIENT_ID:-}" ] && [ -n "${ORCA_KUBECONFIG_SECRET-AGENT_KUBECONFIG}" ]; then
  KUBECONFIG="${ORCA_KUBE_RUN_DIR:-/run/orca-kube}/kubeconfig"
  # A kubeconfig of the user's own stays usable (`--context`); ours comes first, so
  # its current context is the default.
  [ ! -f "${HOME}/.kube/config" ] || KUBECONFIG="${KUBECONFIG}:${HOME}/.kube/config"
  export KUBECONFIG
  if /usr/local/bin/orca-kube-setup; then
    log "cluster: read-only kubeconfig at ${KUBECONFIG} (KUBECONFIG for the agents)"
  else
    log "WARNING: NO cluster access (see the [kube] lines above); Orca starts without it."
  fi
else
  log "cluster: no read-only kubeconfig (no Infisical identity, or ORCA_KUBECONFIG_SECRET empty)"
fi
# The identity's credentials are not needed past this point: keep them out of
# the environment the runtime and every agent inherit.
unset INFISICAL_CLIENT_ID INFISICAL_CLIENT_SECRET

log "starting Orca $(cat "${ORCA_SERVER_DIR}/PINNED_VERSION" 2>/dev/null || echo '?') (Orca Server)"
log "  listen port     : ${ORCA_PORT} (published as ${ORCA_HOST_PORT})"
log "  pairing address : ${ORCA_PAIRING_ADDRESS}"
log "  extra args      : ${ORCA_EXTRA_ARGS:-none}"
if [ -d "${HOME}/.config/orca/.orca-remote" ]; then
  log "WARNING: ${HOME}/.config/orca/.orca-remote exists: Orca installed an update there, and may run"
  log "         it instead of the image's version. Check the running version (docs/dev.md#orcas-version)."
fi
log "  Pair a client from the console, or run orca-pair in this container."

exec "$ORCA_LAUNCHER" "${args[@]}"
