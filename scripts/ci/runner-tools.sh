#!/usr/bin/env bash
# Installs, in a job of the forge's CI, the tools that GitHub's Ubuntu runner image has and the
# forge runner's job image (label `docker`: Debian, as root) does not. The workflows of
# .forgejo/workflows/ call it as their first step with the tools they need. A tool already on
# the PATH is left as it is (label `host`: the factory's tools image, which has most of them, as
# UID 1000 on a read-only root filesystem: the downloads go to ~/.local/bin there).
#
# Usage: scripts/ci/runner-tools.sh TOOL...
#   Debian packages: shellcheck, python3, pipx, jq, openssl, docker (the client and buildx),
#     from the Debian mirrors over https
#   checked downloads: yq (mikefarah/yq v4), kubectl, helm
#
# Every download is checked against its pinned checksum. Versions paired with a checksum are
# updated by hand, together with their checksum (the same versions as the toolbox and the tools
# image).
set -euo pipefail

YQ_VERSION=v4.55.1
YQ_SHA256=6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
KUBECTL_VERSION=v1.37.4
KUBECTL_SHA256=dbb78632a3ce9f64c5dbe98bf4200d3063ef67f806745cdf95caf0e1497f4ca8
HELM_VERSION=v4.3.3
HELM_SHA256=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656

[ "$#" -gt 0 ] || { echo "usage: $0 TOOL..." >&2; exit 2; }

packages=() downloads=()
for tool in "$@"; do
  # docker: the client alone is not enough, the checks build with buildx.
  if command -v "$tool" >/dev/null 2>&1 \
    && { [ "$tool" != docker ] || docker buildx version >/dev/null 2>&1; }; then
    continue
  fi
  case $tool in
    shellcheck | python3 | pipx | jq | openssl) packages+=("$tool") ;;
    docker) packages+=(docker-cli docker-buildx) ;;
    yq | kubectl | helm) downloads+=("$tool") ;;
    *) echo "error: unknown tool $tool" >&2; exit 2 ;;
  esac
done

# Root in the job container; sudo where a runner runs the job as a user and has it.
as_root=()
[ "$(id -u)" = 0 ] || ! command -v sudo >/dev/null 2>&1 || as_root=(sudo)
if [ "${#packages[@]}" -gt 0 ]; then
  if [ "$(id -u)" != 0 ] && [ "${#as_root[@]}" = 0 ]; then
    echo "error: ${packages[*]} missing, and no root to install them (use runs-on: docker)" >&2
    exit 1
  fi
  # The Debian mirrors over https, not the image's http: a network that drops port 80 to the
  # mirror's address must not break the checks (#116). The job image (node:*-trixie) has
  # ca-certificates; without them apt could not check the mirror's certificate.
  sources=()
  for file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    if [ -f "$file" ] && grep -qE 'http://(deb|security)\.debian\.org/' "$file"; then sources+=("$file"); fi
  done
  if [ "${#sources[@]}" -gt 0 ]; then
    if [ ! -s /etc/ssl/certs/ca-certificates.crt ]; then
      echo "error: no CA certificates (/etc/ssl/certs/ca-certificates.crt) for apt over https: use a job image with ca-certificates" >&2
      exit 1
    fi
    "${as_root[@]}" sed -i -E 's#http://(deb|security)\.debian\.org/#https://\1.debian.org/#g' "${sources[@]}"
  fi
  export DEBIAN_FRONTEND=noninteractive
  "${as_root[@]}" apt-get update -qq
  "${as_root[@]}" apt-get install -y -qq --no-install-recommends "${packages[@]}" >/dev/null
fi

if [ "${#downloads[@]}" -gt 0 ] && [ "$(uname -m)" != x86_64 ]; then
  echo "error: the pinned downloads are for x86_64" >&2
  exit 1
fi
# /usr/local/bin when it can be written (as root, by sudo or as is), else ~/.local/bin.
bin=/usr/local/bin
if [ -w "$bin" ]; then
  as_root=()
elif [ "$(id -u)" != 0 ] && [ "${#as_root[@]}" = 0 ]; then
  bin=$HOME/.local/bin
  mkdir -p "$bin"
  [ -z "${GITHUB_PATH:-}" ] || echo "$bin" >>"$GITHUB_PATH"
  export PATH=$bin:$PATH
fi
fetch() { # URL SHA256 DESTINATION [MEMBER]: MEMBER of the .tar.gz at URL, or the file itself
  local tmp dir
  tmp=$(mktemp)
  curl -fsSL --retry 3 -o "$tmp" "$1"
  echo "$2  $tmp" | sha256sum --check --strict --quiet
  if [ -n "${4:-}" ]; then
    dir=$(mktemp -d)
    tar -xzf "$tmp" -C "$dir" "$4"
    mv "$dir/$4" "$tmp"
    rm -rf "$dir"
  fi
  "${as_root[@]}" install -m 0755 "$tmp" "$3"
  rm -f "$tmp"
}
for tool in "${downloads[@]}"; do
  case $tool in
    yq) fetch "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64" "$YQ_SHA256" "$bin/yq" ;;
    helm) fetch "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" "$HELM_SHA256" "$bin/helm" linux-amd64/helm ;;
    kubectl) fetch "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" "$KUBECTL_SHA256" "$bin/kubectl" ;;
  esac
done
echo "Tools: $*"
