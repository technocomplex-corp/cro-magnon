#!/usr/bin/env bash
# Test technocomplex/scripts/forge-secrets.sh (`technocomplex forge-secrets`) against a stubbed
# Infisical CLI and API, outside the toolbox, with a test instance repository: the stub keeps the
# project's secrets as files, one per key. Checks what is written, that nothing existing is
# overwritten unless replaced, and that no value is printed. Needs bash, yq and openssl; the
# BuildKit certificates come from scripts/forge/buildkit-certs.sh of this repository.
set -euo pipefail
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

store=$work/store
mkdir -p "$store" "$work/bin" "$work/home" "$work/instance/values/secret-stores"
slug=platform-test
cat >"$work/instance/values/secret-stores/values.yaml" <<EOF
infisical:
  hostAPI: https://infisical.example.com
stores:
  platform:
    infisical: {projectSlug: $slug, environmentSlug: prod}
EOF

# The Infisical CLI: logged in; `export` prints the store as JSON; `secrets set K=@FILE...` writes
# it after checking the target, and prints a masked table as the real CLI does.
cat >"$work/bin/infisical" <<EOF
#!/usr/bin/env bash
set -euo pipefail
store=$store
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
EOF
# curl: the Infisical API answers the project's slug; nothing else is reached.
cat >"$work/bin/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
for arg in "\$@"; do url=\$arg; done
case \$url in
  https://infisical.example.com/api/v1/projects/slug/$slug)
    header='' out=''
    while [ "\$#" -gt 0 ]; do
      case \$1 in -H) header=\${2#@} ;; -o) out=\$2 ;; esac
      shift
    done
    grep -qx 'Authorization: Bearer fake.session.token' "\$header" || { echo "no session header" >&2; exit 22; }
    echo '{"id": "project-id-1", "slug": "$slug"}' >"\$out" ;;
  *) echo "unexpected URL: \$url" >&2; exit 22 ;;
esac
EOF
chmod +x "$work/bin/infisical" "$work/bin/curl"

run() { # the script as technocomplex runs it, without a terminal; standard input from the caller
  HOME=$work/home FORGE_SECRETS_TEST=1 PATH="$work/bin:$PATH" \
    "$repo_root/technocomplex/scripts/forge-secrets.sh" "$work/instance" "$repo_root" "$@"
}
keys() { find "$store" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' '; }
value() { cat "$store/$1"; }
no_value_printed() { # OUTPUT FILE
  local f
  for f in "$store"/*; do
    if [ "$(wc -c <"$f")" -ge 8 ] && grep -qF -- "$(head -n 2 "$f" | tail -n 1)" "$1"; then
      fail "the value of $(basename "$f") was printed"
    fi
  done
}

# 1. First run, with the R2 values: the fourteen keys.
printf '%s\n' https://0123abcd.r2.cloudflarestorage.com/forge-backups/ AKID0123 'se/cr+et=' \
  | run >"$work/out1" 2>&1 || { cat "$work/out1"; fail "first run failed"; }
expected="BUILDKIT_CA_CERT BUILDKIT_CLIENT_CERT BUILDKIT_CLIENT_KEY BUILDKIT_SERVER_CERT BUILDKIT_SERVER_KEY \
FORGEJO_ADMIN_PASSWORD FORGEJO_ADMIN_USERNAME FORGEJO_RUNNER_SECRET FORGEJO_SECRET_KEY \
FORGE_BACKUP_ACCESS_KEY_ID FORGE_BACKUP_RESTIC_PASSWORD FORGE_BACKUP_S3_BUCKET FORGE_BACKUP_S3_ENDPOINT \
FORGE_BACKUP_SECRET_ACCESS_KEY "
[ "$(keys)" = "$expected" ] || fail "first run wrote: $(keys)"
[ "$(value FORGEJO_ADMIN_USERNAME)" = forge-admin ] || fail "admin username"
[[ $(value FORGEJO_ADMIN_PASSWORD) =~ ^[A-Za-z0-9]{32}$ ]] || fail "admin password"
[[ $(value FORGEJO_SECRET_KEY) =~ ^[0-9a-f]{64}$ ]] || fail "secret key"
[[ $(value FORGEJO_RUNNER_SECRET) =~ ^[0-9a-f]{40}$ ]] || fail "runner secret: 40 hexadecimal characters"
[[ $(value FORGE_BACKUP_RESTIC_PASSWORD) =~ ^[A-Za-z0-9]{48}$ ]] || fail "restic password"
[ "$(value FORGE_BACKUP_S3_ENDPOINT)" = https://0123abcd.r2.cloudflarestorage.com ] \
  || fail "S3 endpoint: $(value FORGE_BACKUP_S3_ENDPOINT)"
[ "$(value FORGE_BACKUP_S3_BUCKET)" = forge-backups ] || fail "S3 bucket: $(value FORGE_BACKUP_S3_BUCKET)"
[ "$(value FORGE_BACKUP_ACCESS_KEY_ID)" = AKID0123 ] || fail "access key id"
[ "$(value FORGE_BACKUP_SECRET_ACCESS_KEY)" = 'se/cr+et=' ] || fail "secret access key"
openssl verify -CAfile "$store/BUILDKIT_CA_CERT" "$store/BUILDKIT_SERVER_CERT" "$store/BUILDKIT_CLIENT_CERT" >/dev/null \
  || fail "the certificates do not come from the CA"
openssl x509 -noout -ext subjectAltName -in "$store/BUILDKIT_SERVER_CERT" | grep -q 'DNS:buildkit.buildkit.svc' \
  || fail "server certificate name"
[ "$(openssl pkey -pubout -in "$store/BUILDKIT_CLIENT_KEY")" = "$(openssl x509 -noout -pubkey -in "$store/BUILDKIT_CLIENT_CERT")" ] \
  || fail "client key and certificate do not match"
no_value_printed "$work/out1"
grep -q 'Copy these into KeePass' "$work/out1" || fail "no KeePass list"
for key in FORGEJO_ADMIN_PASSWORD FORGEJO_SECRET_KEY FORGE_BACKUP_RESTIC_PASSWORD FORGE_BACKUP_SECRET_ACCESS_KEY; do
  grep -qx "  $key" "$work/out1" || fail "$key not in the KeePass list"
done
if grep -qx '  FORGEJO_RUNNER_SECRET' "$work/out1"; then fail "the runner secret needs no KeePass copy"; fi

# 2. Second run: nothing written, nothing asked.
cp -r "$store" "$work/before"
run </dev/null >"$work/out2" 2>&1 || { cat "$work/out2"; fail "second run failed"; }
diff -r "$work/before" "$store" >/dev/null || fail "the second run changed the store"
grep -q 'Nothing to write' "$work/out2" || fail "second run: $(cat "$work/out2")"
grep -q 'Their copy in KeePass: technocomplex forge-secrets --show' "$work/out2" || fail "second run: no KeePass hint"
if grep -q 'Copy these into KeePass' "$work/out2"; then fail "the second run listed the KeePass keys again"; fi
if grep -q 'S3 API URL' "$work/out2"; then fail "the second run asked for the R2 values"; fi

# 3. --replace one key: only that one changes.
old=$(value FORGEJO_RUNNER_SECRET)
run --replace FORGEJO_RUNNER_SECRET </dev/null >"$work/out3" 2>&1 || { cat "$work/out3"; fail "replace failed"; }
[ "$(value FORGEJO_RUNNER_SECRET)" != "$old" ] || fail "not replaced"
grep -q 'Written to the Infisical project .*: FORGEJO_RUNNER_SECRET$' "$work/out3" || fail "replace wrote more: $(cat "$work/out3")"
[ "$(value FORGEJO_SECRET_KEY)" = "$(cat "$work/before/FORGEJO_SECRET_KEY")" ] || fail "replace changed another key"

# 4. --replace BUILDKIT: the five, from a new CA.
old=$(value BUILDKIT_CA_CERT)
run --replace BUILDKIT </dev/null >"$work/out4" 2>&1 || { cat "$work/out4"; fail "replace BUILDKIT failed"; }
[ "$(value BUILDKIT_CA_CERT)" != "$old" ] || fail "CA not replaced"
openssl verify -CAfile "$store/BUILDKIT_CA_CERT" "$store/BUILDKIT_SERVER_CERT" "$store/BUILDKIT_CLIENT_CERT" >/dev/null \
  || fail "replaced certificates do not come from the new CA"

# 5. Replacing the secret key or the restic password needs a terminal (typed confirmation).
if run --replace FORGEJO_SECRET_KEY </dev/null >"$work/out5" 2>&1; then fail "secret key replaced without confirmation"; fi
grep -q 'typed confirmation' "$work/out5" || fail "no confirmation asked: $(cat "$work/out5")"

# 6. A partial group is refused, and nothing is written.
rm "$store/BUILDKIT_SERVER_KEY" "$store/FORGEJO_ADMIN_PASSWORD"
cp -r "$store" "$work/partial"
if run </dev/null >"$work/out6" 2>&1; then fail "a partial BUILDKIT group was accepted"; fi
grep -q 'holds 4 of the 5 BUILDKIT' "$work/out6" || fail "partial group: $(cat "$work/out6")"
diff -r "$work/partial" "$store" >/dev/null || fail "the refused run changed the store"

# 7. A fresh project, R2 skipped: ten keys; a later run asks only for R2.
rm -rf "${store:?}"/*
run </dev/null >"$work/out7" 2>&1 || { cat "$work/out7"; fail "run without R2 failed"; }
[ "$(keys | wc -w)" = 10 ] || fail "without R2: $(keys)"
grep -q 'Skipped: FORGE_BACKUP_S3_ENDPOINT' "$work/out7" || fail "no skip message"
printf '%s\n' https://acc.r2.cloudflarestorage.com/bucket AKID 'secret' | run >"$work/out8" 2>&1 \
  || { cat "$work/out8"; fail "R2 run failed"; }
grep -q 'Written to the Infisical project .*: FORGE_BACKUP_S3_ENDPOINT FORGE_BACKUP_S3_BUCKET FORGE_BACKUP_ACCESS_KEY_ID FORGE_BACKUP_SECRET_ACCESS_KEY$' \
  "$work/out8" || fail "the R2 run wrote more: $(cat "$work/out8")"
[ "$(value FORGE_BACKUP_S3_ENDPOINT)" = https://acc.r2.cloudflarestorage.com ] || fail "endpoint"
[ "$(value FORGE_BACKUP_S3_BUCKET)" = bucket ] || fail "bucket"
no_value_printed "$work/out8"

# 8. A wrong URL, or a missing token value, writes nothing.
rm "$store"/FORGE_BACKUP_*
cp -r "$store" "$work/before8"
for input in 'http://acc.r2.cloudflarestorage.com/bucket\nA\nB' 'https://acc.r2.cloudflarestorage.com/bucket/sub\nA\nB' \
  'https://acc.r2.cloudflarestorage.com/bucket\nA\n'; do
  # shellcheck disable=SC2059 # The input holds the line breaks.
  if printf "$input\n" | run >"$work/out9" 2>&1; then fail "accepted: $input"; fi
  diff -r "$work/before8" "$store" >/dev/null || fail "a refused R2 input changed the store"
done

# 9. --show needs a terminal; options are checked.
if run --show </dev/null >"$work/out10" 2>&1; then fail "--show without a terminal"; fi
grep -q 'shown in a terminal only' "$work/out10" || fail "--show: $(cat "$work/out10")"
if run --replace FORGEJO_ADMIN >/dev/null 2>&1; then fail "unknown --replace accepted"; fi
if run --admin-username admin >/dev/null 2>&1; then fail "the reserved admin login accepted"; fi
# --admin-username for an existing login is refused, not ignored.
if run --admin-username someone </dev/null >"$work/out11" 2>&1; then fail "--admin-username ignored"; fi
grep -q 'add --replace FORGEJO_ADMIN_USERNAME' "$work/out11" || fail "--admin-username: $(cat "$work/out11")"
# The answer is the bucket's S3 API URL: an s3: answer is refused.
rm -f "$store"/FORGE_BACKUP_*
if printf '%s\n' s3:https://acc.r2.cloudflarestorage.com/bucket A B | run >"$work/out12" 2>&1; then
  fail "an s3: answer was accepted"
fi

# 9b. Without the backup: its keys are neither generated nor asked.
rm -rf "${store:?}"/*
run --without-backup </dev/null >"$work/out15" 2>&1 || { cat "$work/out15"; fail "run without the backup failed"; }
[ "$(keys | wc -w)" = 9 ] || fail "without the backup: $(keys)"
case " $(keys)" in *' FORGE_BACKUP_'*) fail "a backup key was written without the backup" ;; esac
if grep -q 'S3 API URL\|Skipped' "$work/out15"; then fail "the backup was asked about: $(cat "$work/out15")"; fi
if run --without-backup --replace R2 </dev/null >/dev/null 2>&1; then fail "--without-backup --replace R2 accepted"; fi

# 10. An export that is not a JSON array stops the run: no key may look present.
cat >"$work/bin/infisical" <<'STUB'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  'login status') exit 0 ;;
  'user get') echo fake.session.token ;;
  'export '*) echo 'notice: something else than JSON' ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
STUB
if run </dev/null >"$work/out13" 2>&1; then fail "a broken export was accepted"; fi
grep -q 'not a JSON array' "$work/out13" || fail "broken export: $(cat "$work/out13")"
# 11. An instance without its store settings is refused.
mkdir "$work/empty"
if HOME=$work/home FORGE_SECRETS_TEST=1 PATH="$work/bin:$PATH" \
  "$repo_root/technocomplex/scripts/forge-secrets.sh" "$work/empty" "$repo_root" </dev/null >"$work/out14" 2>&1; then
  fail "an instance without values/secret-stores/values.yaml was accepted"
fi
grep -q 'has no values/secret-stores/values.yaml' "$work/out14" || fail "no store settings: $(cat "$work/out14")"
echo "forge-secrets: all tests passed"
