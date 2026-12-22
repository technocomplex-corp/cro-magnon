#!/usr/bin/env bash
# Tests install/factory.sh against a local bare repository instead of GitHub, in a temporary
# HOME, with a stub `docker`. Needs bash and git. Runs the installer with /bin/bash, which is
# bash 3.2 on macOS. Compatible with bash 3.2.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
installer="$root/install/factory.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_NOSYSTEM=1

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

# Tools the installer may use, without docker: each test picks its docker stub.
tools="$work/tools"
mkdir -p "$tools"
for cmd in bash git ssh mkdir dirname sed grep mktemp chmod mv cat env rm rmdir uname; do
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

# The instance repository: a bare repository with a `factory` command, and a working copy
# that pushes to it.
upstream="$work/remote/instance.git"
git init --quiet --bare -b main "$upstream"
src="$work/src"
git init --quiet -b main "$src"
cat >"$src/factory" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = --help ]; then
  echo "factory help (version $(cat "$(dirname "$0")/VERSION"))"
  exit 0
fi
echo "factory args: $*"
EOF
chmod 755 "$src/factory"
echo 1 >"$src/VERSION"
git -C "$src" add -A
git -C "$src" commit --quiet -m v1
git -C "$src" push --quiet "$upstream" main

home="$work/home"
clone="$home/.local/share/factory/instance"
launcher="$home/.local/bin/factory"
out="$work/out"

# Runs the installer from standard input, as `curl ... | bash -s -- <repo>` does.
# Usage: install <docker stub dir> [installer arguments]
install() {
  local docker=$1
  shift
  HOME="$home" PATH="$work/$docker:$tools" SHELL=/bin/bash \
    /bin/bash -s -- "$@" <"$installer" >"$out" 2>&1
}
expect_failure() { # message, then install arguments
  local message=$1
  shift
  if install "$@"; then
    cat "$out" >&2
    fail "the installer succeeded, expected: $message"
  fi
  grep -qF "$message" "$out" || {
    cat "$out" >&2
    fail "missing message: $message"
  }
}
push_version() {
  echo "$1" >"$src/VERSION"
  git -C "$src" commit --quiet -am "v$1"
  git -C "$src" push --quiet "$upstream" main
}
run_factory() { # from another directory, with the launcher in PATH
  (cd "$work" && HOME="$home" PATH="$home/.local/bin:$tools" factory "$@")
}

echo "==> no repository given"
expect_failure "no instance repository given" docker-ok
[ ! -e "$home" ] || fail "something was installed"

echo "==> missing prerequisites"
expect_failure "Docker is not installed" docker-none "$upstream"
expect_failure "sudo usermod -aG docker" docker-denied "$upstream"
expect_failure "The Docker daemon is not reachable" docker-down "$upstream"
expect_failure "Cannot read the repository" docker-ok "$work/remote/missing.git"
[ ! -e "$home" ] || fail "something was installed"

echo "==> not an instance repository"
git init --quiet -b main "$work/app"
echo app >"$work/app/README"
git -C "$work/app" add README
git -C "$work/app" commit --quiet -m app
git clone --quiet --bare "$work/app" "$work/remote/app.git"
expect_failure "has no executable factory command" docker-ok "$work/remote/app.git"
[ ! -e "$home/.local/share/factory/app" ] || fail "the clone of a wrong repository was left behind"
[ -z "$(ls -A "$home/.local/share/factory")" ] || fail "a temporary clone was left behind"

echo "==> first install"
install docker-ok "$upstream" || {
  cat "$out" >&2
  fail "the installer failed"
}
[ -x "$launcher" ] || fail "no launcher"
grep -qF "is not in your PATH" "$out" || fail "no PATH warning"
run_factory --help | grep -qxF "factory help (version 1)" || fail "factory --help through the launcher"
[ "$(run_factory a 'b c')" = "factory args: a b c" ] || fail "arguments through the launcher"

echo "==> update, with FACTORY_REPO and the launcher's directory in PATH"
push_version 2
HOME="$home" PATH="$home/.local/bin:$work/docker-ok:$tools" FACTORY_REPO="$upstream" \
  /bin/bash "$installer" >"$out" 2>&1 || {
  cat "$out" >&2
  fail "the update failed"
}
! grep -qF "is not in your PATH" "$out" || fail "PATH warning although the directory is in PATH"
run_factory --help | grep -qxF "factory help (version 2)" || fail "not updated"

echo "==> local changes are kept"
echo local >"$clone/VERSION"
push_version 3
expect_failure "has uncommitted changes" docker-ok "$upstream"
[ "$(cat "$clone/VERSION")" = local ] || fail "local changes lost"
git -C "$clone" checkout --quiet -- VERSION

echo "==> diverged clone"
echo "local commit" >"$clone/LOCAL"
git -C "$clone" add LOCAL
git -C "$clone" commit --quiet -m local
expect_failure "has diverged" docker-ok "$upstream"
[ -f "$clone/LOCAL" ] || fail "local commit lost"
git -C "$clone" reset --quiet --hard origin/main

echo "==> local commit not pushed, nothing new upstream"
install docker-ok "$upstream" || fail "the update failed"
git -C "$clone" commit --quiet --allow-empty -m local
install docker-ok "$upstream" || {
  cat "$out" >&2
  fail "the update failed with a local commit"
}
grep -qF "not pushed" "$out" || fail "no warning about the local commit"
git -C "$clone" reset --quiet --hard origin/main

echo "==> same repository, another spelling"
install docker-ok "$upstream/" || {
  cat "$out" >&2
  fail "the update with a trailing slash failed"
}

echo "==> clone of another repository"
git clone --quiet --bare "$upstream" "$work/remote/other/instance.git"
expect_failure "is a clone of" docker-ok "$work/remote/other/instance.git"

echo "==> second instance"
git clone --quiet --bare "$upstream" "$work/remote/second.git"
install docker-ok "$work/remote/second.git" || fail "the second instance failed"
grep -qF "ran another instance's clone" "$out" || fail "no warning when the launcher changes instance"
grep -qF "/second/factory" "$launcher" || fail "launcher not pointed at the second instance"
install docker-ok "$upstream" >/dev/null || fail "switching back failed"

echo "==> launcher not written by the installer"
printf '#!/bin/sh\necho mine\n' >"$launcher"
expect_failure "was not written by this installer" docker-ok "$upstream"
[ "$(cat "$launcher")" = "$(printf '#!/bin/sh\necho mine')" ] || fail "foreign launcher overwritten"
rm "$launcher"
install docker-ok "$upstream" || fail "the installer failed"
run_factory --help | grep -qxF "factory help (version 3)" || fail "launcher not rewritten"

echo "OK"
