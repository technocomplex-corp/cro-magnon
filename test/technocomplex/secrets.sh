#!/usr/bin/env bash
# Test technocomplex/scripts/secrets.sh (`technocomplex secrets`) against a stubbed Infisical CLI
# and API and a stubbed Cloudflare API, outside the toolbox, with a test instance repository: the
# Infisical stub keeps the project's secrets as files, one per key. Checks that the token is
# checked with Cloudflare before it is written, that nothing existing is overwritten unless
# replaced, that Traefik's default certificate is generated with the instance's names and its pin
# printed, and that no value is printed nor passed on a command line. Needs bash, yq, openssl and
# python3.
set -euo pipefail
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

store=$work/store
mkdir -p "$store" "$work/bin" "$work/home" "$work/instance/values/secret-stores" "$work/instance/values/cluster-issuers"
slug=platform-test
cat >"$work/instance/values/secret-stores/values.yaml" <<EOT
infisical:
  hostAPI: https://infisical.example.com
stores:
  platform:
    infisical: {projectSlug: $slug, environmentSlug: prod}
EOT
printf 'cloudflare:\n  dnsZones: [example.com]\n' >"$work/instance/values/cluster-issuers/values.yaml"

# The Infisical CLI: logged in; `export` prints the store as JSON; `secrets set K=@FILE...` writes
# it after checking the target, and prints a masked table as the real CLI does. Every call's
# arguments are logged, to check that no value reaches a command line.
cat >"$work/bin/infisical" <<EOT
#!/usr/bin/env bash
set -euo pipefail
store=$store
printf '%s\n' "\$*" >>"$work/infisical.log"
case "\$1 \${2:-}" in
  'login status') exit 0 ;;
  'user get') echo fake.session.token ;;
  'export '*)
    [[ " \$* " == *' --projectId project-id-1 '* ]] || { echo "wrong project: \$*" >&2; exit 1; }
    yq -n -oj '[]' >"\$store.json"
    for f in "\$store"/*; do
      [ -e "\$f" ] || continue
      NAME=\$(basename "\$f") VALUE=\$(cat "\$f") yq -i -oj '. += [{"key": strenv(NAME), "value": strenv(VALUE)}]' "\$store.json"
    done
    cat "\$store.json" ;;
  'secrets set')
    shift 2
    [[ " \$* " == *' --projectId project-id-1 '* ]] && [[ " \$* " == *' --type shared '* ]] \
      || { echo "wrong target: \$*" >&2; exit 1; }
    for arg in "\$@"; do
      case \$arg in
        *=@*) cp "\${arg#*=@}" "\$store/\${arg%%=*}"; echo "| \${arg%%=*} | ****** |" ;;
      esac
    done ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
EOT
# curl: the Infisical API answers the project's slug; the Cloudflare API knows one good token,
# cf-good-token-0123, active, which finds example.com; cf-nozone-token is active but finds no zone.
# Every call is logged without its headers.
cat >"$work/bin/curl" <<EOT
#!/usr/bin/env bash
set -euo pipefail
header='' out='' write='' url=''
while [ "\$#" -gt 0 ]; do
  case \$1 in
    -H) header=\${2#@}; shift ;;
    -o) out=\$2; shift ;;
    -w) write=\$2; shift ;;
    -*) ;;
    *) url=\$1 ;;
  esac
  shift
done
echo "\$url" >>"$work/curl.log"
case \$url in
  https://infisical.example.com/api/v1/projects/slug/$slug)
    grep -qx 'Authorization: Bearer fake.session.token' "\$header" || { echo "no session header" >&2; exit 22; }
    echo '{"id": "project-id-1", "slug": "$slug"}' >"\$out" ;;
  https://api.cloudflare.com/client/v4/user/tokens/verify | https://api.cloudflare.com/client/v4/zones\?name=*)
    # As the real curl: -w still prints 000 when the connection fails.
    if [ -n "\${CF_DOWN:-}" ]; then [ -z "\$write" ] || printf 000; exit 7; fi
    token=\$(sed -n 's/^Authorization: Bearer //p' "\$header")
    case \$token in
      cf-good-token-0123 | cf-nozone-token) code=200 ;;
      *) code=401 ;;
    esac
    case \$url in
      */verify) echo '{"success": true, "result": {"status": "active"}}' >"\$out" ;;
      *'name=example.com')
        if [ "\$token" = cf-good-token-0123 ]; then echo '{"result": [{"id": "z1", "name": "example.com"}]}' >"\$out"
        else echo '{"result": []}' >"\$out"; fi ;;
      *) echo '{"result": []}' >"\$out" ;;
    esac
    [ -z "\$write" ] || printf '%s' "\$code" ;;
  *) echo "unexpected URL: \$url" >&2; exit 22 ;;
esac
EOT
chmod +x "$work/bin/infisical" "$work/bin/curl"

run() { # the script as technocomplex runs it, without a terminal; standard input from the caller
  HOME=$work/home SECRETS_TEST=1 PATH="$work/bin:$PATH" \
    "$repo_root/technocomplex/scripts/secrets.sh" "$work/instance" "$repo_root" "$@"
}
keys() { find "$store" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' '; }
not_printed() { # VALUE OUTPUT
  if grep -qF -- "$1" "$2"; then fail "a token was printed: $(cat "$2")"; fi
}

# 1. A token Cloudflare refuses: nothing written.
if printf '%s\n' bad-token-xyz | run >"$work/out" 2>&1; then fail "a refused token was written"; fi
grep -q 'Cloudflare refuses this token (HTTP 401)' "$work/out" || fail "refused token: $(cat "$work/out")"
[ -z "$(keys)" ] || fail "something was written: $(keys)"
not_printed bad-token-xyz "$work/out"

# 2. An active token that cannot find the zone: nothing written.
if printf '%s\n' cf-nozone-token | run >"$work/out" 2>&1; then fail "a token without the zone was written"; fi
grep -q 'cannot find the zone of example.com' "$work/out" || fail "no zone: $(cat "$work/out")"
[ -z "$(keys)" ] || fail "something was written: $(keys)"

# 3. Cloudflare does not answer: nothing written.
if printf '%s\n' cf-good-token-0123 | CF_DOWN=1 run >"$work/out" 2>&1; then fail "written without Cloudflare's check"; fi
grep -q "Cloudflare's API does not answer" "$work/out" || fail "Cloudflare down: $(cat "$work/out")"
[ -z "$(keys)" ] || fail "something was written: $(keys)"

# 4. Enter skips it.
printf '\n' | run >"$work/out" 2>&1 || { cat "$work/out"; fail "skipping failed"; }
grep -q 'Skipped: CLOUDFLARE_DNS_API_TOKEN' "$work/out" || fail "skip: $(cat "$work/out")"
[ -z "$(keys)" ] || fail "something was written: $(keys)"

# 5. The good token: checked, then written, never printed.
: >"$work/curl.log"
printf '%s\n' cf-good-token-0123 | run >"$work/out" 2>&1 || { cat "$work/out"; fail "first run failed"; }
[ "$(keys)" = "CLOUDFLARE_DNS_API_TOKEN " ] || fail "first run wrote: $(keys)"
[ "$(cat "$store/CLOUDFLARE_DNS_API_TOKEN")" = cf-good-token-0123 ] || fail "the token written differs"
grep -q 'Written to the Infisical project platform-test (prod): CLOUDFLARE_DNS_API_TOKEN' "$work/out" || fail "$(cat "$work/out")"
grep -qx 'https://api.cloudflare.com/client/v4/user/tokens/verify' "$work/curl.log" || fail "the token was not verified"
grep -qx 'https://api.cloudflare.com/client/v4/zones?name=example.com' "$work/curl.log" || fail "the zone was not looked up"
not_printed cf-good-token-0123 "$work/out"

# 5b. A subdomain in dnsZones: its parent, the Cloudflare zone, is found.
printf 'cloudflare:\n  dnsZones: [lab.example.com]\n' >"$work/instance/values/cluster-issuers/values.yaml"
rm "$store/CLOUDFLARE_DNS_API_TOKEN"
: >"$work/curl.log"
printf '%s\n' cf-good-token-0123 | run >"$work/out" 2>&1 || { cat "$work/out"; fail "subdomain run failed"; }
grep -qx 'https://api.cloudflare.com/client/v4/zones?name=lab.example.com' "$work/curl.log" || fail "the subdomain was not looked up"
grep -qx 'https://api.cloudflare.com/client/v4/zones?name=example.com' "$work/curl.log" || fail "the parent zone was not looked up"
[ -s "$store/CLOUDFLARE_DNS_API_TOKEN" ] || fail "the token was not written with a subdomain"
printf 'cloudflare:\n  dnsZones: [example.com]\n' >"$work/instance/values/cluster-issuers/values.yaml"

# 5c. Forgejo's client: a bad client ID, then the pair, written together, never printed.
printf '%s\n' short-id | run >"$work/out" 2>&1 || { cat "$work/out"; fail "a bad client ID stopped the run"; }
grep -q 'not a Cloudflare Access client ID' "$work/out" || fail "bad client ID: $(cat "$work/out")"
[ ! -e "$store/FORGEJO_SSO_CLIENT_ID" ] || fail "a bad client ID was written"
# A bad client ID keeps the Cloudflare token typed before it.
rm "$store/CLOUDFLARE_DNS_API_TOKEN"
printf '%s\n' cf-good-token-0123 short-id | run >"$work/out" 2>&1 || { cat "$work/out"; fail "token then bad ID failed"; }
[ -s "$store/CLOUDFLARE_DNS_API_TOKEN" ] || fail "a bad client ID dropped the Cloudflare token"
[ ! -e "$store/FORGEJO_SSO_CLIENT_ID" ] || fail "a bad client ID was written with the token"
printf '%s\n' forgejo-client-id-0123456789 forgejo-client-secret-xyz | run >"$work/out" 2>&1 \
  || { cat "$work/out"; fail "Forgejo's client was not written"; }
[ "$(cat "$store/FORGEJO_SSO_CLIENT_ID")" = forgejo-client-id-0123456789 ] || fail "the client ID written differs"
[ "$(cat "$store/FORGEJO_SSO_CLIENT_SECRET")" = forgejo-client-secret-xyz ] || fail "the client secret written differs"
grep -q 'Written to the Infisical project platform-test (prod): FORGEJO_SSO_CLIENT_ID FORGEJO_SSO_CLIENT_SECRET' "$work/out" \
  || fail "$(cat "$work/out")"
not_printed forgejo-client-secret-xyz "$work/out"
# Half a pair is asked again, and both are written.
rm "$store/FORGEJO_SSO_CLIENT_SECRET"
printf '%s\n' forgejo-client-id-0123456789 forgejo-client-secret-2 | run >"$work/out" 2>&1 \
  || { cat "$work/out"; fail "half a pair was not completed"; }
[ "$(cat "$store/FORGEJO_SSO_CLIENT_SECRET")" = forgejo-client-secret-2 ] || fail "half a pair: the secret differs"

# 5d. Traefik's fixed default certificate (transitional). Declined (Enter): nothing generated.
printf '\n' | run >"$work/out" 2>&1 || { cat "$work/out"; fail "declining Traefik's certificate failed"; }
grep -q "Nothing to write: .*, but Traefik's" "$work/out" || fail "decline: $(cat "$work/out")"
if [ -e "$store/TRAEFIK_DEFAULT_TLS_CERT" ] || [ -e "$store/TRAEFIK_DEFAULT_TLS_KEY" ]; then fail "declined, but written"; fi
# Its names come from the instance's values: Forgejo's address and Ingress, Grafana's, Argo CD's.
mkdir -p "$work/instance/values/forgejo" "$work/instance/values/monitoring" "$work/instance/values/argocd"
cat >"$work/instance/values/forgejo/values.yaml" <<'EOT'
gitea:
  config:
    server: {ROOT_URL: "https://forge.example.com:8443/"}
ingress:
  hosts:
    - host: forge.example.com
    - host: Git.Example.com
EOT
printf 'grafana:\n  ingress:\n    hosts: [grafana.example.com]\n' >"$work/instance/values/monitoring/values.yaml"
printf 'global:\n  domain: argocd.example.com\n' >"$work/instance/values/argocd/values.yaml"
# A typed name that is neither a host name nor an address: nothing generated.
printf '%s\n' y 'bad_name!' | run >"$work/out" 2>&1 || { cat "$work/out"; fail "a bad name stopped the run"; }
grep -q "not generated: 'bad_name!' is not a host name or an IP address" "$work/out" || fail "bad name: $(cat "$work/out")"
[ ! -e "$store/TRAEFIK_DEFAULT_TLS_CERT" ] || fail "written with a bad name"
for bad in 10.0.0.256 forge:8443 '::::'; do
  printf '%s\n' y "$bad" | run >"$work/out" 2>&1 || { cat "$work/out"; fail "a bad address stopped the run"; }
  grep -qF "not generated: '$bad' is not a host name or an IP address" "$work/out" || fail "bad address $bad: $(cat "$work/out")"
done
# Accepted, with a typed address and name: both keys written, the pin printed, the key never.
: >"$work/infisical.log"
printf '%s\n' y '10.0.0.5 extra.example.com' | run >"$work/out" 2>&1 || { cat "$work/out"; fail "Traefik's certificate was not generated"; }
cert=$store/TRAEFIK_DEFAULT_TLS_CERT key=$store/TRAEFIK_DEFAULT_TLS_KEY
if [ ! -s "$cert" ] || [ ! -s "$key" ]; then fail "Traefik's certificate or key was not written: $(keys)"; fi
grep -q 'Written to the Infisical project platform-test (prod): TRAEFIK_DEFAULT_TLS_CERT TRAEFIK_DEFAULT_TLS_KEY' "$work/out" \
  || fail "$(cat "$work/out")"
sans=$(openssl x509 -in "$cert" -noout -ext subjectAltName | sed -n '2,$p' | xargs)
[ "$sans" = 'DNS:forge.example.com, DNS:git.example.com, DNS:grafana.example.com, DNS:argocd.example.com, IP Address:10.0.0.5, DNS:extra.example.com' ] \
  || fail "the certificate's names: $sans"
openssl x509 -in "$cert" -noout -checkend $((9 * 365 * 86400)) >/dev/null || fail "the certificate expires within 9 years"
[ "$(openssl x509 -in "$cert" -noout -pubkey)" = "$(openssl pkey -in "$key" -pubout)" ] || fail "the key does not match the certificate"
pin="sha256//$(openssl x509 -in "$cert" -noout -pubkey | openssl pkey -pubin -outform DER | openssl dgst -sha256 -binary | openssl base64 -A)"
grep -qF "pin $pin" "$work/out" || fail "the pin is not printed: $(cat "$work/out")"
grep -q 'PRIVATE KEY' "$work/out" && fail "the private key was printed"
not_printed "$(sed -n 2p "$key")" "$work/out"
if grep -q -e 'BEGIN' -e "$(sed -n 2p "$key")" "$work/infisical.log"; then fail "a value reached Infisical's command line"; fi
grep -q 'TRAEFIK_DEFAULT_TLS_KEY=@' "$work/infisical.log" || fail "the key was not written from a file"
# Stored: nothing asked, the same pin printed again.
run </dev/null >"$work/out" 2>&1 || { cat "$work/out"; fail "run with the certificate stored failed"; }
grep -q 'Nothing to write' "$work/out" || fail "certificate stored: $(cat "$work/out")"
grep -qF "pin $pin" "$work/out" || fail "the stored certificate's pin is not printed: $(cat "$work/out")"
# --replace TRAEFIK_TLS generates a new one, with no question, from the values' names alone.
printf '\n' | run --replace TRAEFIK_TLS >"$work/out" 2>&1 || { cat "$work/out"; fail "replace TRAEFIK_TLS failed"; }
grep -q 'Written to .*TRAEFIK_DEFAULT_TLS_CERT TRAEFIK_DEFAULT_TLS_KEY' "$work/out" || fail "replace TRAEFIK_TLS: $(cat "$work/out")"
grep -qF "pin $pin" "$work/out" && fail "--replace TRAEFIK_TLS kept the old key"
openssl x509 -in "$cert" -noout -ext subjectAltName | grep -q 'IP Address' && fail "--replace TRAEFIK_TLS kept a typed name"
# No name in the values and none typed: nothing generated.
rm -r "$work/instance/values/forgejo" "$work/instance/values/monitoring" "$work/instance/values/argocd"
cp "$cert" "$work/cert-before"
printf '\n' | run --replace TRAEFIK_TLS >"$work/out" 2>&1 || { cat "$work/out"; fail "no name stopped the run"; }
grep -q 'not generated: no host name or address' "$work/out" || fail "no name: $(cat "$work/out")"
cmp -s "$cert" "$work/cert-before" || fail "a certificate without names replaced the stored one"
# Half a pair, declined: a warning, and no pin of a certificate Traefik cannot serve.
mv "$key" "$work/key-before"
run </dev/null >"$work/out" 2>&1 || { cat "$work/out"; fail "half a pair stopped the run"; }
grep -q 'has TRAEFIK_DEFAULT_TLS_CERT but not TRAEFIK_DEFAULT_TLS_KEY' "$work/out" || fail "half a pair: $(cat "$work/out")"
grep -q 'pin sha256//' "$work/out" && fail "a pin was printed without its key"
mv "$work/key-before" "$key"
mv "$cert" "$work/cert-before"
run </dev/null >"$work/out" 2>&1 || { cat "$work/out"; fail "half a pair stopped the run"; }
grep -q 'has TRAEFIK_DEFAULT_TLS_KEY but not TRAEFIK_DEFAULT_TLS_CERT' "$work/out" || fail "half a pair: $(cat "$work/out")"
mv "$work/cert-before" "$cert"

# 6. Again: nothing asked, nothing written, Cloudflare not called.
: >"$work/curl.log"
run </dev/null >"$work/out" 2>&1 || { cat "$work/out"; fail "second run failed"; }
grep -q 'Nothing to write' "$work/out" || fail "second run: $(cat "$work/out")"
if grep -q cloudflare "$work/curl.log"; then fail "Cloudflare called with nothing to ask"; fi

# 7. --replace CLOUDFLARE asks it again; a refused one keeps the old.
if printf '%s\n' bad-token-xyz | run --replace CLOUDFLARE >"$work/out" 2>&1; then fail "a refused replacement was written"; fi
[ "$(cat "$store/CLOUDFLARE_DNS_API_TOKEN")" = cf-good-token-0123 ] || fail "a refused replacement changed the store"
printf '%s\n' cf-good-token-0123 | run --replace CLOUDFLARE >"$work/out" 2>&1 || { cat "$work/out"; fail "replace failed"; }
grep -q 'Written to' "$work/out" || fail "replace: $(cat "$work/out")"
# --replace FORGEJO_SSO asks the pair again, and only it.
printf '%s\n' forgejo-client-id-new-0123456 forgejo-client-secret-new | run --replace FORGEJO_SSO >"$work/out" 2>&1 \
  || { cat "$work/out"; fail "replace FORGEJO_SSO failed"; }
[ "$(cat "$store/FORGEJO_SSO_CLIENT_ID")" = forgejo-client-id-new-0123456 ] || fail "--replace FORGEJO_SSO kept the old ID"
[ "$(cat "$store/FORGEJO_SSO_CLIENT_SECRET")" = forgejo-client-secret-new ] || fail "--replace FORGEJO_SSO kept the old secret"
[ "$(cat "$store/CLOUDFLARE_DNS_API_TOKEN")" = cf-good-token-0123 ] || fail "--replace FORGEJO_SSO changed the Cloudflare token"

# 8. Arguments and settings.
if run --replace NOPE </dev/null >"$work/out" 2>&1; then fail "--replace NOPE accepted"; fi
grep -q -- '--replace takes CLOUDFLARE, FORGEJO_SSO or TRAEFIK_TLS' "$work/out" || fail "$(cat "$work/out")"
if run --bogus </dev/null >"$work/out" 2>&1; then fail "--bogus accepted"; fi
grep -q 'usage: technocomplex secrets' "$work/out" || fail "$(cat "$work/out")"
printf 'cloudflare:\n  dnsZones: ["bad zone"]\n' >"$work/instance/values/cluster-issuers/values.yaml"
if run </dev/null >"$work/out" 2>&1; then fail "a bad zone was accepted"; fi
grep -q 'is not a DNS zone' "$work/out" || fail "$(cat "$work/out")"
# Without a zone in the instance, the token is still verified, and written.
rm "$work/instance/values/cluster-issuers/values.yaml" "$store/CLOUDFLARE_DNS_API_TOKEN"
: >"$work/curl.log"
printf '%s\n' cf-nozone-token | run >"$work/out" 2>&1 || { cat "$work/out"; fail "run without a zone failed"; }
grep -qx 'https://api.cloudflare.com/client/v4/user/tokens/verify' "$work/curl.log" || fail "not verified without a zone"
if grep -q zones "$work/curl.log"; then fail "a zone was looked up without one in the instance"; fi
rm -rf "$work/instance/values/secret-stores"
if run </dev/null >"$work/out" 2>&1; then fail "ran without the store settings"; fi
grep -q 'no values/secret-stores/values.yaml' "$work/out" || fail "$(cat "$work/out")"

echo "OK: technocomplex secrets"
