#!/usr/bin/env bash
# Installs `technocomplex`, the factory command, on the owner's machine.
#
#   curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
#     | bash -s -- [--instance-file PATH] [--instance-repository URL]... [--kubeconfig PATH] [--context NAME]
#                  [--kubeconfig-secret-domain URL --kubeconfig-secret-project ID
#                   [--kubeconfig-secret-environment SLUG] [--kubeconfig-secret-key NAME]]
#
# The options fill the config file the installer writes when there is none: they name the
# instance (a local clone, or the repositories to clone) and the cluster's kubeconfig (a file, or
# the Infisical project that holds it). A lone argument is an instance repository, as for the
# former `factory` installer. An existing config file is kept, except that the kubeconfig-secret
# options add their kubeconfigSecret block to one that has none.
#
# It installs nothing on the host: it checks the prerequisites (git, Docker, access to
# ai-factory) and stops with what to do when one is missing. Then it clones ai-factory, which
# holds the command, into ~/.local/share/technocomplex/<repo name>, or updates the clone with
# `git pull --ff-only`; writes the launcher ~/.local/bin/technocomplex, which runs
# <clone>/technocomplex/technocomplex with its arguments (and removes the launcher of the former
# `factory` command, ~/.local/bin/factory, when its installer wrote it); and writes the config file
# ${XDG_CONFIG_HOME:-~/.config}/technocomplex/config.yaml when none exists. Running it again
# updates the clone and the launcher, and keeps the config file. It never discards local
# changes: it stops when the clone has uncommitted changes or has diverged.
#
# TECHNOCOMPLEX_REPO sets the repository to clone instead of ai-factory on GitHub (a fork, or
# the forge once ai-factory lives there).
#
# Compatible with bash 3.2 (macOS). Everything runs from main, called on the last line, so
# that `curl | bash` reads the whole script before running any of it.
set -euo pipefail

DEFAULT_REPO='https://github.com/technocomplex-corp/cro-magnon.git'
# The command, relative to the root of the clone.
COMMAND_PATH='technocomplex/technocomplex'

# Written on the launcher's second line, so that the installer only ever overwrites its own
# launcher.
LAUNCHER_MARKER='# Launcher written by the technocomplex installer (cro-magnon install/factory.sh).'
# The marker of the launcher of the former `factory` command, which ran an instance clone.
OLD_LAUNCHER_MARKER='# Launcher written by the factory installer (cro-magnon install/factory.sh).'

usage() {
  cat <<'EOF'
Usage: install/factory.sh [--instance-file PATH] [--instance-repository URL]...
                          [--kubeconfig PATH] [--context NAME]
                          [--kubeconfig-secret-domain URL --kubeconfig-secret-project ID
                           [--kubeconfig-secret-environment SLUG] [--kubeconfig-secret-key NAME]]
                          [INSTANCE_REPOSITORY]

Installs or updates technocomplex, the factory command:
  - clones ai-factory into ~/.local/share/technocomplex/<repo name>, or updates it with
    `git pull --ff-only`;
  - writes the launcher ~/.local/bin/technocomplex;
  - writes the config file ${XDG_CONFIG_HOME:-~/.config}/technocomplex/config.yaml when none
    exists, with the options given here (INSTANCE_REPOSITORY is one more
    --instance-repository); an existing config file is kept as it is, except that the
    --kubeconfig-secret-* options add the kubeconfigSecret block (the cluster's kubeconfig read
    from that Infisical project) to one that has none.

Example:
  curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
    | bash -s -- --instance-file ~/src/<instance-repo>/factory.yaml --context <context>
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

check_repo_access() {
  if ! git ls-remote --exit-code "$1" HEAD >/dev/null 2>&1 </dev/null; then
    problem "Cannot read the repository $1. Check your network (and the URL, if you set TECHNOCOMPLEX_REPO), then run the installer again."
  fi
}

check_prerequisites() {
  local repo=$1 git_ok=1
  check_git || git_ok=0
  check_docker
  if [ "$git_ok" = 1 ]; then
    check_repo_access "$repo"
  fi
  if [ -n "$problems" ]; then
    printf 'ERROR: a prerequisite is missing, nothing was installed:%s\n' "$problems" >&2
    exit 1
  fi
}

# A repository URL in one form, to compare two spellings of the same repository: Git's
# url.<base>.insteadOf rewrites applied, ssh:// turned into the scp-like form, without a
# trailing slash or `.git`.
normalize_url() {
  local url
  url=$(git ls-remote --get-url "$1" 2>/dev/null </dev/null) || url=$1
  case $url in
    ssh://*@*/*)
      url=${url#ssh://}
      url="${url%%/*}:${url#*/}"
      ;;
    *) ;;
  esac
  url=${url%/}
  url=${url%.git}
  printf '%s' "$url"
}

# Clones the repository, or updates an existing clone without ever discarding local work.
sync_clone() {
  local repo=$1 clone=$2 origin upstream ahead behind tmp
  if [ ! -e "$clone" ]; then
    # Cloned aside and moved into place only once it is known to hold the command, so that a
    # wrong repository leaves nothing behind.
    info "Cloning $repo into $clone"
    mkdir -p "$(dirname "$clone")"
    tmp=$(mktemp -d "$(dirname "$clone")/.clone.XXXXXX")
    if ! git clone --quiet "$repo" "$tmp/repo" </dev/null; then
      rm -rf "$tmp"
      die "cloning $repo failed. Nothing was installed."
    fi
    if [ ! -x "$tmp/repo/$COMMAND_PATH" ]; then
      rm -rf "$tmp"
      die "$repo has no executable $COMMAND_PATH: is it ai-factory? Nothing was installed."
    fi
    mv "$tmp/repo" "$clone"
    rmdir "$tmp"
    return 0
  fi

  [ -d "$clone/.git" ] || die "$clone exists but is not a Git clone. Move it away, then run the installer again."
  origin=$(git -C "$clone" remote get-url origin 2>/dev/null) || origin=''
  if [ -z "$origin" ] || [ "$(normalize_url "$origin")" != "$(normalize_url "$repo")" ]; then
    die "$clone is a clone of '${origin:-no origin}', not of $repo. Move it away, or run the installer with TECHNOCOMPLEX_REPO set to that repository, then run it again."
  fi
  if [ -n "$(git -C "$clone" status --porcelain --untracked-files=no)" ]; then
    die "$clone has uncommitted changes. Commit or stash them (git -C '$clone' status), then run the installer again. Nothing was changed."
  fi
  upstream=$(git -C "$clone" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null) ||
    die "$clone is not on a branch that tracks a remote branch. Check out the default branch (git -C '$clone' checkout main), then run the installer again."

  info "Updating $clone ($upstream)"
  # Fetches the remote of the branch's upstream.
  git -C "$clone" fetch --quiet </dev/null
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
  local clone=$1 bin_dir=$2 launcher="$2/technocomplex" exec_line tmp
  exec_line=$(printf 'exec %q "$@"' "$clone/$COMMAND_PATH")
  if [ -e "$launcher" ]; then
    sed -n 2p "$launcher" 2>/dev/null | grep -qxF "$LAUNCHER_MARKER" ||
      die "$launcher exists and was not written by this installer. Move it away, then run the installer again."
    grep -qxF "$exec_line" "$launcher" ||
      warn "$launcher ran another clone; it now runs $clone/$COMMAND_PATH."
  fi
  mkdir -p "$bin_dir"
  tmp=$(mktemp "$bin_dir/.technocomplex.XXXXXX")
  {
    printf '#!/usr/bin/env bash\n'
    printf '%s\n' "$LAUNCHER_MARKER"
    printf '# Run the installer again to update it. It runs the technocomplex command of the ai-factory clone.\n'
    printf '%s\n' "$exec_line"
  } >"$tmp"
  chmod 755 "$tmp"
  mv -f "$tmp" "$launcher"
  info "Launcher written: $launcher"
}

# The launcher of the former `factory` command ran a clone of the instance repository, which no
# longer ships the command: it is removed when this installer's predecessor wrote it (its marker
# on the second line). The instance clone it ran is left alone: it may hold local work.
remove_old_launcher() {
  local old="$1/factory"
  if [ -f "$old" ] && sed -n 2p "$old" 2>/dev/null | grep -qxF "$OLD_LAUNCHER_MARKER"; then
    rm -f "$old"
    info "Removed $old, the launcher of the former factory command, replaced by technocomplex."
    if [ -d "$HOME/.local/share/factory" ]; then
      warn "The clones of the former factory command are still in $HOME/.local/share/factory: remove them once nothing local is left in them."
    fi
  fi
}

# A path given to the installer, made absolute: technocomplex resolves a relative path of its
# config file against the config file's directory, not against the current one. `~` is kept.
absolute_path() {
  case $1 in
    '' | /* | \~ | \~/*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$PWD" "$1" ;;
  esac
}

# A YAML double-quoted string.
yaml_string() {
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '"%s"' "$value"
}

# The kubeconfigSecret block of the config file, from the ks_* options.
ks_domain='' ks_project='' ks_environment='' ks_key=''
kubeconfig_secret_block() {
  printf "# The cluster's kubeconfig, read from this Infisical project with your own login, kept on this\n"
  printf '# machine between runs (technocomplex logout ends it). It replaces kubeconfig.\n'
  printf 'kubeconfigSecret:\n'
  printf '  domain: %s\n' "$(yaml_string "$ks_domain")"
  printf '  projectId: %s\n' "$(yaml_string "$ks_project")"
  if [ -n "$ks_environment" ]; then printf '  environment: %s\n' "$(yaml_string "$ks_environment")"; fi
  if [ -n "$ks_key" ]; then printf '  key: %s\n' "$(yaml_string "$ks_key")"; fi
}

# Writes the config file when none exists. An existing one is kept as it is, except that the
# kubeconfigSecret block is added to one that has none (its kubeconfig line, if any, commented out).
write_config() {
  local file=$1 instance_file=$2 repositories=$3 kubeconfig=$4 context=$5 tmp repo
  if [ -e "$file" ]; then
    if [ -n "$instance_file$repositories$kubeconfig$context" ]; then
      warn "$file exists and is kept as it is: the options given here are not written to it. Edit it, or give the options to technocomplex itself."
    fi
    if [ -n "$ks_project" ]; then
      if grep -q '^kubeconfigSecret:' "$file"; then
        warn "$file already has a kubeconfigSecret block: it is kept as it is."
      else
        tmp=$(mktemp "$(dirname "$file")/.config.XXXXXX")
        {
          sed 's/^kubeconfig:/# kubeconfig (replaced by kubeconfigSecret below):/' "$file"
          # A file that does not end with a line break would glue the block to its last line.
          [ -z "$(tail -c 1 "$file")" ] || echo
          kubeconfig_secret_block
        } >"$tmp"
        chmod 644 "$tmp"
        mv "$tmp" "$file"
        info "Config file updated: $file (kubeconfigSecret added: the kubeconfig is read from Infisical)"
        return 0
      fi
    fi
    info "Config file kept: $file"
    return 0
  fi
  mkdir -p "$(dirname "$file")"
  tmp=$(mktemp "$(dirname "$file")/.config.XXXXXX")
  {
    printf '# Config file of technocomplex, written by its installer. It names the instance and the\n'
    printf '# cluster, and holds nothing secret. Every key can be overridden by an option of the same name\n'
    printf '# (technocomplex help). See docs/factory-command.md in ai-factory.\n'
    printf 'instance:\n'
    printf '  # factory.yaml in a local clone of the instance repository. Until the instance has a\n'
    printf '  # factory.yaml, technocomplex reads the root of that clone.\n'
    if [ -n "$instance_file" ]; then
      printf '  file: %s\n' "$(yaml_string "$instance_file")"
    else
      printf '  # file: ~/src/<instance-repo>/factory.yaml\n'
    fi
    printf '  # The instance repositories to clone when there is no local clone, tried in order (the\n'
    printf '  # forge, then its GitHub mirror).\n'
    if [ -n "$repositories" ]; then
      printf '  repositories:\n'
      while IFS= read -r repo; do
        [ -z "$repo" ] || printf '    - %s\n' "$(yaml_string "$repo")"
      done <<EOF
$repositories
EOF
    else
      printf '  # repositories:\n'
      printf '  #   - https://forge.example.com/<org>/<instance-repo>.git\n'
    fi
    # shellcheck disable=SC2016 # Written as is.
    printf '# The kubeconfig of the cluster (default: $KUBECONFIG, else ~/.kube/config), or kubeconfigSecret.\n'
    if [ -n "$ks_project" ]; then
      kubeconfig_secret_block
    elif [ -n "$kubeconfig" ]; then
      printf 'kubeconfig: %s\n' "$(yaml_string "$kubeconfig")"
    else
      printf '# kubeconfig: ~/.kube/config\n'
    fi
    printf '# The kubeconfig context (default: its current context).\n'
    if [ -n "$context" ]; then
      printf 'context: %s\n' "$(yaml_string "$context")"
    else
      printf '# context: <context>\n'
    fi
  } >"$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$file"
  info "Config file written: $file (check it before running technocomplex install)"
}

check_path() {
  local bin_dir=$1 rc
  case ":$PATH:" in
    *":$bin_dir:"* | *":$bin_dir/:"*) return 0 ;;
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
  local repo name clone bin_dir config instance_file='' repositories='' kubeconfig='' context=''
  # The former installer took the instance repository in FACTORY_REPO.
  if [ -n "${FACTORY_REPO:-}" ]; then
    repositories=$FACTORY_REPO
  fi
  while [ "$#" -gt 0 ]; do
    case $1 in
      -h | --help)
        usage
        return 0
        ;;
      --instance-file | --instance-repository | --kubeconfig | --context | --kubeconfig-secret-domain | \
        --kubeconfig-secret-project | --kubeconfig-secret-environment | --kubeconfig-secret-key)
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
          usage >&2
          die "$1 needs a value."
        fi
        case $1 in
          --instance-file) instance_file=$(absolute_path "$2") ;;
          --instance-repository) repositories="${repositories:+$repositories
}$2" ;;
          --kubeconfig) kubeconfig=$(absolute_path "$2") ;;
          --context) context=$2 ;;
          --kubeconfig-secret-domain) ks_domain=$2 ;;
          --kubeconfig-secret-project) ks_project=$2 ;;
          --kubeconfig-secret-environment) ks_environment=$2 ;;
          --kubeconfig-secret-key) ks_key=$2 ;;
        esac
        shift 2
        ;;
      -*)
        usage >&2
        die "unknown option $1."
        ;;
      *)
        repositories="${repositories:+$repositories
}$1"
        shift
        ;;
    esac
  done
  if [ -n "$ks_domain$ks_environment$ks_key" ] && [ -z "$ks_project" ]; then
    die "the --kubeconfig-secret-* options need --kubeconfig-secret-project."
  fi
  if [ -n "$ks_project" ]; then
    [ -n "$ks_domain" ] || die "--kubeconfig-secret-project needs --kubeconfig-secret-domain (the Infisical instance)."
    [ -z "$kubeconfig" ] || die "give --kubeconfig or the --kubeconfig-secret-* options, not both."
  fi
  [ -n "${HOME:-}" ] || die "HOME is not set."
  repo=${TECHNOCOMPLEX_REPO:-$DEFAULT_REPO}
  name=$(repo_name "$repo")
  case $name in
    '' | . | .. | *[!A-Za-z0-9._-]*) die "cannot read a repository name from '$repo'." ;;
    *) ;;
  esac
  clone="$HOME/.local/share/technocomplex/$name"
  bin_dir="$HOME/.local/bin"
  config="${XDG_CONFIG_HOME:-$HOME/.config}/technocomplex/config.yaml"

  check_prerequisites "$repo"
  sync_clone "$repo" "$clone"
  [ -x "$clone/$COMMAND_PATH" ] || die "$clone has no executable $COMMAND_PATH after the update."
  write_launcher "$clone" "$bin_dir"
  write_config "$config" "$instance_file" "$repositories" "$kubeconfig" "$context"
  remove_old_launcher "$bin_dir"
  check_path "$bin_dir"
  info "Done. Run: technocomplex doctor"
}

main "$@"
