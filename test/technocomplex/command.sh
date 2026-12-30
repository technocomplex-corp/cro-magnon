#!/usr/bin/env bash
# Tests the technocomplex command (technocomplex/technocomplex) without Docker and without a
# cluster: stubs of docker, kubectl, helm and sops (test/technocomplex/stubs/) stand in for them.
# The docker stub runs the toolbox commands on the host, so this test needs, on the host: bash
# 4.4 or later, git, yq (v4), and the real kubectl and helm (for `kubectl kustomize` and
# `helm template` only; the stubs fake the cluster).
#
# It covers: help and the commands that moved out, the configuration (config file, options and
# their precedence), doctor, install on an empty cluster then again with nothing to change
# (idempotence), install from a cloned instance repository, rollback (its script, in the current
# directory), update, and the launcher.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
stubs=$root/test/technocomplex/stubs
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
for tool in git yq kubectl helm; do
  command -v "$tool" >/dev/null 2>&1 || fail "this test needs $tool on the host"
done
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# The defaults of HOME, not those of the machine running the test (CI runners set some).
unset XDG_CONFIG_HOME KUBECONFIG XDG_STATE_HOME
# The docker stub runs the toolbox scripts on the host, whose /tmp is no tmpfs.
export TECHNOCOMPLEX_TEST=1
REAL_KUBECTL=$(command -v kubectl) REAL_HELM=$(command -v helm)
export REAL_KUBECTL REAL_HELM

# ai-factory: the files of this working tree (tracked, and new ones not ignored), committed to a fresh repository with a
# bare origin; the command runs from a clone of it, as the installer leaves it.
src=$work/src
mkdir "$src"
(
  cd "$root"
  git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' file; do
    [ ! -e "$file" ] || cp --parents -- "$file" "$src"
  done
)
git -C "$src" init --quiet --initial-branch main
git -C "$src" add --all
git -C "$src" commit --quiet -m initial
git clone --quiet --bare "$src" "$work/ai-factory.git"
git -C "$src" remote add origin "$work/ai-factory.git"
git -C "$src" fetch --quiet origin
git -C "$src" branch --quiet --set-upstream-to origin/main
clone=$work/home/.local/share/technocomplex/ai-factory
git clone --quiet "$work/ai-factory.git" "$clone"
mkdir -p "$work/home/.local/bin"
printf '#!/usr/bin/env bash\nexec %q/technocomplex/technocomplex "$@"\n' "$clone" >"$work/home/.local/bin/technocomplex"
chmod +x "$work/home/.local/bin/technocomplex"

# The instance repository, as the instance layer is today: a bootstrap/ kustomization with the
# root application (patched with this ai-factory and the instance repository), SOPS with a
# repository credential kept encrypted, and the instance values of Argo CD.
instance=$work/instance
mkdir -p "$instance/bootstrap/repo-credentials" "$instance/values/argocd"
yq eval '
  .spec.source.repoURL = "file://'"$work"'/ai-factory.git"
  | .spec.source.helm.parameters += [
      {"name": "infra.enabled", "value": "true"},
      {"name": "infra.repoURL", "value": "git@example.com:org/instance.git", "forceString": true}]
' "$root/bootstrap/root-app.yaml" >"$instance/bootstrap/root-app.yaml"
cat >"$instance/bootstrap/instance-root.yaml" <<'EOF'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: instance-root
  namespace: argocd
spec:
  project: default
  destination: {server: https://kubernetes.default.svc, namespace: argocd}
  source: {repoURL: git@example.com:org/instance.git, targetRevision: main, path: bootstrap}
EOF
# A resource of the core group (no group in its apiVersion), in two namespaces.
cat >"$instance/bootstrap/configmaps.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata: {name: bootstrap-test, namespace: argocd}
data: {in: argocd}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: bootstrap-test, namespace: other}
data: {in: other}
EOF
cat >"$instance/bootstrap/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - root-app.yaml
  - instance-root.yaml
  - configmaps.yaml
EOF
cat >"$instance/bootstrap/repo-credentials/infra-repo.sops.yaml" <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  name: infra-repo
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  url: ENC[AES256_GCM,data:dGVzdA==,type:str] # plain: git@example.com:org/instance.git
  sshPrivateKey: ENC[AES256_GCM,data:dGVzdA==,type:str] # plain: not-a-key
sops:
  version: 3.13.3
EOF
printf 'creation_rules: []\n' >"$instance/.sops.yaml"
printf 'server:\n  replicas: 1\n' >"$instance/values/argocd/values.yaml"
git -C "$instance" init --quiet --initial-branch main
git -C "$instance" add --all
git -C "$instance" commit --quiet -m instance
git clone --quiet --bare "$instance" "$work/instance.git"

# The environment of every run: a fresh HOME, the stubs first on PATH, an empty cluster.
export STUB_STATE=$work/state STUB_CLUSTER=$work/cluster
mkdir -p "$STUB_STATE" "$STUB_CLUSTER"
printf 'apiVersion: v1\nkind: Config\nclusters: []\n' >"$work/kubeconfig"
home=$work/home
elsewhere=$work/elsewhere
mkdir -p "$elsewhere"
tc() { # runs technocomplex through the launcher, from another directory
  (cd "$elsewhere" && HOME="$home" XDG_CONFIG_HOME='' KUBECONFIG='' \
    PATH="$stubs:$home/.local/bin:$PATH" technocomplex "$@")
}
out=$work/out
expect() { # what the output must contain
  grep -qF -- "$1" "$out" || { cat "$out" >&2; fail "missing in the output: $1"; }
}
expect_not() {
  ! grep -qF -- "$1" "$out" || { cat "$out" >&2; fail "unexpected in the output: $1"; }
}

echo "==> help, without Docker"
(cd "$elsewhere" && HOME="$home" PATH="$home/.local/bin:/usr/bin:/bin" technocomplex help) >"$out" 2>&1 \
  || { cat "$out"; fail "help"; }
expect "Usage: technocomplex"
expect "--instance-file PATH"
[ "$(tc --help)" = "$(cat "$out")" ] || fail "--help differs from help"

echo "==> commands that are not the factory's"
for args in "vm apply" "cluster bootstrap" "check" "secret set x"; do
  # shellcheck disable=SC2086 # Split on purpose.
  if tc $args >"$out" 2>&1; then fail "technocomplex $args succeeded"; fi
done
tc vm apply >"$out" 2>&1 || true
expect "manages the factory only"
tc secret set >"$out" 2>&1 || true
expect "secret store"
if tc --bogus doctor >"$out" 2>&1; then fail "an unknown option was accepted"; fi
expect "unknown option --bogus"
if tc --context >"$out" 2>&1; then fail "an option without its value was accepted"; fi
expect "--context needs a value"

echo "==> doctor without configuration"
if tc doctor >"$out" 2>&1; then fail "doctor succeeded with nothing configured"; fi
expect "Docker daemon reachable"
expect "toolbox image technocomplex-toolbox:"
expect "no config file"
expect "no instance: neither instance.file nor instance.repositories is set"
expect "kubeconfig $home/.kube/config not readable"

echo "==> the config file, and the options over it"
config_dir=$home/.config/technocomplex
mkdir -p "$config_dir"
cat >"$config_dir/config.yaml" <<EOF
instance:
  file: $instance/factory.yaml
  repositories:
    - $work/instance.git
kubeconfig: ../../kubeconfig-missing
context: from-file
EOF
if tc doctor >"$out" 2>&1; then fail "doctor succeeded with a missing kubeconfig"; fi
expect "config file $config_dir/config.yaml"
expect "instance clone $instance"
expect "no factory.yaml yet"
# Relative to the config file's directory.
expect "kubeconfig $config_dir/../../kubeconfig-missing not readable"
tc doctor --kubeconfig "$work/kubeconfig" --context from-option >"$out" 2>&1 || { cat "$out"; fail "doctor"; }
expect "Kubernetes API answers (kubeconfig $work/kubeconfig, context from-option)"
expect "Everything required is there."
# A relative option is relative to the current directory; the default config file can be
# replaced by --config.
(cd "$work" && HOME="$home" PATH="$stubs:$home/.local/bin:$PATH" \
  technocomplex --config "$config_dir/config.yaml" --kubeconfig kubeconfig doctor) >"$out" 2>&1 \
  || { cat "$out"; fail "doctor with a relative --kubeconfig"; }
expect "Kubernetes API answers (kubeconfig $work/kubeconfig, context from-file)"
if tc --config "$work/missing.yaml" doctor >"$out" 2>&1; then fail "a missing --config was accepted"; fi
expect "cannot read the config file $work/missing.yaml"
printf 'kubeconfig: x\nkubecontext: y\n' >"$work/bad.yaml"
if tc --config "$work/bad.yaml" install >"$out" 2>&1; then fail "an unknown key was accepted"; fi
expect "unknown key or wrong type: kubecontext"
printf 'instance:\n  repositories: one\n' >"$work/bad.yaml"
if tc --config "$work/bad.yaml" install >"$out" 2>&1; then fail "a wrong type was accepted"; fi
expect "unknown key or wrong type: instance.repositories"
printf 'instance:\n  repositories:\n    - url: x\n' >"$work/bad.yaml"
if tc --config "$work/bad.yaml" install >"$out" 2>&1; then fail "a map in the repositories was accepted"; fi
expect "unknown key or wrong type: instance.repositories.0.url"
# The instance repository is the root of the clone that holds instance.file.
mkdir -p "$instance/sub"
tc doctor --instance-file "$instance/sub/factory.yaml" --kubeconfig "$work/kubeconfig" >"$out" 2>&1 \
  || { cat "$out"; fail "doctor with instance.file in a subdirectory"; }
expect "instance clone $instance"
# Only options, no config file at all.
rm "$config_dir/config.yaml"
tc doctor --instance-repository "$work/missing.git" --instance-repository "$work/instance.git" \
  --kubeconfig "$work/kubeconfig" >"$out" 2>&1 || { cat "$out"; fail "doctor with options only"; }
expect "instance repository $work/missing.git not readable"
expect "instance repository $work/instance.git readable"
cat >"$config_dir/config.yaml" <<EOF
instance:
  file: $instance/factory.yaml
kubeconfig: $work/kubeconfig
context: test
EOF

echo "==> install --dry-run on an empty cluster changes nothing"
tc install --dry-run >"$out" 2>&1 </dev/null || { cat "$out"; fail "install --dry-run"; }
expect "would create the namespace argocd"
expect "would create the Secret argocd/sops-age"
expect "would restore the repository credentials argocd/infra-repo"
expect "would helm install argocd argo-cd"
expect "would apply Application argocd/root"
expect "would apply Application argocd/instance-root"
expect "would apply ConfigMap argocd/bootstrap-test"
expect "would apply ConfigMap other/bootstrap-test"
expect "Nothing was changed."
[ -z "$(ls -A "$STUB_CLUSTER")" ] || fail "the dry run changed the cluster: $(ls -R "$STUB_CLUSTER")"
! grep -qE '^(-n [^ ]+ )?(create|apply)' "$STUB_STATE/kubectl.log" || fail "the dry run wrote with kubectl"
grep -q ' install ' "$STUB_STATE/helm.log" 2>/dev/null && fail "the dry run ran helm install"

echo "==> install on an empty cluster"
if printf 'not-a-key\n' | tc install >"$out" 2>&1; then fail "install accepted a wrong age key"; fi
expect "this is not an age private key"
rm -rf "${STUB_CLUSTER:?}"/*
printf 'AGE-SECRET-KEY-1TEST\n' | tc install >"$out" 2>&1 || { cat "$out"; fail "install"; }
expect "create the namespace argocd"
expect "restore the repository credentials argocd/infra-repo"
expect "Argo CD has credentials for git@example.com:org/instance.git"
expect "every Application is Synced and Healthy"
expect "Done: "
[ -e "$STUB_CLUSTER/secret/argocd/sops-age" ] || fail "no sops-age Secret"
[ "$(yq eval '.stringData.sshPrivateKey' "$STUB_CLUSTER/secret/argocd/infra-repo")" = not-a-key ] \
  || fail "the repository credentials were not decrypted"
release=$(cat "$STUB_CLUSTER/helm/argocd/argocd")
version=$(yq eval '.applications.argocd.chart.version' "$root/apps/values.yaml")
grep -qF "install argocd argo-cd --repo https://argoproj.github.io/argo-helm --version $version" <<<"$release" \
  || fail "helm install: $release"
# ai-factory's values first, then the instance's, as in the argocd Application.
grep -qE -- "--values [^ ]*/ai-factory/values/argocd/values.yaml --values $instance/values/argocd/values.yaml" <<<"$release" \
  || fail "helm install values: $release"
[ "$(yq eval '.spec.source.repoURL' "$STUB_CLUSTER/application/argocd/root")" = "file://$work/ai-factory.git" ] \
  || fail "root application not applied"
[ -e "$STUB_CLUSTER/application/argocd/instance-root" ] || fail "instance-root not applied"
[ "$(yq eval '.data.in' "$STUB_CLUSTER/configmap/argocd/bootstrap-test")" = argocd ] || fail "ConfigMap argocd/bootstrap-test"
[ "$(yq eval '.data.in' "$STUB_CLUSTER/configmap/other/bootstrap-test")" = other ] || fail "ConfigMap other/bootstrap-test"

echo "==> install again: nothing to change"
: >"$STUB_STATE/kubectl.log"
: >"$STUB_STATE/helm.log"
tc install --dry-run >"$out" 2>&1 </dev/null || { cat "$out"; fail "install --dry-run"; }
expect "Dry run: nothing to change, the factory is installed."
tc install >"$out" 2>&1 </dev/null || { cat "$out"; fail "install, second run"; }
expect "Nothing changed: the factory was already installed."
expect "Helm release argocd/argocd exists"
expect "Application argocd/root exists"
expect_not "Private age key"
! grep -qE '^(-n [^ ]+ )?(create|apply)' "$STUB_STATE/kubectl.log" || fail "the second run wrote with kubectl: $(cat "$STUB_STATE/kubectl.log")"
! grep -q ' install ' "$STUB_STATE/helm.log" || fail "the second run ran helm install"

echo "==> install waits for the Applications, within its timeout"
touch "$STUB_CLUSTER/apps-progressing"
if tc install --wait-timeout 1 >"$out" 2>&1 </dev/null; then fail "install succeeded with Applications not ready"; fi
expect "not ready: root (Synced, Progressing)"
tc install --wait-timeout 0 >"$out" 2>&1 </dev/null || { cat "$out"; fail "install --wait-timeout 0"; }
rm "$STUB_CLUSTER/apps-progressing"

echo "==> install stops when Argo CD cannot read the instance repository"
rm "$STUB_CLUSTER/secret/argocd/infra-repo"
git -C "$instance" rm --quiet -r bootstrap/repo-credentials
git -C "$instance" commit --quiet -m "no backup"
if tc install >"$out" 2>&1 </dev/null; then fail "install succeeded without repository credentials"; fi
expect "Argo CD has no credentials for the instance repository git@example.com:org/instance.git"

echo "==> a credential template (repo-creds) whose URL is a prefix of the instance repository"
printf '%s\n' 'metadata:' '  labels: {argocd.argoproj.io/secret-type: repo-creds}' \
  'stringData: {url: "git@example.com:org"}' >"$STUB_CLUSTER/secret/argocd/org-creds"
tc install >"$out" 2>&1 </dev/null || { cat "$out"; fail "install with a repo-creds Secret"; }
expect "Argo CD has credentials for git@example.com:org/instance.git"
expect "Nothing changed"

echo "==> install from a cloned instance repository, the cluster unreachable"
touch "$STUB_CLUSTER/down"
: >"$work/empty.yaml"
if tc install --config "$work/empty.yaml" --instance-repository "$work/instance.git" --kubeconfig "$work/kubeconfig" \
  >"$out" 2>&1 </dev/null; then fail "install succeeded with the cluster down"; fi
expect "Instance: $work/instance.git"
expect "the Kubernetes API does not answer"
rm "$STUB_CLUSTER/down"

echo "==> forge-secrets, forge-accounts and secrets run their script with the instance and this clone"
# The scripts themselves are tested by forge-secrets.sh, forge-accounts.sh and secrets.sh; here, only how
# technocomplex runs them: fixed paths in the toolbox, mapped back by the docker stub.
if tc forge-secrets </dev/null >"$out" 2>&1; then fail "forge-secrets ran without the store settings"; fi
expect "the instance repository has no values/secret-stores/values.yaml"
mkdir -p "$instance/values/secret-stores"
printf 'infisical:\n  hostAPI: https://infisical.example.com\n' >"$instance/values/secret-stores/values.yaml"
if tc forge-secrets --bogus </dev/null >"$out" 2>&1; then fail "forge-secrets accepted --bogus"; fi
expect "usage: technocomplex forge-secrets"
if tc forge-accounts </dev/null >"$out" 2>&1; then fail "forge-accounts ran without tokens.yaml"; fi
expect "the instance repository has no values/forge-config/tokens.yaml"
run_line=$(grep '^run ' "$STUB_STATE/docker.log" | tail -n 1)
for part in "dst=/run/technocomplex/instance,readonly" "dst=/run/technocomplex/ai-factory,readonly" \
  "src=$work/kubeconfig,dst=/run/technocomplex/kubeconfig,readonly" "KUBECONFIG=/run/technocomplex/kubeconfig" \
  "TECHNOCOMPLEX_CONTEXT=test" "--tmpfs /tmp:" \
  "/run/technocomplex/ai-factory/technocomplex/scripts/forge-accounts.sh /run/technocomplex/instance /run/technocomplex/ai-factory"; do
  grep -qF -- "$part" <<<"$run_line" || fail "forge-accounts: docker run lacks $part: $run_line"
done
tc forge-accounts --kubeconfig "$work/missing" </dev/null >"$out" 2>&1 || true
expect "No readable kubeconfig at $work/missing"
if tc secrets --bogus </dev/null >"$out" 2>&1; then fail "secrets accepted --bogus"; fi
expect "usage: technocomplex secrets"
run_line=$(grep '^run ' "$STUB_STATE/docker.log" | tail -n 1)
grep -qF -- "/run/technocomplex/ai-factory/technocomplex/scripts/secrets.sh /run/technocomplex/instance /run/technocomplex/ai-factory" \
  <<<"$run_line" || fail "secrets: docker run lacks its script: $run_line"
# agent-kubeconfig: with the session and the cluster (test/technocomplex/agent-kubeconfig.sh tests the script).
if tc agent-kubeconfig --bogus </dev/null >"$out" 2>&1; then fail "agent-kubeconfig accepted --bogus"; fi
run_line=$(grep '^run ' "$STUB_STATE/docker.log" | tail -n 1)
for part in "dst=/run/technocomplex/instance,readonly" "KUBECONFIG=/run/technocomplex/kubeconfig" \
  "TECHNOCOMPLEX_CONTEXT=test" "INFISICAL_SESSION_DIR=" \
  "/run/technocomplex/ai-factory/technocomplex/scripts/agent-kubeconfig.sh /run/technocomplex/instance /run/technocomplex/ai-factory --bogus"; do
  grep -qF -- "$part" <<<"$run_line" || fail "agent-kubeconfig: docker run lacks $part: $run_line"
done
if tc agent-kubeconfig --kubeconfig "$work/missing" </dev/null >"$out" 2>&1; then fail "agent-kubeconfig ran without a kubeconfig"; fi
expect "agent-kubeconfig needs the cluster"
rm -rf "$instance/values/secret-stores"

echo "==> the kubeconfig read from Infisical, with the session kept on this machine"
session=$home/.local/state/technocomplex/infisical
printf '# from-infisical\napiVersion: v1\nkind: Config\n' >"$STUB_STATE/kubeconfig-from-infisical"
cat >"$work/infisical-config.yaml" <<EOF
instance:
  file: $instance/factory.yaml
kubeconfigSecret:
  domain: https://infisical.example.com
  projectId: test-project
context: test
EOF
: >"$STUB_STATE/kubeconfig.log"
if tc --config "$work/infisical-config.yaml" doctor </dev/null >"$out" 2>&1; then fail "doctor succeeded without an Infisical login"; fi
expect "Kubernetes API does not answer (kubeconfig Infisical project test-project (prod, KUBECONFIG), context test)"
expect "not logged in to Infisical (https://infisical.example.com)"
[ "$(stat -c %a "$session")" = 700 ] || fail "the session directory is not 0700"
# Logged in once (what `infisical login` leaves in the session directory): no login asked again.
echo '{"loggedInUser": "owner"}' >"$session/infisical-config.json"
tc --config "$work/infisical-config.yaml" doctor </dev/null >"$out" 2>&1 || { cat "$out"; fail "doctor with the Infisical kubeconfig"; }
expect "Kubernetes API answers (kubeconfig Infisical project test-project (prod, KUBECONFIG), context test)"
grep -qx '# from-infisical' "$STUB_STATE/kubeconfig.log" || fail "kubectl did not get the kubeconfig of Infisical"
grep -q '^secrets get KUBECONFIG --plain --silent --domain https://infisical.example.com --projectId test-project --env prod --path /$' \
  "$STUB_STATE/infisical.log" || fail "the kubeconfig was not read from the project: $(cat "$STUB_STATE/infisical.log")"
! grep -q '^login --domain' "$STUB_STATE/infisical.log" || fail "a login was asked although the session is kept"
run_line=$(grep '^run ' "$STUB_STATE/docker.log" | tail -n 1)
for part in "src=$session,dst=/run/technocomplex/infisical-session" "INFISICAL_SESSION_DIR=/run/technocomplex/infisical-session" \
  "TECHNOCOMPLEX_KUBECONFIG_PROJECT=test-project" "--tmpfs /tmp:"; do
  grep -qF -- "$part" <<<"$run_line" || fail "docker run lacks $part: $run_line"
done
# --kubeconfig wins over kubeconfigSecret.
tc --config "$work/infisical-config.yaml" --kubeconfig "$work/kubeconfig" doctor </dev/null >"$out" 2>&1 \
  || { cat "$out"; fail "doctor with --kubeconfig over kubeconfigSecret"; }
expect "Kubernetes API answers (kubeconfig $work/kubeconfig, context test)"
! grep '^run ' "$STUB_STATE/docker.log" | tail -n 1 | grep -q TECHNOCOMPLEX_KUBECONFIG_PROJECT || fail "--kubeconfig did not win"
# The options, without a config file.
tc --config "$work/empty.yaml" --instance-file "$instance/factory.yaml" --kubeconfig-secret-project other-project \
  --kubeconfig-secret-domain https://infisical.example.com --kubeconfig-secret-environment dev \
  --kubeconfig-secret-key ADMIN_KUBECONFIG doctor </dev/null >"$out" 2>&1 || { cat "$out"; fail "doctor with the options"; }
grep -q -- '--projectId other-project --env dev' "$STUB_STATE/infisical.log" || fail "the options were not used"
grep -q '^secrets get ADMIN_KUBECONFIG ' "$STUB_STATE/infisical.log" || fail "--kubeconfig-secret-key not used"
printf 'kubeconfig: x\nkubeconfigSecret: {projectId: p, domain: https://infisical.example.com}\n' >"$work/bad.yaml"
if tc --config "$work/bad.yaml" install </dev/null >"$out" 2>&1; then fail "kubeconfig and kubeconfigSecret both accepted"; fi
expect "set kubeconfig (a file) or kubeconfigSecret (Infisical), not both"
printf 'kubeconfigSecret: {projectId: p}\n' >"$work/bad.yaml"
if tc --config "$work/bad.yaml" install </dev/null >"$out" 2>&1; then fail "kubeconfigSecret without its domain accepted"; fi
expect "without kubeconfigSecret.domain"

echo "==> shell: the current directory, and a kubeconfig of Infisical that cannot be read"
rm -f "$session/infisical-config.json"
# $elsewhere is under /tmp: mounted at /run/technocomplex/work, mapped back by the docker stub.
tc --config "$work/infisical-config.yaml" shell pwd </dev/null >"$out" 2>&1 || { cat "$out"; fail "shell without an Infisical login"; }
expect "warning: running without the cluster's kubeconfig."
grep -qx "$elsewhere" "$out" || fail "shell did not run in the current directory: $(cat "$out")"
grep '^run ' "$STUB_STATE/docker.log" | tail -n 1 | grep -qF "src=$elsewhere,dst=/run/technocomplex/work" \
  || fail "a current directory under /tmp is not mounted at /run/technocomplex/work"
echo '{"loggedInUser": "owner"}' >"$session/infisical-config.json"

echo "==> status and forge init run their script"
tc --config "$work/infisical-config.yaml" status </dev/null >"$out" 2>&1 || { cat "$out"; fail "status"; }
expect "Applications: "
expect "Forge:        off (no Application forgejo)"
if tc --config "$work/infisical-config.yaml" forge init </dev/null >"$out" 2>&1; then fail "forge init succeeded without the store settings"; fi
expect "FAILED   secrets"
grep '^run ' "$STUB_STATE/docker.log" | tail -n 1 \
  | grep -qF "/run/technocomplex/ai-factory/technocomplex/scripts/forge-init.sh /run/technocomplex/instance /run/technocomplex/ai-factory" \
  || fail "forge init: not the forge-init script"
if tc forge bogus </dev/null >"$out" 2>&1; then fail "forge bogus accepted"; fi
expect "forge takes init, migrate, secrets or accounts"

echo "==> rollback runs its script in the current directory"
if tc rollback </dev/null >"$out" 2>&1; then fail "rollback without a service accepted"; fi
expect "rollback takes a service"
# The stub cluster has no Application forgejo: the script runs, and refuses.
if (cd "$elsewhere" && tc --config "$work/infisical-config.yaml" rollback forgejo --dry-run </dev/null >"$out" 2>&1); then
  fail "rollback of a service without its Application succeeded"
fi
grep '^run ' "$STUB_STATE/docker.log" | tail -n 1 \
  | grep -qF "/run/technocomplex/ai-factory/scripts/backup/rollback.sh forgejo --dry-run" || fail "rollback: not the rollback script"
grep '^run ' "$STUB_STATE/docker.log" | tail -n 1 | grep -qF "src=$elsewhere,dst=/run/technocomplex/work" \
  || fail "rollback does not run in the current directory (the snapshot goes there)"

echo "==> logout"
tc logout >"$out" 2>&1 || { cat "$out"; fail "logout"; }
expect "Infisical session revoked on the server."
expect "Removed the Infisical session of this machine ($session)"
[ ! -e "$session" ] || fail "the session directory is still there"
tc logout >"$out" 2>&1 || fail "logout without a session"
expect "No Infisical session on this machine"

echo "==> update"
tc update >"$out" 2>&1 || { cat "$out"; fail "update"; }
expect "Already up to date"
expect "toolbox image is unchanged"
expect_not "commits that are not in"
git -C "$clone" commit --quiet --allow-empty -m local
tc update >"$out" 2>&1 || { cat "$out"; fail "update with a local commit"; }
expect "commits that are not in origin/main"
git -C "$clone" reset --quiet --hard origin/main
echo change >>"$src/README.md"
git -C "$src" commit --quiet -am readme
git -C "$src" push --quiet origin main
tc update >"$out" 2>&1 || { cat "$out"; fail "update"; }
expect "Updated main"
[ "$(git -C "$clone" rev-parse HEAD)" = "$(git -C "$src" rev-parse HEAD)" ] || fail "update: not fast-forwarded"
echo local >>"$clone/README.md"
if tc update >"$out" 2>&1; then fail "update accepted local changes"; fi
expect "local changes"
git -C "$clone" checkout --quiet -- README.md
git -C "$clone" commit --quiet --allow-empty -m local
echo upstream >>"$src/README.md"
git -C "$src" commit --quiet -am upstream
git -C "$src" push --quiet origin main
head=$(git -C "$clone" rev-parse HEAD)
if tc update >"$out" 2>&1; then fail "update accepted a divergence"; fi
expect "diverged"
[ "$(git -C "$clone" rev-parse HEAD)" = "$head" ] || fail "update moved HEAD despite a divergence"
git -C "$clone" reset --quiet --hard origin/main
echo '# test' >>"$src/technocomplex/toolbox/Dockerfile"
git -C "$src" commit --quiet -am toolbox
git -C "$src" push --quiet origin main
touch "$STUB_STATE/build-fails"
if tc update >"$out" 2>&1; then fail "update did not try to rebuild the toolbox"; fi
expect "The toolbox changed"
rm "$STUB_STATE/build-fails"
tc update >"$out" 2>&1 || { cat "$out"; fail "update"; }
expect "Already up to date"

echo "==> through a symbolic link"
ln -s "$clone/technocomplex/technocomplex" "$work/link"
[ "$("$work/link" help)" = "$(tc help)" ] || fail "help differs through a symbolic link"

echo "OK"
