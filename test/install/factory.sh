#!/usr/bin/env bash
# Tests install/factory.sh against a local bare repository instead of ai-factory on GitHub
# (TECHNOCOMPLEX_REPO), in a temporary HOME, with a stub `docker`. Needs bash and git. Runs the
# installer with /bin/bash, which is bash 3.2 on macOS. Compatible with bash 3.2.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
installer="$root/install/factory.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_NOSYSTEM=1
# The defaults of HOME, not those of the machine running the test (CI runners set some).
unset XDG_CONFIG_HOME

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

# Tools the installer may use, without docker: each test picks its docker stub.
tools="$work/tools"
mkdir -p "$tools"
for cmd in bash git ssh mkdir dirname sed grep mktemp chmod mv cat env rm rmdir uname tail; do
  path=$(command -v "$cmd") || continue
  ln -s "$path" "$tools/$cmd"
done

stub_docker() { # dir, then the stub's body
  mkdir -p "$1"
  printf '#!/bin/sh\n%s\n' "$2" >"$1/docker"
  chmod 755 "$1/docker"
}
stub_docker "$work/docker-ok" 'exit 0'
stub_docker "$work/docker-denied" 'echo "permission denied while trying to connect to the Docker daemon socket" >&2; exit 1'
stub_docker "$work/docker-down" 'echo "Cannot connect to the Docker daemon. Is the docker daemon running?" >&2; exit 1'

# ai-factory: a bare repository with a `technocomplex/technocomplex` command, and a working copy
# that pushes to it.
upstream="$work/remote/ai-factory.git"
git init --quiet --bare -b main "$upstream"
src="$work/src"
git init --quiet -b main "$src"
mkdir "$src/technocomplex"
cat >"$src/technocomplex/technocomplex" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = --help ]; then
  echo "technocomplex help (version $(cat "$(dirname "$0")/../VERSION"))"
  exit 0
fi
echo "technocomplex args: $*"
EOF
chmod 755 "$src/technocomplex/technocomplex"
echo 1 >"$src/VERSION"
git -C "$src" add -A
git -C "$src" commit --quiet -m v1
git -C "$src" push --quiet "$upstream" main

home="$work/home"
clone="$home/.local/share/technocomplex/ai-factory"
launcher="$home/.local/bin/technocomplex"
config="$home/.config/technocomplex/config.yaml"
out="$work/out"

# Runs the installer from standard input, as `curl ... | bash -s -- <options>` does.
# Usage: install <docker stub dir> [installer arguments]; REPO is the repository to clone.
REPO=$upstream
install() {
  local docker=$1
  shift
  HOME="$home" PATH="$work/$docker:$tools" SHELL=/bin/bash TECHNOCOMPLEX_REPO="$REPO" \
    /bin/bash -s -- "$@" <"$installer" >"$out" 2>&1
}
expect_failure() { # message, then install arguments
  local message=$1
  shift
  if install "$@"; then
    cat "$out" >&2
    fail "the installer succeeded, expected: $message"
  fi
  grep -qF -- "$message" "$out" || {
    cat "$out" >&2
    fail "missing message: $message"
  }
}
push_version() {
  echo "$1" >"$src/VERSION"
  git -C "$src" commit --quiet -am "v$1"
  git -C "$src" push --quiet "$upstream" main
}
run_technocomplex() { # from another directory, with the launcher in PATH
  (cd "$work" && HOME="$home" PATH="$home/.local/bin:$tools" technocomplex "$@")
}

echo "==> wrong usage"
expect_failure "unknown option --bogus" docker-ok --bogus
expect_failure "--context needs a value" docker-ok --context
[ ! -e "$home" ] || fail "something was installed"

echo "==> missing prerequisites"
expect_failure "Docker is not installed" docker-none
expect_failure "sudo usermod -aG docker" docker-denied
expect_failure "The Docker daemon is not reachable" docker-down
REPO="$work/remote/missing.git" expect_failure "Cannot read the repository" docker-ok
[ ! -e "$home" ] || fail "something was installed"

echo "==> not ai-factory"
git init --quiet -b main "$work/app"
echo app >"$work/app/README"
git -C "$work/app" add README
git -C "$work/app" commit --quiet -m app
git clone --quiet --bare "$work/app" "$work/remote/app.git"
REPO="$work/remote/app.git" expect_failure "has no executable technocomplex/technocomplex" docker-ok
[ ! -e "$home/.local/share/technocomplex/app" ] || fail "the clone of a wrong repository was left behind"
[ -z "$(ls -A "$home/.local/share/technocomplex")" ] || fail "a temporary clone was left behind"
[ ! -e "$config" ] || fail "a config file was written"

echo "==> first install, with the former launcher of factory"
mkdir -p "$home/.local/bin" "$home/.local/share/factory/instance"
printf '#!/usr/bin/env bash\n# Launcher written by the factory installer (cro-magnon install/factory.sh).\nexec /x/factory "$@"\n' \
  >"$home/.local/bin/factory"
install docker-ok --instance-file '/src/my "instance"/factory.yaml' --context ctx \
  git@example.com:org/instance.git --instance-repository https://forge.example.com/org/instance.git || {
  cat "$out" >&2
  fail "the installer failed"
}
[ -x "$launcher" ] || fail "no launcher"
grep -qF "is not in your PATH" "$out" || fail "no PATH warning"
grep -qF "launcher of the former factory command" "$out" || fail "no message about the former launcher"
grep -qF "clones of the former factory command are still in" "$out" || fail "no warning about the former clones"
[ -d "$home/.local/share/factory/instance" ] || fail "the former clone was removed"
[ ! -e "$home/.local/bin/factory" ] || fail "the former launcher was not removed"
# A `factory` the installer did not write stays.
printf '#!/bin/sh\necho mine\n' >"$home/.local/bin/factory"
run_technocomplex --help | grep -qxF "technocomplex help (version 1)" || fail "technocomplex --help through the launcher"
[ "$(run_technocomplex a 'b c')" = "technocomplex args: a b c" ] || fail "arguments through the launcher"
grep -qxF '  file: "/src/my \"instance\"/factory.yaml"' "$config" || {
  cat "$config" >&2
  fail "config: instance.file"
}
grep -qxF '    - "git@example.com:org/instance.git"' "$config" || fail "config: first repository"
grep -qxF '    - "https://forge.example.com/org/instance.git"' "$config" || fail "config: second repository"
grep -qxF 'context: "ctx"' "$config" || fail "config: context"
grep -qxF '# kubeconfig: ~/.kube/config' "$config" || fail "config: kubeconfig left as a comment"
if command -v yq >/dev/null 2>&1; then
  [ "$(yq eval '.instance.file' "$config")" = '/src/my "instance"/factory.yaml' ] || fail "config: not valid YAML"
  [ "$(yq eval '.instance.repositories | length' "$config")" = 2 ] || fail "config: repositories"
fi

echo "==> update, the config file kept, the launcher's directory in PATH"
push_version 2
cp "$config" "$work/config.before"
HOME="$home" PATH="$home/.local/bin:$work/docker-ok:$tools" TECHNOCOMPLEX_REPO="$upstream" \
  /bin/bash "$installer" --context other >"$out" 2>&1 || {
  cat "$out" >&2
  fail "the update failed"
}
! grep -qF "is not in your PATH" "$out" || fail "PATH warning although the directory is in PATH"
[ "$(cat "$home/.local/bin/factory")" = "$(printf '#!/bin/sh\necho mine')" ] || fail "a foreign factory was changed"
grep -qF "exists and is kept as it is" "$out" || fail "no warning that the options are not written"
cmp -s "$config" "$work/config.before" || fail "the config file was changed"
run_technocomplex --help | grep -qxF "technocomplex help (version 2)" || fail "not updated"

echo "==> a config file without options, in XDG_CONFIG_HOME"
HOME="$home" XDG_CONFIG_HOME="$work/xdg" PATH="$work/docker-ok:$tools" TECHNOCOMPLEX_REPO="$upstream" \
  /bin/bash "$installer" >"$out" 2>&1 || {
  cat "$out" >&2
  fail "the installer failed"
}
grep -qxF '  # file: ~/src/<instance-repo>/factory.yaml' "$work/xdg/technocomplex/config.yaml" || fail "XDG config file"

echo "==> relative paths are written absolute"
mkdir -p "$work/rel"
# shellcheck disable=SC2088 # A literal ~, which the installer must keep.
(cd "$work/rel" && HOME="$home" XDG_CONFIG_HOME="$work/xdg-rel" PATH="$work/docker-ok:$tools" \
  TECHNOCOMPLEX_REPO="$upstream" /bin/bash "$installer" --instance-file instance/factory.yaml \
  --kubeconfig '~/kube' >"$out" 2>&1) || {
  cat "$out" >&2
  fail "the installer failed"
}
grep -qxF "  file: \"$work/rel/instance/factory.yaml\"" "$work/xdg-rel/technocomplex/config.yaml" || fail "relative instance.file"
grep -qxF 'kubeconfig: "~/kube"' "$work/xdg-rel/technocomplex/config.yaml" || fail "~ not kept"

echo "==> the kubeconfig in Infisical: a new config file, then one that had a kubeconfig"
HOME="$home" XDG_CONFIG_HOME="$work/xdg-ks" PATH="$work/docker-ok:$tools" TECHNOCOMPLEX_REPO="$upstream" \
  /bin/bash "$installer" --kubeconfig-secret-domain https://infisical.example.com \
  --kubeconfig-secret-project project-1 >"$out" 2>&1 || {
  cat "$out" >&2
  fail "the installer failed"
}
ks_config="$work/xdg-ks/technocomplex/config.yaml"
grep -qx 'kubeconfigSecret:' "$ks_config" || fail "no kubeconfigSecret block"
grep -qx '  projectId: "project-1"' "$ks_config" || fail "projectId"
if grep -q '^kubeconfig:' "$ks_config"; then fail "a kubeconfig line next to kubeconfigSecret"; fi
cp "$config" "$work/with-kubeconfig.yaml"
printf 'kubeconfig: "/x/kube"\n' >>"$config"
HOME="$home" PATH="$work/docker-ok:$tools" TECHNOCOMPLEX_REPO="$upstream" /bin/bash "$installer" \
  --kubeconfig-secret-domain https://infisical.example.com --kubeconfig-secret-project project-2 \
  --kubeconfig-secret-environment dev >"$out" 2>&1 || {
  cat "$out" >&2
  fail "the update with the kubeconfig-secret options failed"
}
grep -qF "kubeconfigSecret added" "$out" || fail "no message about the added block"
grep -qx '# kubeconfig (replaced by kubeconfigSecret below): "/x/kube"' "$config" || fail "the kubeconfig line was not commented out"
grep -qx '  environment: "dev"' "$config" || fail "environment"
if command -v yq >/dev/null 2>&1; then
  [ "$(yq eval '.kubeconfigSecret.projectId' "$config")" = project-2 ] || fail "config: not valid YAML"
fi
cp "$config" "$work/after-ks.yaml"
HOME="$home" PATH="$work/docker-ok:$tools" TECHNOCOMPLEX_REPO="$upstream" /bin/bash "$installer" \
  --kubeconfig-secret-domain https://infisical.example.com --kubeconfig-secret-project project-3 >"$out" 2>&1 \
  || fail "the second update failed"
grep -qF "already has a kubeconfigSecret block" "$out" || fail "no warning about the existing block"
cmp -s "$config" "$work/after-ks.yaml" || fail "an existing kubeconfigSecret block was changed"
# A config file without a line break at its end: the block starts on a line of its own.
printf 'context: "prod"' >"$config"
HOME="$home" PATH="$work/docker-ok:$tools" TECHNOCOMPLEX_REPO="$upstream" /bin/bash "$installer" \
  --kubeconfig-secret-domain https://infisical.example.com --kubeconfig-secret-project project-4 >"$out" 2>&1 \
  || fail "the update of a config file without a final line break failed"
grep -qx 'context: "prod"' "$config" || fail "the block was glued to the last line: $(cat "$config")"
cp "$work/with-kubeconfig.yaml" "$config"
expect_failure "needs --kubeconfig-secret-domain" docker-ok --kubeconfig-secret-project p
expect_failure "need --kubeconfig-secret-project" docker-ok --kubeconfig-secret-domain https://infisical.example.com
expect_failure "not both" docker-ok --kubeconfig /k --kubeconfig-secret-domain https://i.example.com --kubeconfig-secret-project p

echo "==> local changes are kept"
echo local >"$clone/VERSION"
push_version 3
expect_failure "has uncommitted changes" docker-ok
[ "$(cat "$clone/VERSION")" = local ] || fail "local changes lost"
git -C "$clone" checkout --quiet -- VERSION

echo "==> diverged clone"
echo "local commit" >"$clone/LOCAL"
git -C "$clone" add LOCAL
git -C "$clone" commit --quiet -m local
expect_failure "has diverged" docker-ok
[ -f "$clone/LOCAL" ] || fail "local commit lost"
git -C "$clone" reset --quiet --hard origin/main

echo "==> local commit not pushed, nothing new upstream"
install docker-ok || fail "the update failed"
git -C "$clone" commit --quiet --allow-empty -m local
install docker-ok || {
  cat "$out" >&2
  fail "the update failed with a local commit"
}
grep -qF "not pushed" "$out" || fail "no warning about the local commit"
git -C "$clone" reset --quiet --hard origin/main

echo "==> same repository, another spelling"
REPO="$upstream/" install docker-ok || {
  cat "$out" >&2
  fail "the update with a trailing slash failed"
}

echo "==> clone of another repository"
git clone --quiet --bare "$upstream" "$work/remote/other/ai-factory.git"
REPO="$work/remote/other/ai-factory.git" expect_failure "is a clone of" docker-ok

echo "==> another clone"
git clone --quiet --bare "$upstream" "$work/remote/fork.git"
REPO="$work/remote/fork.git" install docker-ok || fail "the fork failed"
grep -qF "ran another clone" "$out" || fail "no warning when the launcher changes clone"
grep -qF "/fork/technocomplex/technocomplex" "$launcher" || fail "launcher not pointed at the fork"
install docker-ok >/dev/null || fail "switching back failed"

echo "==> launcher not written by the installer"
printf '#!/bin/sh\necho mine\n' >"$launcher"
expect_failure "was not written by this installer" docker-ok
[ "$(cat "$launcher")" = "$(printf '#!/bin/sh\necho mine')" ] || fail "foreign launcher overwritten"
rm "$launcher"
install docker-ok || fail "the installer failed"
run_technocomplex --help | grep -qxF "technocomplex help (version 3)" || fail "launcher not rewritten"

echo "OK"
