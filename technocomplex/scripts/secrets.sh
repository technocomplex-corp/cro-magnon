#!/usr/bin/env bash
# technocomplex secrets: the factory's secrets that the owner creates at a provider and types once,
# written to the Infisical project of the platform store with the owner's own Infisical login. Each
# one is shown with the exact page and permissions to create it, asked without echo, checked
# against its provider, then written. Runs in the toolbox image, called by `technocomplex secrets`,
# with /tmp on a tmpfs (HOME, the Infisical session and the typed value live there and go away
# with the container), and the instance repository and the ai-factory clone mounted read-only.
#
# Usage: secrets.sh INSTANCE_DIR FACTORY_CLONE [--replace NAME]...
#
#   INSTANCE_DIR    the instance repository
#   FACTORY_CLONE   the ai-factory clone of the command (unused today; same interface as forge-secrets)
#   --replace NAME  ask NAME again even though it exists (CLOUDFLARE, FORGEJO_SSO), or generate it
#                   again (TRAEFIK_TLS). Without it, an existing key is never overwritten and
#                   nothing is asked for it.
#
# What it writes, each key only when missing (or replaced):
#   CLOUDFLARE_DNS_API_TOKEN  the Cloudflare API token of cert-manager's DNS-01 solver
#                             (ai-factory docs/certificates.md): Zone: DNS: Edit and Zone: Zone:
#                             Read, on the instance's DNS zone only. Checked with Cloudflare's API
#                             (the token is active and finds the zone) before it is written.
#   FORGEJO_SSO_CLIENT_ID,    the client of Forgejo's Cloudflare Access application of type SaaS
#   FORGEJO_SSO_CLIENT_SECRET (OIDC), for its single sign-on (ai-factory docs/single-sign-on.md);
#                             asked together, written together.
#   TRAEFIK_DEFAULT_TLS_CERT, transitional: Traefik's fixed default certificate and its private key
#   TRAEFIK_DEFAULT_TLS_KEY   (ai-factory docs/certificates.md), generated here when the owner says
#                             so: self-signed, ECDSA P-256, valid 10 years, for the host names of
#                             the instance's values and the names or addresses typed. The key goes
#                             from openssl to the store through a file on the tmpfs only. The pin of
#                             its public key (sha256//..., not a secret) is printed, also on a
#                             later run, for the clients that pin it.
# No secret value is ever printed.
#
# The Infisical instance, project and environment come from the instance repository's
# values/secret-stores/values.yaml (store platform); the DNS zone from its
# values/cluster-issuers/values.yaml (cloudflare.dnsZones), when it lists one; Forgejo's address,
# for its redirect URL, from its values/forgejo/values.yaml (gitea.config.server.ROOT_URL); the
# names of Traefik's default certificate from the host names of its values/forgejo,
# values/monitoring (Grafana) and values/argocd values.yaml.
set -euo pipefail
shopt -s inherit_errexit
umask 077

fail() {
  echo "error: $*" >&2
  exit 1
}

usage="usage: technocomplex secrets [--replace NAME]..."
[ "$#" -ge 2 ] || fail "usage: secrets.sh INSTANCE_DIR FACTORY_CLONE [ARGS...]"
instance=$1
shift 2
stores=$instance/values/secret-stores/values.yaml
issuers=$instance/values/cluster-issuers/values.yaml
[ -f "$stores" ] || fail "the instance repository has no values/secret-stores/values.yaml: where is its platform store?"

replace=()
while [ "$#" -gt 0 ]; do
  case $1 in
    --replace)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail "$1 needs a value
$usage"; fi
      case $2 in
        CLOUDFLARE) replace+=(CLOUDFLARE_DNS_API_TOKEN) ;;
        FORGEJO_SSO) replace+=(FORGEJO_SSO_CLIENT_ID FORGEJO_SSO_CLIENT_SECRET) ;;
        TRAEFIK_TLS) replace+=(TRAEFIK_DEFAULT_TLS_CERT TRAEFIK_DEFAULT_TLS_KEY) ;;
        *) fail "--replace takes CLOUDFLARE, FORGEJO_SSO or TRAEFIK_TLS" ;;
      esac
      shift 2 ;;
    *) fail "$usage" ;;
  esac
done
in_list() {
  local item=$1
  shift
  local x
  for x in "$@"; do [ "$x" != "$item" ] || return 0; done
  return 1
}

# --- Settings of the platform store, and the DNS zone ------------------------------------------

domain=$(yq '.infisical.hostAPI // ""' "$stores")
slug=$(yq '.stores.platform.infisical.projectSlug // ""' "$stores")
environment=$(yq '.stores.platform.infisical.environmentSlug // ""' "$stores")
[[ $domain =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail "infisical.hostAPI of $stores is not an https URL"
[[ $slug =~ ^[a-z0-9-]+$ ]] || fail "stores.platform.infisical.projectSlug of $stores is not a project slug"
[[ $environment =~ ^[a-z0-9-]+$ ]] || fail "stores.platform.infisical.environmentSlug of $stores is not an environment slug"

# The zone the token is limited to: the first of cloudflare.dnsZones, when the instance lists one.
zone=''
[ ! -f "$issuers" ] || zone=$(yq '.cloudflare.dnsZones[0] // ""' "$issuers")
if [ -n "$zone" ] && [[ ! $zone =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
  fail "cloudflare.dnsZones of $issuers is not a DNS zone: $zone"
fi

# --- Where plaintext may live -------------------------------------------------------------------

# The session, the CLI config and the typed value live under HOME and the work directory: both on
# the tmpfs, so that nothing reaches the host disk. SECRETS_TEST is set by
# test/technocomplex/secrets.sh only, whose stubbed CLI holds no real value.
on_tmpfs() {
  [ -n "${SECRETS_TEST:-}" ] && return 0
  case $(realpath -m "$1") in
    /tmp | /tmp/*) [ "$(stat -f -c %T /tmp)" = tmpfs ] ;;
    *) return 1 ;;
  esac
}
on_tmpfs "$HOME" || fail "HOME must be on a tmpfs /tmp: run it through technocomplex secrets"
work=$(mktemp -d /tmp/secrets.XXXXXX)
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

# The keys of the project: only their names are used, and the value of TRAEFIK_DEFAULT_TLS_CERT
# (a certificate, not a secret) to print its pin.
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

# --- Ask ----------------------------------------------------------------------------------------

ask() { # PROMPT FILE: the value, typed without echo, into FILE
  local value=''
  [ -z "$tty" ] || printf '%s' "$1" >&2
  IFS= read -r -s value || [ -n "$value" ] || true
  [ -z "$tty" ] || echo >&2
  [[ ! $value =~ [[:cntrl:][:space:]] ]] || fail "the value has a space or a control character: nothing was written"
  printf '%s' "$value" >"$2"
  unset value
}

# Cloudflare's API with the typed token, in a header file: GET PATH into OUT; the HTTP code is
# printed ("000" when Cloudflare does not answer).
cloudflare_api=${SECRETS_CLOUDFLARE_API:-https://api.cloudflare.com/client/v4}
cloudflare_get() { # PATH OUT
  local code
  code=$(curl -sS --retry 3 -H "@$work/cloudflare-header" -o "$2" -w '%{http_code}' "$cloudflare_api$1" 2>/dev/null) \
    || code=000
  [[ $code =~ ^[0-9]{3}$ ]] || code=000
  printf '%s' "$code"
}

mkdir "$work/values"
new=()
skipped=()
key=CLOUDFLARE_DNS_API_TOKEN
if in_list "$key" "${replace[@]}" || ! exists "$key"; then
  zone_text=${zone:-the DNS zone of the factory\'s host names}
  if [ -n "$tty" ]; then
    printf '%s\n' '' "cert-manager's Cloudflare API token: it answers Let's Encrypt's DNS-01 challenge for the certificates" \
      "of the factory's host names, by writing a TXT record in $zone_text." \
      "Create it at https://dash.cloudflare.com/profile/api-tokens > Create Token > Custom token (Get started):" \
      "  Token name:        cert-manager DNS-01" \
      "  Permissions:       Zone / DNS / Edit, and Zone / Zone / Read (cert-manager finds the zone by its name)" \
      "  Zone Resources:    Include / Specific zone / $zone_text; nothing else" \
      "  Client IP filter:  none (the cluster's public address may change)" \
      "  TTL:               none, or the longest you accept (renew: technocomplex secrets --replace CLOUDFLARE)" \
      "Continue to summary > Create Token, then copy the token. Nothing typed is shown." >&2
  fi
  ask "The Cloudflare API token (Enter skips): " "$work/values/$key"
  if [ ! -s "$work/values/$key" ]; then
    skipped+=("$key")
  else
    # Check the token before writing it: active, and it finds the zone as cert-manager will.
    printf 'Authorization: Bearer %s\n' "$(cat "$work/values/$key")" >"$work/cloudflare-header"
    code=$(cloudflare_get /user/tokens/verify "$work/verify.json")
    case $code in
      200) [ "$(yq -p json -oy '.result.status // ""' "$work/verify.json")" = active ] \
        || fail "Cloudflare says this token is not active: nothing was written" ;;
      000) fail "Cloudflare's API does not answer: nothing was written. Run technocomplex secrets again." ;;
      *) fail "Cloudflare refuses this token (HTTP $code): is it copied whole? Nothing was written." ;;
    esac
    if [ -n "$zone" ]; then
      # dnsZones may name a subdomain of the Cloudflare zone (cert-manager matches it as a suffix):
      # look up the name, then each parent, as cert-manager finds the zone of a challenge.
      name=$zone found=0
      while :; do
        code=$(cloudflare_get "/zones?name=$name" "$work/zones.json")
        [ "$code" != 000 ] || fail "Cloudflare's API does not answer: nothing was written. Run technocomplex secrets again."
        [ "$code" != 200 ] || found=$(yq -p json -oy '.result | length' "$work/zones.json")
        if [[ $found =~ ^[1-9][0-9]*$ ]] || [[ $name != *.*.* ]]; then break; fi
        name=${name#*.}
      done
      if [[ ! $found =~ ^[1-9][0-9]*$ ]]; then
        fail "the token cannot find the zone of $zone (HTTP $code): it needs Zone / Zone / Read and
Zone / DNS / Edit on that zone. Nothing was written."
      fi
    fi
    rm -f "$work/cloudflare-header" "$work/verify.json" "$work/zones.json"
    new+=("$key")
  fi
fi

# Forgejo's single sign-on: the client ID and secret of its Cloudflare Access application, asked
# together, when either is missing (or replaced).
forge_url=''
[ ! -f "$instance/values/forgejo/values.yaml" ] \
  || forge_url=$(yq '.gitea.config.server.ROOT_URL // ""' "$instance/values/forgejo/values.yaml")
if [[ $forge_url =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]]; then
  redirect="${forge_url%/}/user/oauth2/cloudflare-access/callback"
else
  redirect='https://<forge host>/user/oauth2/cloudflare-access/callback'
fi
id_key=FORGEJO_SSO_CLIENT_ID secret_key=FORGEJO_SSO_CLIENT_SECRET forgejo_note=''
if in_list "$id_key" "${replace[@]}" || ! exists "$id_key" || ! exists "$secret_key"; then
  # Half a pair is replaced whole: the ID and the secret go together.
  if exists "$id_key" || exists "$secret_key"; then replace+=("$id_key" "$secret_key"); fi
  if [ -n "$tty" ]; then
    printf '%s\n' '' "Forgejo's single sign-on: its own Cloudflare Access application, the OIDC provider of its login." \
      "Create it at https://one.dash.cloudflare.com/ > Access > Applications > Add an application > SaaS:" \
      "  Application:      Forgejo, with OIDC as the authentication protocol" \
      "  Redirect URL:     $redirect" \
      "  Scopes:           openid, email, profile; PKCE off" \
      "  Policies:         one Allow policy that includes you only (for example, Emails: your address)" \
      "Save, then copy the Client ID and the Client secret (shown once). Nothing typed is shown." >&2
  fi
  # A wrong answer skips the pair, with what was wrong, and keeps what was typed before it.
  forgejo_skip=''
  ask "Forgejo's Cloudflare client ID (Enter skips, if the instance has no Forgejo single sign-on): " \
    "$work/values/$id_key"
  if [ ! -s "$work/values/$id_key" ]; then
    forgejo_skip='skipped'
  elif [[ ! $(cat "$work/values/$id_key") =~ ^[A-Za-z0-9._-]{16,}$ ]]; then
    forgejo_skip="not written: this is not a Cloudflare Access client ID (letters, digits, '.', '_' or '-', at least 16)"
  else
    ask "Forgejo's Cloudflare client secret: " "$work/values/$secret_key"
    if [ ! -s "$work/values/$secret_key" ]; then
      forgejo_skip='not written: no client secret'
    elif [ "$(cat "$work/values/$secret_key")" = "$(cat "$work/values/$id_key")" ]; then
      forgejo_skip='not written: the client secret is the client ID'
    else
      new+=("$id_key" "$secret_key")
    fi
  fi
  if [ -n "$forgejo_skip" ]; then
    rm -f "$work/values/$id_key" "$work/values/$secret_key"
    forgejo_note="Forgejo's single sign-on client $forgejo_skip. Needed only with applications.forgejo.sso; to store it later: technocomplex secrets."
  fi
fi

# Traefik's fixed default certificate (transitional, ai-factory docs/certificates.md): generated
# here, when either key is missing and the owner says so, or when it is replaced.
cert_key=TRAEFIK_DEFAULT_TLS_CERT tls_key=TRAEFIK_DEFAULT_TLS_KEY traefik_note='' traefik_names=()
pin_of() { # CERT_FILE: the pin of its public key, as curl's --pinnedpubkey takes it
  local hash
  openssl x509 -in "$1" -noout -pubkey >"$work/pubkey.pem" 2>/dev/null || return 1
  hash=$(openssl pkey -pubin -in "$work/pubkey.pem" -outform DER | openssl dgst -sha256 -binary | openssl base64 -A) \
    || return 1
  printf 'sha256//%s' "$hash"
}
add_name() { # NAME: a host name or an IP address, once; returns 1 when it is neither
  local name=$1 entry
  if [[ $name =~ ^[0-9.]+$ ]] || [[ $name == *:* ]]; then
    # An address, checked as one (not a secret: on python3's command line).
    python3 -c 'import ipaddress, sys; ipaddress.ip_address(sys.argv[1])' "$name" 2>/dev/null || return 1
    entry="IP:$name"
  elif [[ $name =~ ^(\*\.)?[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; then
    entry="DNS:$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
  else
    return 1
  fi
  in_list "$entry" ${traefik_names[@]+"${traefik_names[@]}"} || traefik_names+=("$entry")
}
traefik_generate='' traefik_declined=''
if in_list "$cert_key" "${replace[@]}"; then
  traefik_generate=1
elif ! exists "$cert_key" || ! exists "$tls_key"; then
  if [ -n "$tty" ]; then
    printf '%s\n' '' "Transitional: Traefik's fixed default certificate. Traefik serves it on the routes without a" \
      "certificate of their own, instead of a new self-signed one at each start, so that a client that pins" \
      "its key (sha256//...) keeps working across restarts. Only for an instance whose clients pin it; it is" \
      "turned on with applications.traefik-default-certificate.enabled=true once stored." >&2
  fi
  answer=''
  [ -z "$tty" ] || printf '%s' "Generate it and store it now? [y/N] " >&2
  IFS= read -r answer || true
  case $answer in
    y | Y | yes | YES) traefik_generate=1 ;;
    *) traefik_declined=1 ;; # The question comes back on the next run.
  esac
fi
if [ -n "$traefik_generate" ]; then
  # Half a pair is generated again whole.
  if exists "$cert_key" || exists "$tls_key"; then replace+=("$cert_key" "$tls_key"); fi
  # Its names: the host names of the instance's values, then those typed.
  values=$instance/values
  if [ -f "$values/forgejo/values.yaml" ]; then
    url=$(yq '.gitea.config.server.ROOT_URL // ""' "$values/forgejo/values.yaml")
    if [[ $url =~ ^https?://([^/:]+) ]]; then add_name "${BASH_REMATCH[1]}" || true; fi
    yq '(.ingress.hosts // [])[] | .host // ""' "$values/forgejo/values.yaml" >"$work/names"
  fi
  [ ! -f "$values/monitoring/values.yaml" ] \
    || yq '(.grafana.ingress.hosts // [])[]' "$values/monitoring/values.yaml" >>"$work/names"
  [ ! -f "$values/argocd/values.yaml" ] || yq '.global.domain // ""' "$values/argocd/values.yaml" >>"$work/names"
  if [ -f "$work/names" ]; then
    # A name of the values that is not one (a template, for example) is left out.
    while IFS= read -r name; do [ -z "$name" ] || add_name "$name" || true; done <"$work/names"
    rm -f "$work/names"
  fi
  if [ -n "$tty" ]; then
    printf '%s\n' '' "Names of Traefik's default certificate, from the instance's values: ${traefik_names[*]:-none}" >&2
    printf '%s' "Other host names or IP addresses its clients use (the node's address, for example), separated by spaces (Enter: none): " >&2
  fi
  line=''
  IFS= read -r line || true
  read -r -a typed <<<"$line"
  for name in ${typed[@]+"${typed[@]}"}; do
    if ! add_name "$name"; then
      traefik_note="Traefik's fixed default certificate: not generated: '$name' is not a host name or an IP address."
      break
    fi
  done
  if [ -z "$traefik_note" ] && [ "${#traefik_names[@]}" -eq 0 ]; then
    traefik_note="Traefik's fixed default certificate: not generated: no host name or address for it (none in the instance's values, none typed)."
  fi
  if [ -z "$traefik_note" ]; then
    # The private key goes from openssl to a file on the tmpfs, never to a command line.
    san=$(IFS=,; printf '%s' "${traefik_names[*]}")
    if openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$work/values/$tls_key" 2>/dev/null \
      && openssl req -x509 -new -key "$work/values/$tls_key" -out "$work/values/$cert_key" -days 3650 \
      -subj /CN=traefik-default-certificate -addext "subjectAltName=$san" \
      -addext basicConstraints=critical,CA:FALSE -addext keyUsage=critical,digitalSignature \
      -addext extendedKeyUsage=serverAuth 2>/dev/null; then
      new+=("$cert_key" "$tls_key")
    else
      rm -f "$work/values/$tls_key" "$work/values/$cert_key"
      traefik_note="Traefik's fixed default certificate: not generated: openssl fails, with the names ${traefik_names[*]}."
    fi
  fi
fi

# --- Write ------------------------------------------------------------------------------------------

if [ "${#new[@]}" -gt 0 ]; then
  # Never overwrite a key stored meanwhile by someone else, unless it is replaced.
  read_project
  for key in "${new[@]}"; do
    if exists "$key" && ! in_list "$key" "${replace[@]}"; then
      fail "$key was stored in Infisical during this run: nothing was written. Run technocomplex secrets again."
    fi
  done
  args=()
  for key in "${new[@]}"; do args+=("$key=@$work/values/$key"); done
  # The CLI reads each value from its file and masks the values in what it prints.
  infisical secrets set "${args[@]}" "${target[@]}" --type shared --silent >/dev/null \
    || fail "writing to Infisical failed; run technocomplex secrets again (it asks only what is missing)"
  echo "Written to the Infisical project $slug ($environment): ${new[*]}"
  if in_list "$cert_key" "${new[@]}"; then
    echo "No copy in the password manager: a provider issues a new token, and technocomplex secrets --replace TRAEFIK_TLS"
    echo "a new certificate (with a new pin). External Secrets reads it within the hour."
  else
    echo "No copy in the password manager: the provider issues a new one. External Secrets reads it within the hour."
  fi
elif [ "${#skipped[@]}" -eq 0 ] && [ -z "$forgejo_note" ] && [ -z "$traefik_note" ] && [ -n "$traefik_declined" ]; then
  echo "Nothing to write: every key is already in the Infisical project $slug ($environment), but Traefik's"
  echo "transitional default certificate, not asked for (only for an instance whose clients pin it)."
  echo "To type one again: technocomplex secrets --replace CLOUDFLARE (or FORGEJO_SSO, TRAEFIK_TLS)"
elif [ "${#skipped[@]}" -eq 0 ] && [ -z "$forgejo_note" ] && [ -z "$traefik_note" ]; then
  echo "Nothing to write: every key is already in the Infisical project $slug ($environment)."
  echo "To type one again: technocomplex secrets --replace CLOUDFLARE (or FORGEJO_SSO, TRAEFIK_TLS)"
fi
# The pin of Traefik's default certificate: the one just written, or the one in the store.
traefik_cert=''
if in_list "$cert_key" ${new[@]+"${new[@]}"}; then
  traefik_cert=$work/values/$cert_key
elif exists "$cert_key" && ! exists "$tls_key"; then
  echo "warning: the store has $cert_key but not $tls_key: generate the pair again with technocomplex secrets --replace TRAEFIK_TLS" >&2
elif exists "$tls_key" && ! exists "$cert_key"; then
  echo "warning: the store has $tls_key but not $cert_key: generate the pair again with technocomplex secrets --replace TRAEFIK_TLS" >&2
elif exists "$cert_key"; then
  traefik_cert=$work/traefik-cert.pem
  NAME=$cert_key yq -p json -oy '.[] | select(.key == strenv(NAME)) | .value' "$work/export.json" >"$traefik_cert"
fi
if [ -n "$traefik_cert" ]; then
  if pin=$(pin_of "$traefik_cert"); then
    echo "Traefik's default certificate (transitional): pin $pin"
    echo "  names: $(openssl x509 -in "$traefik_cert" -noout -ext subjectAltName 2>/dev/null | sed -n '2,$p' | xargs)"
    echo "  $(openssl x509 -in "$traefik_cert" -noout -enddate)"
    echo "  A client pins it with, for example: curl --pinnedpubkey '$pin' ..."
  else
    echo "warning: $cert_key in the store is not a certificate: technocomplex secrets --replace TRAEFIK_TLS" >&2
  fi
fi
rm -rf "$work/values"
if [ "${#skipped[@]}" -gt 0 ]; then
  echo "Skipped: ${skipped[*]}. Run technocomplex secrets again once it exists."
fi
[ -z "$forgejo_note" ] || echo "$forgejo_note"
[ -z "$traefik_note" ] || echo "$traefik_note"
