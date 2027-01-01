#!/usr/bin/env bash
# Smoke test of Dev's runtime image (images/orca), with Docker: the runtime starts as charts/dev
# runs it (UID 1000, every capability dropped, no privilege escalation, a fresh home volume) and
# its health check passes; the version the running server reports is the pinned ORCA_VERSION; the
# image holds no desktop library, no agent, no forge CLI and no update switch of the old image;
# /etc/machine-id resolves to the home and keeps its ID from one container to the next; git, set
# up as charts/dev does, gets the forge token from the Secret's read-only file through
# orca-forge-file-credential, without ORCA_GITEA_TOKEN (the token is never printed); the
# console, the same image with its own command, answers its health endpoint and refuses a request
# without Cloudflare Access; `orca-dev` has the C toolchain, the light image has not. Prints the
# image's size. Run by the dev-images workflow on pull requests, and by scripts/ci/publish-image.sh
# before it pushes a release.
#
# Usage: images/orca/smoke-test.sh IMAGE [TARGET]     # TARGET: orca (default) or orca-dev
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then echo "usage: $0 IMAGE [orca|orca-dev]" >&2; exit 2; fi
image=$1
target=${2:-orca}
case $target in orca | orca-dev) ;; *) echo "unknown target '$target'" >&2; exit 2 ;; esac
dockerfile="$(cd "$(dirname "$0")" && pwd)/Dockerfile"
name="orca-smoke-$$"
home=/srv/orca
fail() {
  echo "FAIL: $*" >&2
  docker logs "$name" 2>&1 | tail -40 >&2 || true
  exit 1
}
cleanup() {
  docker rm -f "$name" "$name-console" >/dev/null 2>&1 || true
  docker volume rm "$name-home" "$name-forge" >/dev/null 2>&1 || true
}
trap cleanup EXIT
in_runtime() { docker exec "$name" "$@"; }

echo "==> The image: $image ($target), $(docker image inspect -f '{{.Size}}' "$image" \
  | awk '{ printf "%.0f MB", $1 / 1000000 }') unpacked"

as_chart=(--user 1000:1000 --cap-drop ALL --security-opt no-new-privileges)
docker volume create "$name-home" >/dev/null
# The volume's root to the pod's user, as the pod's fsGroup does (docs/dev.md#the-home).
docker run --rm --user 0 --mount "type=volume,source=$name-home,target=$home" \
  --entrypoint chown "$image" 1000:1000 "$home"
# The forge's Secret, as charts/dev mounts it: read-only, the key `token` owned by root and
# group-readable by the pod's fsGroup (1000) only. A random token, never printed.
forge_mount=/run/secrets/orca-forge
forge_token=$(od -An -tx1 -N20 /dev/urandom | tr -d ' \n')
[[ $forge_token =~ ^[0-9a-f]{40}$ ]] || fail "could not make a random forge token"
docker volume create "$name-forge" >/dev/null
printf '%s\n' "$forge_token" | docker run --rm -i --user 0 --mount "type=volume,source=$name-forge,target=/forge" \
  --entrypoint sh "$image" -c 'cat > /forge/token && chown 0:1000 /forge/token && chmod 0440 /forge/token'
echo "==> The runtime starts and its health check passes"
docker run --detach --name "$name" "${as_chart[@]}" \
  --mount "type=volume,source=$name-home,target=$home" \
  --mount "type=volume,source=$name-forge,target=$forge_mount,readonly" \
  --env ORCA_PAIRING_ADDRESS=192.0.2.10 \
  "$image" >/dev/null
healthy=''
for _ in $(seq 90); do
  [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] || fail "the runtime exited"
  if in_runtime /usr/local/bin/orca-healthcheck >/dev/null 2>&1; then healthy=1; break; fi
  sleep 2
done
[ -n "$healthy" ] || fail "the runtime's health check did not pass within 180 seconds"
in_runtime /usr/local/bin/orca-healthcheck
[ "$(in_runtime id -u)" = 1000 ] || fail "the runtime does not run as UID 1000"

echo "==> The running server is the pinned Orca"
pinned=$(sed -n 's/^ARG ORCA_VERSION="\{0,1\}v\([^"]*\)"\{0,1\}$/\1/p' "$dockerfile")
[ -n "$pinned" ] || fail "no ORCA_VERSION in $dockerfile"
# The version the running server reports (not `orca-ide --version`, the copy on the PATH).
served=$(in_runtime orca-ide status --json | jq -r '.result.runtime.appVersion // empty') \
  || fail "orca-ide status does not answer"
[ "$served" = "$pinned" ] || fail "the running server is Orca '$served', not the pinned $pinned"
[ "$(in_runtime orca-ide --version)" = "$pinned" ] || fail "orca-ide on the PATH is not the pinned $pinned"
in_runtime test ! -e "$home/.config/orca/.orca-remote" || fail "Orca installed an update into the home"
echo "    Orca $served, as pinned"

echo "==> git gets the forge token from the Secret's file (charts/dev's helper)"
# charts/dev's GIT_CONFIG_* for the forge's Service (dev.commonEnv), without ORCA_GITEA_TOKEN: Orca
# removes it from its terminals, where git runs.
forge_url=http://forge.example.com:3000
git_forge=(--env GIT_TERMINAL_PROMPT=0 --env GIT_CONFIG_COUNT=3
  --env "GIT_CONFIG_KEY_0=credential.$forge_url/.username" --env GIT_CONFIG_VALUE_0=dev
  --env "GIT_CONFIG_KEY_1=credential.$forge_url/.helper" --env GIT_CONFIG_VALUE_1=
  --env "GIT_CONFIG_KEY_2=credential.$forge_url/.helper"
  --env "GIT_CONFIG_VALUE_2=/usr/local/bin/orca-forge-file-credential $forge_mount/token")
[ "$(in_runtime stat -c '%a %u:%g' "$forge_mount/token")" = "440 0:1000" ] \
  || fail "the forge token's file is not 0440 root:1000 in the runtime"
# Captured, never printed: only whether the password is the token.
filled=$(printf 'protocol=http\nhost=forge.example.com:3000\n\n' \
  | docker exec -i "${git_forge[@]}" "$name" git credential fill 2>/dev/null) \
  || fail "git credential fill failed for the forge"
grep -qx 'username=dev' <<<"$filled" || fail "git does not give the forge's account name"
grep -qx "password=$forge_token" <<<"$filled" || fail "git does not give the token of the Secret's file to the forge"
other=$(printf 'protocol=https\nhost=elsewhere.example.com\n\n' \
  | docker exec -i "${git_forge[@]}" "$name" git credential fill 2>/dev/null || true)
! grep -q "$forge_token" <<<"$other" || fail "git gives the forge token to another host"
unset filled other
echo "    a non-empty password from $forge_mount/token, for the forge's URL only"

echo "==> No desktop library, agent, forge CLI or old update switch in the image"
libs=$(in_runtime sh -c 'ldconfig -p | grep -oE "lib(gtk-3|gdk-3|X11|xcb|nss3|gbm|asound|cups|atk-1|GL|EGL|drm)\.so[^ ]*" | sort -u' || true)
[ -z "$libs" ] || fail "desktop libraries in the image: $(echo "$libs" | xargs)"
for path in /usr/bin/Xvfb /usr/local/bin/claude /usr/local/bin/gh /opt/tea /opt/orca; do
  in_runtime test ! -e "$path" || fail "$path is in the image"
done
env_vars=$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$image")
for var in DISABLE_UPDATES DISABLE_AUTOUPDATER LIBGL_ALWAYS_SOFTWARE ORCA_NO_SANDBOX; do
  ! grep -q "^$var=" <<<"$env_vars" || fail "the image sets $var"
done
# The tea wrapper stays, for the tea the console installs into the home.
in_runtime tea --version >/dev/null 2>&1 && fail "tea runs although the home has none"

echo "==> The machine ID is on the home, and follows it"
[ "$(in_runtime readlink -f /etc/machine-id)" = "$home/.config/orca-machine-id" ] \
  || fail "/etc/machine-id resolves to $(in_runtime readlink -f /etc/machine-id), not the home"
machine_id=$(in_runtime cat /etc/machine-id)
[[ $machine_id =~ ^[0-9a-f]{32}$ ]] || fail "the machine ID is not 32 hexadecimal digits: '$machine_id'"

echo "==> The toolchain: $target"
if [ "$target" = orca-dev ]; then
  in_runtime sh -c 'printf "int main(void){return 0;}\n" | cc -x c -o /tmp/smoke - -lz && /tmp/smoke' \
    || fail "orca-dev cannot compile and link C with zlib"
else
  in_runtime sh -c 'command -v cc' >/dev/null && fail "the light image has a C compiler"
fi

echo "==> The console: its health endpoint, and no access without Cloudflare Access"
docker run --detach --name "$name-console" "${as_chart[@]}" --network "container:$name" \
  --mount "type=volume,source=$name-home,target=$home" \
  --env ORCA_PAIRING_ADDRESS=192.0.2.10 --env ORCA_CONSOLE_PORT=8093 \
  --env CF_ACCESS_TEAM_DOMAIN=https://example-team.cloudflareaccess.com \
  --env CF_ACCESS_AUD=smoke-test-placeholder \
  --entrypoint python3 "$image" /opt/orca-console/app.py >/dev/null
answered=''
for _ in $(seq 30); do
  if in_runtime curl -fsS -o /dev/null http://127.0.0.1:8093/healthz 2>/dev/null; then answered=1; break; fi
  sleep 1
done
[ -n "$answered" ] || { docker logs "$name-console" 2>&1 | tail -20 >&2; fail "the console's /healthz does not answer"; }
# Configured with a placeholder Access application: a request without a token is refused before
# any key is fetched.
status=$(in_runtime curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:8093/)
[ "$status" = 401 ] || fail "the console answers $status without a Cloudflare Access token, expected 401"
# Another container on the same home reads the same machine ID.
[ "$(docker exec "$name-console" cat /etc/machine-id)" = "$machine_id" ] \
  || fail "another container on the same home has another machine ID"
echo "OK: $image ($target)"
