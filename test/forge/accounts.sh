#!/usr/bin/env bash
# Permission tests of the forge's accounts and protections (docs/forge.md#tests), run on pull
# requests: starts a throwaway Forgejo in a container, with the forge package's image and the
# settings of values/forgejo/values.yaml, then runs test/forge/accounts_test.py against it with the
# configuration the forge-config chart renders from its default values. Nothing runs on a cluster.
#
# Requires: docker, helm, yq (v4), python3, git, curl, openssl.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
name="forge-accounts-test-$$"
trap 'docker rm -f "$name" > /dev/null 2>&1 || true; rm -rf "$out"' EXIT

# The Forgejo version of the package (test/forge/check.sh checks that they agree).
image="code.forgejo.org/forgejo/forgejo:$(yq '.forgejo.image.tag' "$root/charts/forge-backup/values.yaml")"

echo "==> The configuration of the forge-config chart"
helm template forge-config "$root/charts/forge-config" --namespace forgejo \
  --show-only templates/configmap.yaml | yq '.data["config.json"]' > "$out/config.json"

echo "==> A throwaway Forgejo ($image)"
# Every setting of the package's app.ini (gitea.config), as Forgejo's environment variables: the
# ones that matter here are the forks' repository limit, no registration and private repositories.
env_args=()
# shellcheck disable=SC2016 # $s is a yq variable
while IFS=$'\t' read -r section key value; do
  env_args+=(--env "FORGEJO__${section//./_0X2E_}__${key}=${value}")
done < <(yq -r '.gitea.config | to_entries | .[] | .key as $s | .value | to_entries | .[] | [$s, .key, .value] | @tsv' \
  "$root/values/forgejo/values.yaml")
docker run --detach --name "$name" --publish 127.0.0.1::3000 \
  "${env_args[@]}" \
  --env FORGEJO__security__INSTALL_LOCK=true \
  --env FORGEJO__server__ROOT_URL=http://127.0.0.1:3000/ \
  --env FORGEJO__log__LEVEL=Warn \
  "$image" > /dev/null
port="$(docker port "$name" 3000/tcp | head -1 | sed 's/.*://')"
url="http://127.0.0.1:$port"
for _ in $(seq 60); do
  curl -fsS -o /dev/null "$url/api/healthz" 2> /dev/null && break
  sleep 2
done
curl -fsS -o /dev/null "$url/api/healthz" || { docker logs "$name" >&2; echo "FAIL: Forgejo did not start" >&2; exit 1; }
# shellcheck disable=SC2016 # expanded in the container
grep -q ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT <(docker exec "$name" sh -c 'cat "$GITEA_APP_INI"') \
  || { echo "FAIL: the settings of values/forgejo/values.yaml did not reach app.ini" >&2; exit 1; }

admin_password="$(openssl rand -hex 16)"
docker exec "$name" gitea admin user create --admin --username forge-admin \
  --password "$admin_password" --email forge-admin@example.com --must-change-password=false > /dev/null

echo "==> Permission tests"
FORGE_URL="$url" FORGEJO_ADMIN_USERNAME=forge-admin FORGEJO_ADMIN_PASSWORD="$admin_password" \
  python3 "$root/test/forge/accounts_test.py" "$out/config.json"
