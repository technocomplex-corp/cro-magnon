#!/usr/bin/env bash
# The environment of a toolbox run that reads Infisical or the cluster, then the command.
#
# Usage: toolbox-env.sh COMMAND [ARGS...]
#        toolbox-env.sh --logout
#
# Runs in the toolbox image, with HOME on the tmpfs /tmp. From the environment technocomplex sets:
#
#   INFISICAL_SESSION_DIR  the owner's Infisical CLI session, a directory of the host
#                          (${XDG_STATE_HOME:-~/.local/state}/technocomplex/infisical, mode 0700)
#                          mounted here: the session files under HOME are linked to it, so that the
#                          login is kept between runs on this machine, as the cluster repository's
#                          recipes do. Unset: the session stays on the tmpfs and ends with the run.
#   TECHNOCOMPLEX_KUBECONFIG_PROJECT, _DOMAIN, _ENVIRONMENT, _KEY
#                          the Infisical project that holds the cluster's kubeconfig (config file:
#                          kubeconfigSecret): its value is read with the owner's login (asked in the
#                          terminal when no session is kept) into a file of the tmpfs, and KUBECONFIG
#                          points at it. Unset: KUBECONFIG is left as it is.
#   TECHNOCOMPLEX_KUBECONFIG_OPTIONAL
#                          set (by shell): a kubeconfig that cannot be read is a warning, and the
#                          command runs without it.
#
# The Infisical CLI keeps under HOME its config (logged-in user, domain), its file keyring (the
# login token) and an offline backup of every secret it fetched, encrypted with a key of the
# keyring. Only the first two are the session, linked to INFISICAL_SESSION_DIR; the backup, the
# kubeconfig above all, stays on the tmpfs and goes away with the container.
#
# --logout ends the session: revoked on the server when it can be; the caller removes the
# directory in any case.
set -euo pipefail
shopt -s inherit_errexit
umask 077
export INFISICAL_DISABLE_TELEMETRY=1

fail() {
  echo "error: $*" >&2
  exit 1
}

# TECHNOCOMPLEX_TEST is set by test/technocomplex/ only, whose stubs hold no real value.
if [ -z "${TECHNOCOMPLEX_TEST:-}" ] && [ "$(stat -f -c %T /tmp)" != tmpfs ]; then
  fail "/tmp is not a tmpfs: run this through technocomplex"
fi

# Link the session files under HOME to INFISICAL_SESSION_DIR.
session=${INFISICAL_SESSION_DIR:-}
if [ -n "$session" ]; then
  if [ ! -d "$session" ] || [ ! -w "$session" ]; then
    fail "the Infisical session directory $session is not a writable directory"
  fi
  mkdir -p "$session/keyring" "$HOME/.infisical"
  for target in keyring infisical-config.json; do
    case $target in
      keyring) link=$HOME/infisical-keyring ;;
      *) link=$HOME/.infisical/$target ;;
    esac
    # A file of a session opened in this container before the link would be lost: refuse.
    if [ -e "$link" ] && [ ! -L "$link" ]; then
      fail "$link exists and is not a link to $session: start a new container"
    fi
    ln -sfn "$session/$target" "$link"
  done
fi

if [ "${1:-}" = --logout ]; then
  [ -n "$session" ] || fail "no Infisical session directory"
  # The CLI exits 0 even when the revocation fails, with a warning: its messages tell what happened.
  status=0
  out=$(infisical logout --all 2>&1) || status=$?
  printf '%s\n' "$out"
  if [ "$status" -eq 0 ] && ! grep -q 'could not revoke' <<<"$out" \
    && grep -q 'revoked its session on the server' <<<"$out"; then
    echo "Infisical session revoked on the server."
  elif [ "$status" -eq 0 ] && grep -qE 'nothing to log out of|had no stored session' <<<"$out"; then
    echo "No Infisical login was stored: nothing to revoke."
  else
    echo "warning: the Infisical session was not revoked on the server: it stays valid until it" >&2
    echo "expires. Revoke it from the Infisical web app if this machine may be compromised." >&2
    exit 1
  fi
  exit 0
fi
[ "$#" -gt 0 ] || fail "usage: toolbox-env.sh COMMAND [ARGS...] | --logout"

project=${TECHNOCOMPLEX_KUBECONFIG_PROJECT:-}
if [ -n "$project" ]; then
  domain=${TECHNOCOMPLEX_KUBECONFIG_DOMAIN:-}
  environment=${TECHNOCOMPLEX_KUBECONFIG_ENVIRONMENT:-}
  key=${TECHNOCOMPLEX_KUBECONFIG_KEY:-KUBECONFIG}
  [[ $domain =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail "kubeconfigSecret.domain is not an https URL: $domain"
  [[ $project =~ ^[A-Za-z0-9-]+$ ]] || fail "kubeconfigSecret.projectId is not a project ID: $project"
  [[ $environment =~ ^[a-z0-9-]+$ ]] || fail "kubeconfigSecret.environment is not an environment slug: $environment"
  [[ $key =~ ^[A-Za-z0-9_.-]+$ ]] || fail "kubeconfigSecret.key is not a secret name: $key"
  dir=$(mktemp -d /tmp/kube.XXXXXX)
  # In a subshell: with TECHNOCOMPLEX_KUBECONFIG_OPTIONAL (shell), a failure is only a warning, and
  # the command runs without the kubeconfig.
  if ! (
    if ! infisical login status --domain "$domain" >/dev/null 2>&1; then
      [ -t 0 ] || fail "not logged in to Infisical ($domain): run technocomplex in a terminal to log in (for example technocomplex shell true)"
      echo "Log in to Infisical ($domain) with your own account, to read the cluster's kubeconfig." >&2
      echo "With the browser login, open the address it prints on this machine (it answers on 127.0.0.1)." >&2
      echo "The session is kept on this machine (technocomplex logout ends it)." >&2
      infisical login --domain "$domain" >&2 || fail "the Infisical login failed"
    fi
    infisical secrets get "$key" --plain --silent --domain "$domain" --projectId "$project" \
      --env "$environment" --path / >"$dir/config" \
      || fail "cannot read $key from the Infisical project $project ($environment): does it exist, and is your account a member?"
    [ -s "$dir/config" ] || fail "$key is empty in the Infisical project $project ($environment)"
  ); then
    [ -n "${TECHNOCOMPLEX_KUBECONFIG_OPTIONAL:-}" ] || exit 1
    echo "warning: running without the cluster's kubeconfig." >&2
    exec "$@"
  fi
  export KUBECONFIG=$dir/config
fi
exec "$@"
