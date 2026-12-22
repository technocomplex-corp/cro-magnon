#!/usr/bin/env bash
# Installs the `factory` command of a factory instance on the owner's machine.
#
#   curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
#     | bash -s -- git@github.com:<org>/<instance-repo>.git
#
# The instance repository can also be given in FACTORY_REPO instead of the argument.
#
# It installs nothing on the host: it checks the prerequisites (bash, git, Docker, access to
# the repository) and stops with what to do when one is missing. Then it clones the instance
# repository into ~/.local/share/factory/<repo name>, or updates the clone with
# `git pull --ff-only`, and writes the launcher ~/.local/bin/factory, which runs
# <clone>/factory with its arguments. Running it again updates both. It never discards local
# changes: it stops when the clone has uncommitted changes or has diverged.
#
# Compatible with bash 3.2 (macOS). Everything runs from main, called on the last line, so
# that `curl | bash` reads the whole script before running any of it.
set -euo pipefail

# Written on the launcher's second line, so that the installer only ever overwrites its own
# launcher.
LAUNCHER_MARKER='# Launcher written by the factory installer (cro-magnon install/factory.sh).'

usage() {
  cat <<'EOF'
Usage: install/factory.sh <instance repository>
       FACTORY_REPO=<instance repository> install/factory.sh

Installs or updates the `factory` command of a factory instance:
  - clones the repository into ~/.local/share/factory/<repo name>, or updates it with
    `git pull --ff-only`;
  - writes the launcher ~/.local/bin/factory.

Example, with your instance repository:
  curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
    | bash -s -- git@github.com:<org>/<instance-repo>.git
EOF
}

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

# Collected by the checks, so that every missing prerequisite is reported at once.
problems=''
problem() { problems="${problems}
  - $*"; }

# The repository name, from its URL: the last path component without `.git`.
repo_name() {
  local url=${1%/}
  url=${url%.git}
  url=${url##*/}
  url=${url##*:}
  printf '%s' "$url"
}

# The GitHub host of an SSH URL (git@github.com:org/repo.git or ssh://git@github.com/...),
# empty for any other URL.
github_ssh_host() {
  case $1 in
    git@github.com:* | ssh://git@github.com/* | ssh://git@github.com:*) printf 'github.com' ;;
    *) ;;
  esac
}

check_git() {
  if ! command -v git >/dev/null 2>&1; then
    problem "git is not installed. Install it (Ubuntu: sudo apt-get install git; macOS: xcode-select --install), then run the installer again."
    return 1
  fi
}

check_docker() {
  local out
  if ! command -v docker >/dev/null 2>&1; then
    problem "Docker is not installed. Install Docker Engine (Ubuntu: https://docs.docker.com/engine/install/ubuntu/) or Docker Desktop (macOS: https://docs.docker.com/desktop/setup/install/mac-install/), then run the installer again."
    return 0
  fi
  if out=$(docker info 2>&1 </dev/null); then
    return 0
  fi
  case $out in
    *"permission denied"* | *"Permission denied"*)
      # shellcheck disable=SC2016 # $USER is for the user to type.
      problem 'Docker is installed but your user cannot reach the daemon. Add yourself to the docker group: sudo usermod -aG docker "$USER", then log out and back in (or run: newgrp docker), and run the installer again.'
      ;;
    *)
      problem "The Docker daemon is not reachable (docker info failed). Start Docker (Ubuntu: sudo systemctl start docker; macOS: open Docker Desktop), then run the installer again."
      ;;
  esac
}

# SSH access to GitHub, for a GitHub SSH URL. GitHub answers `ssh -T` with exit code 1 even
# when the key is accepted, so the check reads the message instead.
check_github_ssh() {
  local out
  if ! command -v ssh >/dev/null 2>&1; then
    problem "ssh is not installed. Install the OpenSSH client (Ubuntu: sudo apt-get install openssh-client), then run the installer again."
    return 1
  fi
  out=$(ssh -T -o BatchMode=yes -o ConnectTimeout=10 git@github.com 2>&1 </dev/null) || true
  case $out in
    *"successfully authenticated"*) return 0 ;;
    *"Host key verification failed"*)
      problem "github.com is not in your known SSH hosts. Run: ssh -T git@github.com, check the fingerprint against https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints, accept it, then run the installer again."
      ;;
    *"Permission denied"*)
      problem "GitHub refused your SSH key. Create a key if needed (ssh-keygen -t ed25519), add the public key to your GitHub account (https://github.com/settings/keys), check with: ssh -T git@github.com, then run the installer again."
      ;;
    *)
      problem "SSH access to GitHub failed (ssh -T git@github.com said: ${out:-nothing}). Check your network and SSH setup, then run the installer again."
      ;;
  esac
  return 1
}

check_repo_access() {
  if ! git ls-remote --exit-code "$1" HEAD >/dev/null 2>&1 </dev/null; then
    problem "Cannot read the repository $1. Check its URL and that your GitHub account has access to it, then run the installer again."
  fi
}

check_prerequisites() {
  local repo=$1 git_ok=1 ssh_ok=1
  check_git || git_ok=0
  check_docker
  if [ -n "$(github_ssh_host "$repo")" ]; then
    check_github_ssh || ssh_ok=0
  fi
  if [ "$git_ok" = 1 ] && [ "$ssh_ok" = 1 ]; then
    check_repo_access "$repo"
  fi
  if [ -n "$problems" ]; then
    printf 'ERROR: a prerequisite is missing, nothing was installed:%s\n' "$problems" >&2
    exit 1
  fi
}

# Clones the repository, or updates an existing clone without ever discarding local work.
sync_clone() {
  local repo=$1 clone=$2 origin upstream ahead behind
  if [ ! -e "$clone" ]; then
    info "Cloning $repo into $clone"
    mkdir -p "$(dirname "$clone")"
    git clone --quiet "$repo" "$clone" </dev/null
    return 0
  fi

  [ -d "$clone/.git" ] || die "$clone exists but is not a Git clone. Move it away, then run the installer again."
  origin=$(git -C "$clone" remote get-url origin 2>/dev/null) || origin=''
  [ "$origin" = "$repo" ] ||
    die "$clone is a clone of '${origin:-no origin}', not of $repo. Move it away, or run the installer with that repository, then run it again."
  if [ -n "$(git -C "$clone" status --porcelain --untracked-files=no)" ]; then
    die "$clone has uncommitted changes. Commit or stash them (git -C '$clone' status), then run the installer again. Nothing was changed."
  fi
  upstream=$(git -C "$clone" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null) ||
    die "$clone is not on a branch that tracks a remote branch. Check out the default branch (git -C '$clone' checkout main), then run the installer again."

  info "Updating $clone ($upstream)"
  git -C "$clone" fetch --quiet origin </dev/null
  behind=$(git -C "$clone" rev-list --count 'HEAD..@{upstream}')
  ahead=$(git -C "$clone" rev-list --count '@{upstream}..HEAD')
  if [ "$ahead" != 0 ] && [ "$behind" != 0 ]; then
    die "$clone has diverged from $upstream ($ahead local and $behind remote commits). Rebase or merge it yourself (git -C '$clone' pull --rebase), then run the installer again. Nothing was changed."
  fi
  if [ "$ahead" != 0 ]; then
    warn "$clone has $ahead commit(s) not pushed to $upstream."
  fi
  git -C "$clone" pull --quiet --ff-only </dev/null
}

write_launcher() {
  local clone=$1 bin_dir=$2 launcher="$2/factory" tmp
  if [ -e "$launcher" ] && ! sed -n 2p "$launcher" 2>/dev/null | grep -qxF "$LAUNCHER_MARKER"; then
    die "$launcher exists and was not written by this installer. Move it away, then run the installer again."
  fi
  mkdir -p "$bin_dir"
  tmp=$(mktemp "$bin_dir/.factory.XXXXXX")
  {
    printf '#!/usr/bin/env bash\n'
    printf '%s\n' "$LAUNCHER_MARKER"
    printf '# Run the installer again to update it. It runs the instance clone'"'"'s factory command.\n'
    printf 'exec %q "$@"\n' "$clone/factory"
  } >"$tmp"
  chmod 755 "$tmp"
  mv -f "$tmp" "$launcher"
  info "Launcher written: $launcher"
}

check_path() {
  local bin_dir=$1 rc
  case ":$PATH:" in
    *":$bin_dir:"*) return 0 ;;
    *) ;;
  esac
  # The file names are shown to the user, not expanded.
  # shellcheck disable=SC2088
  case ${SHELL:-} in
    */zsh) rc='~/.zshrc' ;;
    */bash) if [ "$(uname -s)" = Darwin ]; then rc='~/.bash_profile'; else rc='~/.bashrc'; fi ;;
    *) rc='your shell startup file' ;;
  esac
  # shellcheck disable=SC2016 # $HOME and $PATH are for the user to type.
  warn "$bin_dir is not in your PATH. Add this line to $rc, then open a new shell:
  export PATH=\"\$HOME/.local/bin:\$PATH\""
}

main() {
  local repo name clone bin_dir
  case ${1:-} in
    -h | --help)
      usage
      return 0
      ;;
    *) ;;
  esac
  [ "$#" -le 1 ] || {
    usage >&2
    die "expected one argument, the instance repository."
  }
  repo=${1:-${FACTORY_REPO:-}}
  if [ -z "$repo" ]; then
    usage >&2
    die "no instance repository given: pass it as the argument or in FACTORY_REPO."
  fi
  [ -n "${HOME:-}" ] || die "HOME is not set."
  name=$(repo_name "$repo")
  case $name in
    '' | . | .. | *[!A-Za-z0-9._-]*) die "cannot read a repository name from '$repo'." ;;
    *) ;;
  esac
  clone="$HOME/.local/share/factory/$name"
  bin_dir="$HOME/.local/bin"

  check_prerequisites "$repo"
  sync_clone "$repo" "$clone"
  [ -x "$clone/factory" ] || die "$clone has no executable factory command at its root: is $repo a factory instance repository?"
  write_launcher "$clone" "$bin_dir"
  check_path "$bin_dir"
  info "Done. Run: factory --help"
}

main "$@"
