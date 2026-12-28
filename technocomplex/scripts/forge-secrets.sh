#!/usr/bin/env bash
# technocomplex forge-secrets: generate the forge's secrets and write them to the Infisical project
# of the platform store, with the owner's own Infisical login (docs/forge.md, "Turn it on"). Runs in
# the toolbox image, called by `technocomplex forge-secrets`, with /tmp on a tmpfs (HOME, the
# Infisical session and every generated value live there and go away with the container), and the
# instance repository and the ai-factory clone mounted read-only.
#
# Usage: forge-secrets.sh INSTANCE_DIR FACTORY_CLONE [--without-backup] [--replace NAME]... [--admin-username NAME]
#        forge-secrets.sh INSTANCE_DIR FACTORY_CLONE --show
#
#   INSTANCE_DIR          the instance repository
#   FACTORY_CLONE         the ai-factory clone of the command
#
#   --replace NAME        write NAME again even though it exists: one key below (a new random
#                         value), BUILDKIT (the five certificates and keys) or R2 (the four bucket
#                         values, typed again). Without it, an existing key is never overwritten.
#                         Infisical keeps no previous value. To put back a value kept in KeePass,
#                         paste it in the Infisical UI: this script only generates new ones.
#   --without-backup      leave out the backup's keys (FORGE_BACKUP_*: the restic password and the
#                         R2 bucket), neither generated nor asked, for a forge without its backup
#                         (owner, 2026-12-28: no forge backup for now). `forge init` passes it.
#   --admin-username NAME the Forgejo admin login when FORGEJO_ADMIN_USERNAME is written
#                         (default forge-admin; Forgejo reserves `admin`).
#   --show                print the values to copy into KeePass, once, then clear the screen;
#                         changes nothing.
#
# What it writes, each key only when missing (or replaced):
#   generated  FORGEJO_ADMIN_USERNAME, FORGEJO_ADMIN_PASSWORD, FORGEJO_SECRET_KEY,
#              FORGEJO_RUNNER_SECRET (40 hexadecimal characters), FORGE_BACKUP_RESTIC_PASSWORD,
#              and BUILDKIT_CA_CERT, BUILDKIT_SERVER_CERT, BUILDKIT_SERVER_KEY,
#              BUILDKIT_CLIENT_CERT, BUILDKIT_CLIENT_KEY from ai-factory's
#              scripts/forge/buildkit-certs.sh (in FACTORY_CLONE, the same version as this script);
#   asked      FORGE_BACKUP_S3_ENDPOINT and FORGE_BACKUP_S3_BUCKET (both from the bucket's S3 API
#              URL), FORGE_BACKUP_ACCESS_KEY_ID, FORGE_BACKUP_SECRET_ACCESS_KEY: the R2 bucket of
#              the forge's K8up repository and its token, typed by the owner (not shown); an empty
#              answer skips them for now.
# No value is ever printed, except with --show or at the explicit request at the end.
#
# The Infisical instance, project and environment come from the instance repository's
# values/secret-stores/values.yaml (store platform; factory.yaml from step 3 of the migration): the
# project ID is looked up from its slug with the owner's session.
set -euo pipefail
shopt -s inherit_errexit
umask 077

fail() {
  echo "error: $*" >&2
  exit 1
}

usage="usage: technocomplex forge-secrets [--without-backup] [--replace NAME]... [--admin-username NAME] | --show"
[ "$#" -ge 2 ] || fail "usage: forge-secrets.sh INSTANCE_DIR FACTORY_CLONE [ARGS...]"
instance=$1 factory_clone=$2
shift 2
stores=$instance/values/secret-stores/values.yaml
[ -f "$stores" ] || fail "the instance repository has no values/secret-stores/values.yaml: where is its platform store?"

# ai-factory's generator of the BuildKit certificates, from the same clone as this script.
certs_script=$factory_clone/scripts/forge/buildkit-certs.sh
[ -f "$certs_script" ] || fail "$certs_script is missing: update the command (technocomplex update)"

buildkit_keys=(BUILDKIT_CA_CERT BUILDKIT_SERVER_CERT BUILDKIT_SERVER_KEY BUILDKIT_CLIENT_CERT BUILDKIT_CLIENT_KEY)
r2_keys=(FORGE_BACKUP_S3_ENDPOINT FORGE_BACKUP_S3_BUCKET FORGE_BACKUP_ACCESS_KEY_ID FORGE_BACKUP_SECRET_ACCESS_KEY)
random_keys=(FORGEJO_ADMIN_USERNAME FORGEJO_ADMIN_PASSWORD FORGEJO_SECRET_KEY FORGEJO_RUNNER_SECRET
  FORGE_BACKUP_RESTIC_PASSWORD)
# The values that cannot be recreated at their source once data depends on them (instance spec,
# Recovery keys; ai-factory docs/forge.md, Secrets): their copy goes to KeePass.
keepass_keys=(FORGEJO_ADMIN_USERNAME FORGEJO_ADMIN_PASSWORD FORGEJO_SECRET_KEY FORGE_BACKUP_RESTIC_PASSWORD
  "${r2_keys[@]}")

show=
without_backup=
admin_username=forge-admin
admin_given=
replace=()
while [ "$#" -gt 0 ]; do
  case $1 in
    --show) show=1; shift ;;
    --without-backup) without_backup=1; shift ;;
    --replace | --admin-username)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail "$1 needs a value
$usage"; fi
      if [ "$1" = --replace ]; then
        case $2 in
          BUILDKIT) replace+=("${buildkit_keys[@]}") ;;
          R2) replace+=("${r2_keys[@]}") ;;
          FORGEJO_ADMIN_USERNAME | FORGEJO_ADMIN_PASSWORD | FORGEJO_SECRET_KEY | FORGEJO_RUNNER_SECRET | \
            FORGE_BACKUP_RESTIC_PASSWORD) replace+=("$2") ;;
          *) fail "--replace takes one of ${random_keys[*]}, BUILDKIT or R2 (the certificates and the bucket
values go together)" ;;
        esac
      else
        if [[ ! $2 =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,38}$ ]] || [ "$2" = admin ]; then
          fail "--admin-username: letters, digits, '.', '_' and '-', at most 39 characters, not admin"
        fi
        admin_username=$2
        admin_given=1
      fi
      shift 2 ;;
    *) fail "$usage" ;;
  esac
done
[ -z "$show" ] || [ "${#replace[@]}" -eq 0 ] || fail "--show changes nothing: it takes no --replace"
backup_keys=(FORGE_BACKUP_RESTIC_PASSWORD "${r2_keys[@]}")
in_list() {
  local item=$1
  shift
  local x
  for x in "$@"; do [ "$x" != "$item" ] || return 0; done
  return 1
}

# --- Settings of the platform store ------------------------------------------------------------

domain=$(yq '.infisical.hostAPI // ""' "$stores")
slug=$(yq '.stores.platform.infisical.projectSlug // ""' "$stores")
environment=$(yq '.stores.platform.infisical.environmentSlug // ""' "$stores")
[[ $domain =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail "infisical.hostAPI of $stores is not an https URL"
[[ $slug =~ ^[a-z0-9-]+$ ]] || fail "stores.platform.infisical.projectSlug of $stores is not a project slug"
[[ $environment =~ ^[a-z0-9-]+$ ]] || fail "stores.platform.infisical.environmentSlug of $stores is not an environment slug"

# --- Where plaintext may live -------------------------------------------------------------------

# The session, the CLI config and every generated value live under HOME and the work directory:
# both on the tmpfs, so that nothing reaches the host disk. FORGE_SECRETS_TEST is set by
# test/technocomplex/forge-secrets.sh only, whose stubbed CLI holds no real value.
on_tmpfs() {
  [ -n "${FORGE_SECRETS_TEST:-}" ] && return 0
  case $(realpath -m "$1") in
    /tmp | /tmp/*) [ "$(stat -f -c %T /tmp)" = tmpfs ] ;;
    *) return 1 ;;
  esac
}
on_tmpfs "$HOME" || fail "HOME must be on a tmpfs /tmp: run it through technocomplex forge-secrets"
work=$(mktemp -d /tmp/forge-secrets.XXXXXX)
on_tmpfs "$work" || fail "$work must be on the tmpfs /tmp"
trap 'rm -rf "$work"' EXIT
export INFISICAL_DISABLE_TELEMETRY=1
tty=
if [ -t 0 ] && [ -t 1 ]; then tty=1; fi

# --- The owner's Infisical login, and the project ID of the slug -------------------------------

if ! infisical login status --domain "$domain" >/dev/null 2>&1; then
  [ -n "$tty" ] || fail "the Infisical login is asked in the terminal: run in a terminal"
  echo "Log in to Infisical ($domain) with your own account: the session stays in this container."
  echo "With the browser login, open the address it prints on this machine (it answers on 127.0.0.1)."
  infisical login --domain "$domain" || fail "the Infisical login failed: nothing was written"
fi
# The session token goes to curl in a header file, never on a command line.
token=$(infisical user get token --plain --domain "$domain") || fail "cannot read the Infisical session"
printf 'Authorization: Bearer %s\n' "$token" >"$work/auth-header"
unset token
curl -sSf --retry 3 -H "@$work/auth-header" -o "$work/project.json" \
  "$domain/api/v1/projects/slug/$slug" \
  || fail "cannot find the Infisical project $slug: does your account have access to it?"
rm -f "$work/auth-header"
project_id=$(yq -p json -oy '.id // ""' "$work/project.json")
[[ $project_id =~ ^[A-Za-z0-9-]+$ ]] || fail "no project ID for the slug $slug"
target=(--domain "$domain" --projectId "$project_id" --env "$environment" --path /)

# The keys of the project, read again before writing: only their names are used, except with --show.
read_project() {
  infisical export "${target[@]}" --silent --expand=false --include-imports=false --format json \
    >"$work/export.json" || fail "cannot read the Infisical project $slug (environment $environment)"
  # Anything but a JSON array would make every key look present (or missing): stop instead.
  [ "$(yq -p json -oy 'type' "$work/export.json" 2>/dev/null)" = '!!seq' ] \
    || fail "the Infisical export of the project $slug is not a JSON array: nothing was written"
}
exists() {
  local count
  count=$(NAME=$1 yq -p json -oy '[.[] | select(.key == strenv(NAME))] | length' "$work/export.json")
  [[ $count =~ ^[0-9]+$ ]] || fail "cannot read the keys of the Infisical export"
  [ "$count" != 0 ]
}
read_project

# --- --show: the KeePass values, once ----------------------------------------------------------

show_keepass() {
  local key value
  [ -n "$tty" ] || fail "the values are shown in a terminal only"
  echo
  echo "Copy each value into KeePass (entry 'Forge'), then press Enter: the screen is cleared."
  echo
  for key in "${keepass_keys[@]}"; do
    if exists "$key"; then
      value=$(NAME=$key yq -p json -oy -r '.[] | select(.key == strenv(NAME)) | .value' "$work/export.json")
      printf '  %-32s %s\n' "$key" "$value"
    else
      printf '  %-32s (not in Infisical yet)\n' "$key"
    fi
  done
  unset value
  read -r _ || true
  printf '\033[3J\033[H\033[2J'
}
if [ -n "$show" ]; then
  show_keepass
  exit 0
fi

# --- What to write ------------------------------------------------------------------------------

# A key is written when it is missing, or when it is replaced; never a backup key without the backup.
wanted() {
  if [ -n "$without_backup" ] && in_list "$1" "${backup_keys[@]}"; then return 1; fi
  in_list "$1" "${replace[@]}" || ! exists "$1"
}
if [ -n "$without_backup" ]; then
  for key in "${backup_keys[@]}"; do
    ! in_list "$key" "${replace[@]}" || fail "--without-backup leaves out $key: it takes no --replace of it"
  done
fi

# The certificates go together: the five come from one CA.
present=0
for key in "${buildkit_keys[@]}"; do if exists "$key"; then present=$((present + 1)); fi; done
if [ "$present" -gt 0 ] && [ "$present" -lt 5 ] && ! in_list BUILDKIT_CA_CERT "${replace[@]}"; then
  fail "the Infisical project holds $present of the 5 BUILDKIT_* keys: run again with --replace BUILDKIT
to generate the five together. Nothing was written."
fi
present=0
for key in "${r2_keys[@]}"; do if exists "$key"; then present=$((present + 1)); fi; done
if [ -z "$without_backup" ] && [ "$present" -gt 0 ] && [ "$present" -lt 4 ] && ! in_list FORGE_BACKUP_S3_ENDPOINT "${replace[@]}"; then
  fail "the Infisical project holds $present of the 4 R2 keys (${r2_keys[*]}): run again with
--replace R2 to type them again. Nothing was written."
fi

# Replacing these loses what depends on them: ask for a typed confirmation.
for key in FORGEJO_SECRET_KEY FORGE_BACKUP_RESTIC_PASSWORD; do
  if ! in_list "$key" "${replace[@]}" || ! exists "$key"; then continue; fi
  case $key in
    FORGEJO_SECRET_KEY) why="the running forge keeps its own key (app.ini), and a restored dump brings its key back:
a new value in Infisical no longer matches the forge" ;;
    FORGE_BACKUP_RESTIC_PASSWORD) why="the existing snapshots in the bucket can only be read with the old password" ;;
  esac
  [ -n "$tty" ] || fail "--replace $key asks for a typed confirmation: run in a terminal"
  echo "Replacing $key: $why. Keep the old value (KeePass) until you are sure."
  read -r -p "Type $key to replace it: " answer || answer=''
  [ "$answer" = "$key" ] || fail "not confirmed: nothing was written"
done

mkdir "$work/values"
new=()
put() { # KEY: the value is in $work/values/KEY
  new+=("$1")
}
random_alnum() { # LENGTH
  local out=''
  while [ "${#out}" -lt "$1" ]; do out+=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9'); done
  printf '%s' "${out:0:$1}"
}

if wanted FORGEJO_ADMIN_USERNAME; then
  printf '%s' "$admin_username" >"$work/values/FORGEJO_ADMIN_USERNAME"
  put FORGEJO_ADMIN_USERNAME
elif [ -n "$admin_given" ]; then
  fail "FORGEJO_ADMIN_USERNAME exists: add --replace FORGEJO_ADMIN_USERNAME to change it to $admin_username
(Forgejo then keeps the old account and creates the new one at its next start). Nothing was written."
fi
if wanted FORGEJO_ADMIN_PASSWORD; then random_alnum 32 >"$work/values/FORGEJO_ADMIN_PASSWORD"; put FORGEJO_ADMIN_PASSWORD; fi
# docs/forge.md: any random string for the secret key, exactly 40 hexadecimal characters for the
# runner's shared secret.
if wanted FORGEJO_SECRET_KEY; then openssl rand -hex 32 | tr -d '\n' >"$work/values/FORGEJO_SECRET_KEY"; put FORGEJO_SECRET_KEY; fi
if wanted FORGEJO_RUNNER_SECRET; then openssl rand -hex 20 | tr -d '\n' >"$work/values/FORGEJO_RUNNER_SECRET"; put FORGEJO_RUNNER_SECRET; fi
if wanted FORGE_BACKUP_RESTIC_PASSWORD; then random_alnum 48 >"$work/values/FORGE_BACKUP_RESTIC_PASSWORD"; put FORGE_BACKUP_RESTIC_PASSWORD; fi

if wanted BUILDKIT_CA_CERT; then
  bash "$certs_script" "$work/certs" >/dev/null || fail "ai-factory's buildkit-certs.sh failed: nothing was written"
  cp "$work/certs/ca.pem" "$work/values/BUILDKIT_CA_CERT"
  cp "$work/certs/server.pem" "$work/values/BUILDKIT_SERVER_CERT"
  cp "$work/certs/server-key.pem" "$work/values/BUILDKIT_SERVER_KEY"
  cp "$work/certs/client.pem" "$work/values/BUILDKIT_CLIENT_CERT"
  cp "$work/certs/client-key.pem" "$work/values/BUILDKIT_CLIENT_KEY"
  # ca-key.pem only signs new certificates: renewing means generating the five again
  # (--replace BUILDKIT, then restart BuildKit's pod), so it is not kept anywhere.
  rm -rf "$work/certs"
  for key in "${buildkit_keys[@]}"; do put "$key"; done
fi

# The R2 bucket and its token, typed by the owner (not shown): asked only when missing or replaced.
skipped_r2=
if wanted FORGE_BACKUP_S3_ENDPOINT; then
  ask() { # PROMPT VAR
    local value=''
    [ -z "$tty" ] || printf '%s' "$1" >&2
    IFS= read -r -s value || [ -n "$value" ] || true
    [ -z "$tty" ] || echo >&2
    [[ ! $value =~ [[:cntrl:][:space:]] ]] || fail "the value has a space or a control character: nothing was written"
    printf -v "$2" '%s' "$value"
  }
  echo "The forge's R2 bucket, for its K8up backups (Cloudflare > R2 > the bucket > Settings > S3 API), and its"
  echo "API token (Object Read & Write on this bucket only). Nothing typed is shown. Press Enter to skip them for now:"
  echo "the forge runs without its backup until you run technocomplex forge-secrets again."
  ask "S3 API URL of the bucket (https://<account-id>.r2.cloudflarestorage.com/<bucket>): " r2_url
  if [ -z "$r2_url" ]; then
    skipped_r2=1
  else
    # K8up's repository is s3:<endpoint>/<bucket> (ai-factory docs/backup.md): the bucket is the
    # forge's own, one bucket per backed-up service.
    [[ $r2_url =~ ^(https://[A-Za-z0-9.-]+(:[0-9]+)?)/([a-z0-9][a-z0-9.-]{1,62})/?$ ]] \
      || fail "expected https://<account-id>.r2.cloudflarestorage.com/<bucket> (the bucket name, nothing after it): nothing was written"
    r2_endpoint=${BASH_REMATCH[1]} r2_bucket=${BASH_REMATCH[3]}
    ask "Access Key ID of the token: " r2_key_id
    ask "Secret Access Key of the token: " r2_secret
    if [ -z "$r2_key_id" ] || [ -z "$r2_secret" ]; then
      fail "the Access Key ID and the Secret Access Key are both needed: nothing was written"
    fi
    printf '%s' "$r2_endpoint" >"$work/values/FORGE_BACKUP_S3_ENDPOINT"
    printf '%s' "$r2_bucket" >"$work/values/FORGE_BACKUP_S3_BUCKET"
    printf '%s' "$r2_key_id" >"$work/values/FORGE_BACKUP_ACCESS_KEY_ID"
    printf '%s' "$r2_secret" >"$work/values/FORGE_BACKUP_SECRET_ACCESS_KEY"
    unset r2_url r2_endpoint r2_bucket r2_key_id r2_secret
    for key in "${r2_keys[@]}"; do put "$key"; done
  fi
fi

# --- Write ------------------------------------------------------------------------------------------

if [ "${#new[@]}" -gt 0 ]; then
  # Never overwrite a key stored meanwhile by someone else, unless it is replaced.
  read_project
  for key in "${new[@]}"; do
    if exists "$key" && ! in_list "$key" "${replace[@]}"; then
      fail "$key was stored in Infisical during this run: nothing was written. Run technocomplex forge-secrets again."
    fi
  done
  args=()
  for key in "${new[@]}"; do args+=("$key=@$work/values/$key"); done
  # The CLI reads each value from its file and masks the values in what it prints.
  infisical secrets set "${args[@]}" "${target[@]}" --type shared --silent >/dev/null \
    || fail "writing to Infisical failed; run technocomplex forge-secrets again (it writes only what is missing)"
  rm -rf "$work/values"
  echo "Written to the Infisical project $slug ($environment): ${new[*]}"
else
  echo "Nothing to write: every forge key is already in the Infisical project $slug ($environment)."
fi
if [ -n "$skipped_r2" ]; then
  echo "Skipped: ${r2_keys[*]}. Run technocomplex forge-secrets again once the R2 bucket and its token exist."
fi

# --- KeePass -----------------------------------------------------------------------------------------

read_project
if [ "${#new[@]}" -eq 0 ]; then
  # Nothing new: nothing new to copy, and nothing asked.
  echo "Their copy in KeePass: technocomplex forge-secrets --show, in a terminal."
  exit 0
fi
echo
echo "Copy these into KeePass: they cannot be recreated once the forge or its backups depend on them:"
for key in "${keepass_keys[@]}"; do
  if exists "$key"; then echo "  $key"; fi
done
if [ -n "$tty" ]; then
  read -r -p "Type show to display their values once now (anything else: read them later with technocomplex forge-secrets --show): " answer \
    || answer=''
  if [ "$answer" = show ]; then show_keepass; fi
else
  echo "Show their values with technocomplex forge-secrets --show, in a terminal."
fi
