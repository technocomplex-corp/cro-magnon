#!/usr/bin/env bash
# Checks of the certificates package (docs/certificates.md#tests), run on pull requests:
#   1. renders cert-manager (official chart, factory defaults) and the ClusterIssuers of
#      charts/cluster-issuers with their ExternalSecret, and checks what they must hold: the
#      Let's Encrypt staging and production issuers, the DNS-01 Cloudflare solver reading the
#      Secret that the ExternalSecret creates from the store key CLOUDFLARE_DNS_API_TOKEN, the
#      CRDs, the public resolvers of the DNS-01 self-check;
#   2. renders the factory's Ingresses (Forgejo, Grafana, Argo CD) as an instance turns their TLS
#      on, and checks that each asks a ClusterIssuer of the factory for a certificate of its host;
#   3. checks Traefik's fixed default certificate (transitional): off by default, with no
#      Application and no TLSStore; on, its Application, the TLSStore `default` and the
#      ExternalSecret it reads, from the store keys TRAEFIK_DEFAULT_TLS_CERT and _KEY;
#   4. validates the manifests with kubeconform (strict) and the pod rules of test/lib;
#   5. applies Pod Security `restricted`, which cert-manager's namespace enforces, to its pods with
#      the Kyverno CLI, and checks that the policy refuses a privileged pod.
#
# Requires: helm, yq (v4), kubeconform, kyverno, python3. Needs network access to the chart
# repositories and to the CRD schema catalog.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The chart of an Application of apps/values.yaml, rendered with its factory defaults and VALUES...
render_app() { # NAME OUT [helm args...]
  local name=$1 file=$2 app namespace release repo chart version chart_ref values=()
  shift 2
  app="$(yq ".applications.\"$name\"" "$root/apps/values.yaml")"
  [[ "$app" != "null" ]] || fail "applications.$name is missing from apps/values.yaml"
  namespace="$(yq '.namespace' <<<"$app")"
  release="$(yq ".releaseName // \"$name\"" <<<"$app")"
  [[ -f "$root/values/$name/values.yaml" ]] && values+=(--values "$root/values/$name/values.yaml")
  if [[ "$(yq '.chart != null' <<<"$app")" == "true" ]]; then
    repo="$(yq '.chart.repoURL' <<<"$app")"
    chart="$(yq '.chart.name' <<<"$app")"
    version="$(yq '.chart.version' <<<"$app")"
    if [[ "$repo" == *://* ]]; then chart_ref=("$chart" --repo "$repo"); else chart_ref=("oci://$repo/$chart"); fi
    helm template "$release" "${chart_ref[@]}" --version "$version" --namespace "$namespace" \
      --include-crds ${values[@]+"${values[@]}"} "$@" > "$file" 2>/dev/null \
      || fail "cannot render $name ($chart $version)"
  else
    helm lint --strict "$root/$(yq '.path' <<<"$app")" > /dev/null
    helm template "$release" "$root/$(yq '.path' <<<"$app")" --namespace "$namespace" \
      ${values[@]+"${values[@]}"} "$@" > "$file"
  fi
  # Resources rendered without a namespace land in the Application's (cluster-scoped ones too:
  # harmless for the checks below).
  yq -i "(select(.metadata != null and .metadata.namespace == null) | .metadata.namespace) = \"$namespace\"" "$file"
}

echo "==> Applications"
for name in cert-manager cluster-issuers; do
  [[ "$(yq ".applications.\"$name\".enabled" "$root/apps/values.yaml")" == "false" ]] \
    || fail "applications.$name must be off by default: the instance turns it on with its token"
  [[ "$(yq ".applications.\"$name\".namespace" "$root/apps/values.yaml")" == "cert-manager" ]] \
    || fail "applications.$name must deploy to cert-manager: cert-manager reads the Secrets of ClusterIssuers there"
done
[[ "$(yq '.applications."cert-manager".syncWave < .applications."cluster-issuers".syncWave' "$root/apps/values.yaml")" == "true" ]] \
  || fail "cluster-issuers must come after cert-manager, whose CRDs it needs"
[[ "$(yq '.applications."cluster-issuers".externalSecrets' "$root/apps/values.yaml")" == "true" ]] \
  || fail "cluster-issuers must take its token from the secret store (externalSecrets: true)"
[[ "$(yq '.applications."cert-manager".chart.version' "$root/apps/values.yaml")" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || fail "cert-manager's chart must be pinned to a release"

echo "==> cert-manager"
render_app cert-manager "$out/cert-manager.yaml"
echo "    $(yq -N '.kind' "$out/cert-manager.yaml" | sort | uniq -c | xargs)"
for crd in certificates.cert-manager.io clusterissuers.cert-manager.io issuers.cert-manager.io; do
  yq -e "select(.kind == \"CustomResourceDefinition\" and .metadata.name == \"$crd\")" "$out/cert-manager.yaml" > /dev/null \
    || fail "cert-manager renders no CRD $crd: crds.enabled must stay on"
done
args="$(yq -N 'select(.kind == "Deployment" and .metadata.name == "cert-manager") | .spec.template.spec.containers[0].args[]' "$out/cert-manager.yaml")"
grep -qx -- '--dns01-recursive-nameservers-only=true' <<<"$args" \
  || fail "the DNS-01 self-check must use the public resolvers only"
grep -q -- '--dns01-recursive-nameservers=' <<<"$args" || fail "no recursive resolvers for the DNS-01 self-check"

echo "==> ClusterIssuers"
render_app cluster-issuers "$out/cluster-issuers.yaml"
issuer_names="$(yq -N 'select(.kind == "ClusterIssuer") | .metadata.name' "$out/cluster-issuers.yaml" | sort | xargs)"
[[ "$issuer_names" == "letsencrypt-prod letsencrypt-staging" ]] || fail "ClusterIssuers: '$issuer_names'"
issuer() { yq -N "select(.kind == \"ClusterIssuer\" and .metadata.name == \"$1\") | $2" "$out/cluster-issuers.yaml"; }
[[ "$(issuer letsencrypt-prod .spec.acme.server)" == https://acme-v02.api.letsencrypt.org/directory ]] \
  || fail "letsencrypt-prod must use Let's Encrypt's production directory"
[[ "$(issuer letsencrypt-staging .spec.acme.server)" == https://acme-staging-v02.api.letsencrypt.org/directory ]] \
  || fail "letsencrypt-staging must use Let's Encrypt's staging directory"
[[ "$(issuer letsencrypt-prod .spec.acme.privateKeySecretRef.name)" != "$(issuer letsencrypt-staging .spec.acme.privateKeySecretRef.name)" ]] \
  || fail "the two issuers must keep their ACME accounts apart"
[[ "$(issuer letsencrypt-prod '.spec.acme.email // ""')" == "" ]] || fail "no e-mail by default"
token_ref="$(issuer letsencrypt-prod '.spec.acme.solvers[0].dns01.cloudflare.apiTokenSecretRef | .name + "/" + .key')"

helm lint --strict "$root/charts/component-secrets" --values "$root/values/cluster-issuers/external-secrets.yaml" > /dev/null
helm template cluster-issuers-secrets "$root/charts/component-secrets" --namespace cert-manager \
  --values "$root/values/cluster-issuers/external-secrets.yaml" > "$out/cluster-issuers-secrets.yaml"
secret_ref="$(yq -N 'select(.kind == "ExternalSecret") | .spec.target.name + "/" + .spec.data[0].secretKey' "$out/cluster-issuers-secrets.yaml")"
[[ "$token_ref" == "$secret_ref" ]] \
  || fail "the Cloudflare solver reads $token_ref, the ExternalSecret creates $secret_ref"
[[ "$(yq -N 'select(.kind == "ExternalSecret") | .spec.data[0].remoteRef.key' "$out/cluster-issuers-secrets.yaml")" == CLOUDFLARE_DNS_API_TOKEN ]] \
  || fail "the token's store key must be CLOUDFLARE_DNS_API_TOKEN (technocomplex secrets writes it)"

# The optional values: an e-mail, a DNS zone selector, solvers of the instance's own.
helm template cluster-issuers "$root/charts/cluster-issuers" --set acme.email=owner@example.com \
  --set 'cloudflare.dnsZones={example.com}' \
  --set 'issuers.letsencrypt-staging.solvers[0].http01.ingress.ingressClassName=traefik' > "$out/issuers-options.yaml"
yq -e 'select(.metadata.name == "letsencrypt-prod") | .spec.acme.email == "owner@example.com" and .spec.acme.solvers[0].selector.dnsZones[0] == "example.com"' \
  "$out/issuers-options.yaml" > /dev/null || fail "acme.email or cloudflare.dnsZones are not applied"
yq -e 'select(.metadata.name == "letsencrypt-staging") | (.spec.acme.solvers | length) == 1 and .spec.acme.solvers[0].http01 != null' \
  "$out/issuers-options.yaml" > /dev/null || fail "an issuer's own solvers do not replace the default"

echo "==> The factory's Ingresses ask for a certificate"
# As an instance turns TLS on for each host (docs/certificates.md#turn-it-on-in-an-instance).
render_app forgejo "$out/forgejo.yaml" --set ingress.enabled=true \
  --set 'ingress.hosts[0].host=forge.example.com' --set 'ingress.hosts[0].paths[0].path=/' \
  --set 'ingress.hosts[0].paths[0].pathType=Prefix' \
  --set 'ingress.tls[0].secretName=forgejo-tls' --set 'ingress.tls[0].hosts[0]=forge.example.com'
render_app monitoring "$out/monitoring.yaml" --api-versions operator.victoriametrics.com/v1beta1/VMRule \
  --set grafana.ingress.enabled=true --set 'grafana.ingress.hosts[0]=grafana.example.com' \
  --set 'grafana.ingress.tls[0].secretName=grafana-tls' --set 'grafana.ingress.tls[0].hosts[0]=grafana.example.com'
render_app argocd "$out/argocd.yaml" --set global.domain=argocd.example.com \
  --set server.ingress.enabled=true --set server.ingress.tls=true
for pair in forgejo:forge.example.com monitoring:grafana.example.com argocd:argocd.example.com; do
  app=${pair%%:*} host=${pair#*:}
  ingress="$(yq -N "select(.kind == \"Ingress\") | select(.spec.rules[].host == \"$host\")" "$out/$app.yaml")"
  [[ -n "$ingress" ]] || fail "$app renders no Ingress for $host"
  wanted="$(yq '.metadata.annotations["cert-manager.io/cluster-issuer"] // ""' <<<"$ingress")"
  [[ " $issuer_names " == *" $wanted "* ]] \
    || fail "$app's Ingress asks the issuer '$wanted', not one of charts/cluster-issuers ($issuer_names)"
  yq -e ".spec.tls[] | select(.hosts[] == \"$host\") | .secretName" <<<"$ingress" > /dev/null \
    || fail "$app's Ingress lists no TLS secret for $host"
  echo "    $app: $host from $wanted"
done

echo "==> Traefik's fixed default certificate (transitional)"
tdc=traefik-default-certificate
apps() { yq "$1" "$root/apps/values.yaml"; }
[[ "$(apps ".applications.\"$tdc\".enabled")" == "false" ]] || fail "applications.$tdc must be off by default"
[[ "$(apps ".applications.\"$tdc\".namespace")" == "$(apps '.applications.traefik.namespace')" ]] \
  || fail "applications.$tdc must deploy to Traefik's namespace"
[[ "$(apps ".applications.traefik.syncWave < .applications.\"$tdc\".syncWave and .applications.\"secret-stores\".syncWave < .applications.\"$tdc\".syncWave")" == "true" ]] \
  || fail "$tdc must come after traefik (its TLSStore CRD) and secret-stores (its Secret)"
[[ "$(apps ".applications.\"$tdc\".externalSecrets")" == "true" ]] \
  || fail "$tdc must take its certificate from the secret store (externalSecrets: true)"
# Off (the default): no Application, and Traefik renders no TLSStore of its own.
helm template root "$root/apps" --namespace argocd --set externalSecrets.enabled=true > "$out/apps-off.yaml"
if yq -e "select(.kind == \"Application\" and .metadata.name == \"$tdc\")" "$out/apps-off.yaml" > /dev/null 2>&1; then
  fail "$tdc is rendered while it is off"
fi
render_app traefik "$out/traefik.yaml"
if yq -e 'select(.kind == "TLSStore")' "$out/traefik.yaml" > /dev/null 2>&1; then
  fail "Traefik renders a TLSStore of its own: it would conflict with $tdc's"
fi
# On: the Application, its chart and its ExternalSecret.
helm template root "$root/apps" --namespace argocd --set externalSecrets.enabled=true \
  --set "applications.$tdc.enabled=true" > "$out/apps-on.yaml"
yq -e "select(.kind == \"Application\" and .metadata.name == \"$tdc\") | .spec.sources[] | select(.path == \"charts/$tdc\")" \
  "$out/apps-on.yaml" > /dev/null || fail "$tdc on renders no Application with charts/$tdc"
yq -e "select(.metadata.name == \"$tdc\") | .spec.sources[] | select(.path == \"charts/component-secrets\") | .helm.valueFiles[] | select(. == \"\$factory/values/$tdc/external-secrets.yaml\")" \
  "$out/apps-on.yaml" > /dev/null || fail "$tdc on does not read values/$tdc/external-secrets.yaml"
render_app "$tdc" "$out/$tdc.yaml"
[[ "$(yq -N 'select(.kind == "TLSStore") | .metadata.name + "/" + .metadata.namespace' "$out/$tdc.yaml")" == "default/traefik" ]] \
  || fail "$tdc must render the TLSStore default (the only one Traefik reads) in Traefik's namespace"
helm lint --strict "$root/charts/component-secrets" --values "$root/values/$tdc/external-secrets.yaml" > /dev/null
helm template "$tdc-secrets" "$root/charts/component-secrets" --namespace traefik \
  --values "$root/values/$tdc/external-secrets.yaml" > "$out/$tdc-secrets.yaml"
[[ "$(yq -N 'select(.kind == "TLSStore") | .spec.defaultCertificate.secretName' "$out/$tdc.yaml")" == \
   "$(yq -N 'select(.kind == "ExternalSecret") | .spec.target.name' "$out/$tdc-secrets.yaml")" ]] \
  || fail "the TLSStore does not read the Secret the ExternalSecret creates"
[[ "$(yq -N 'select(.kind == "ExternalSecret") | .spec.data[] | .secretKey + "=" + .remoteRef.key' "$out/$tdc-secrets.yaml" | sort | xargs)" == \
   "tls.crt=TRAEFIK_DEFAULT_TLS_CERT tls.key=TRAEFIK_DEFAULT_TLS_KEY" ]] \
  || fail "the ExternalSecret must map tls.crt and tls.key to the keys technocomplex secrets writes"

cat "$out/cert-manager.yaml" "$out/cluster-issuers.yaml" "$out/cluster-issuers-secrets.yaml" \
  "$out/$tdc.yaml" "$out/$tdc-secrets.yaml" > "$out/all.yaml"

echo "==> Kubernetes API rules"
# shellcheck source=test/lib/kubeconform-args.sh
source "$root/test/lib/kubeconform-args.sh"
kubeconform_check "$out/all.yaml" "$out/issuers-options.yaml"
yq -o=json -I=0 '.' "$out/all.yaml" > "$out/all.json"
python3 "$root/test/lib/pod_rules.py" "$out/all.json" || fail "a pod template breaks a rule of the Kubernetes API"

echo "==> Pod Security restricted (cert-manager's namespace)"
[[ "$(yq '.applications."cert-manager".namespaceLabels."pod-security.kubernetes.io/enforce"' "$root/apps/values.yaml")" == "restricted" ]] \
  || fail "the namespace cert-manager must enforce Pod Security restricted"
kyverno apply "$root/test/certificates/policies.yaml" --resource "$out/cert-manager.yaml" --remove-color \
  > "$out/kyverno.txt" 2>&1 || { cat "$out/kyverno.txt" >&2; fail "cert-manager's pods break Pod Security restricted"; }
summary="$(grep -E '^pass: [0-9]+, fail: [0-9]+' "$out/kyverno.txt" | tail -1)"
echo "    $summary"
if [[ ! "$summary" =~ fail:\ 0,.*error:\ 0, ]] || [[ "$summary" =~ ^pass:\ 0, ]]; then
  cat "$out/kyverno.txt" >&2
  fail "policy failures or errors"
fi
yq 'select(.kind == "Deployment" and .metadata.name == "cert-manager") | .spec.template.spec.containers[0].securityContext.privileged = true' \
  "$out/cert-manager.yaml" > "$out/bad.yaml"
if kyverno apply "$root/test/certificates/policies.yaml" --resource "$out/bad.yaml" --remove-color \
  > "$out/bad.txt" 2>&1 && grep -qE '^pass: [0-9]+, fail: 0,' "$out/bad.txt"; then
  cat "$out/bad.txt" >&2
  fail "a privileged cert-manager passes the policy"
fi
echo "    a privileged cert-manager is refused"

echo "OK: certificates package rendered and valid"
