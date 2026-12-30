{{/* The name of every resource of the gateway. */}}
{{- define "agent-gateway.name" -}}agent-gateway{{- end }}

{{/* Labels of every resource. */}}
{{- define "agent-gateway.labels" -}}
{{ include "agent-gateway.selectorLabels" . }}
app.kubernetes.io/part-of: technocomplex
app.kubernetes.io/version: {{ .Values.image.tag | toString | splitList "@" | first | quote }}
{{- end }}

{{- define "agent-gateway.selectorLabels" -}}
app.kubernetes.io/name: agent-gateway
{{- end }}

{{/* A DNS-1123 label, as Kubernetes names namespaces and ServiceAccounts. */}}
{{- define "agent-gateway.dnsLabel" -}}^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?${{- end }}

{{/*
The enabled backends, validated: a name that is a short DNS label (it prefixes the backend's tools)
and a plain http(s) URL. As a dict of name to URL, in a JSON string.
*/}}
{{- define "agent-gateway.backends" -}}
{{- $backends := dict }}
{{- range $name, $backend := .Values.backends }}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$" $name) }}
{{- fail (printf "backends.%s: a backend name is a DNS label of at most 32 characters (a-z, 0-9, -)" $name) }}
{{- end }}
{{- if not (kindIs "map" $backend) }}
{{- fail (printf "backends.%s: a backend is a map with a url" $name) }}
{{- end }}
{{- if ne (toString (dig "enabled" true $backend)) "false" }}
{{- $url := toString (dig "url" "" $backend) }}
{{- if not (regexMatch "^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$" $url) }}
{{- fail (printf "backends.%s.url: an http or https URL of the MCP server (streamable HTTP), for example http://example.namespace.svc:8080/mcp, not %q" $name $url) }}
{{- end }}
{{- $_ := set $backends $name $url }}
{{- end }}
{{- end }}
{{- toJson $backends }}
{{- end }}

{{/*
The access rules as agentgateway's CEL expressions, one per rule, validated so that no value can
change an expression's meaning. The first one, `false`, never allows anything: it makes the rule
set an allowlist even with no rule, since agentgateway allows everything when the set is empty.
`access` null (reset by values/agent-gateway/access.yaml, with no instance access.yaml) is no rule.
A rule is active only while its backend is enabled at the URL the rule names: a backend renamed,
removed, turned off or moved elsewhere in the unprotected values leaves the rule inactive (denied),
never pointing at another server, and never breaks the render.
*/}}
{{- define "agent-gateway.rules" -}}
{{- $backends := include "agent-gateway.backends" . | fromJson }}
{{- $rules := list "false" }}
{{- $access := .Values.access | default list }}
{{- if not (kindIs "slice" $access) }}
{{- fail "access: a list of rules" }}
{{- end }}
{{- range $i, $rule := $access }}
{{- if not (kindIs "map" $rule) }}
{{- fail (printf "access[%d]: a rule is a map with serviceAccount, backend, url and tools" $i) }}
{{- end }}
{{- range $key, $_ := $rule }}
{{- if not (has $key (list "serviceAccount" "backend" "url" "tools")) }}
{{- fail (printf "access[%d]: unknown key %s (serviceAccount, backend, url, tools)" $i $key) }}
{{- end }}
{{- end }}
{{- $namespace := toString (dig "serviceAccount" "namespace" "" $rule) }}
{{- $account := toString (dig "serviceAccount" "name" "" $rule) }}
{{- if not (and (regexMatch (include "agent-gateway.dnsLabel" $) $namespace) (regexMatch "^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$" $account)) }}
{{- fail (printf "access[%d].serviceAccount: the namespace and name of the agent's ServiceAccount" $i) }}
{{- end }}
{{- $backend := toString (get $rule "backend") }}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$" $backend) }}
{{- fail (printf "access[%d].backend: %q is not a backend name" $i $backend) }}
{{- end }}
{{- $url := get $rule "url" | default "" | toString }}
{{- if not (regexMatch "^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$" $url) }}
{{- fail (printf "access[%d].url: the URL of the backend the rule approves (as in backends.%s.url)" $i $backend) }}
{{- end }}
{{- $tools := get $rule "tools" }}
{{- if not (and (kindIs "slice" $tools) $tools) }}
{{- fail (printf "access[%d].tools: a non-empty list of the backend's tool names" $i) }}
{{- end }}
{{- range $tools }}
{{- if not (regexMatch "^[A-Za-z0-9_.-]{1,128}$" (toString .)) }}
{{- fail (printf "access[%d].tools: %q is not a tool name (A-Z, a-z, 0-9, _, ., -)" $i (toString .)) }}
{{- end }}
{{- end }}
{{- if eq (get $backends $backend | default "") $url }}
{{- $rules = append $rules (printf "jwt.sub == %s && mcp.tool.target == %s && mcp.tool.name in %s" (printf "system:serviceaccount:%s:%s" $namespace $account | toJson) ($backend | toJson) ($tools | toJson)) }}
{{- end }}
{{- end }}
{{- toJson $rules }}
{{- end }}

{{/*
The images: their repositories are fixed here, not by the values, which the instance's unprotected
values.yaml could change (the fetcher writes the keys the gateway trusts). Only the tags come from
the values, where Renovate updates them; agentgateway's is checked against the minimum version, the
release that fixed the last known MCP authorization advisories (never below 1.4.0,
GHSA-mvgg-jvj2-4frq; docs/agent-gateway.md#version).
*/}}
{{- define "agent-gateway.minimumVersion" -}}1.8.0{{- end }}

{{- define "agent-gateway.image" -}}
{{- if ne (toString .Values.image.repository) "ghcr.io/agentgateway/agentgateway" }}
{{- fail "image.repository: agentgateway's official image only, ghcr.io/agentgateway/agentgateway" }}
{{- end }}
{{- $version := .Values.image.tag | toString | splitList "@" | first | trimPrefix "v" }}
{{- if not (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+$" $version) }}
{{- fail (printf "image.tag: a release of agentgateway, vX.Y.Z (with an optional @sha256 digest), not %q" (toString .Values.image.tag)) }}
{{- end }}
{{- if not (semverCompare (printf ">=%s" (include "agent-gateway.minimumVersion" .)) $version) }}
{{- fail (printf "image.tag: agentgateway %s is below %s, the release that fixed the last known MCP authorization advisories (docs/agent-gateway.md#version)" $version (include "agent-gateway.minimumVersion" .)) }}
{{- end }}
{{- printf "%s:%s" .Values.image.repository (toString .Values.image.tag) }}
{{- end }}

{{- define "agent-gateway.fetcherImage" -}}
{{- if ne (toString .Values.jwksFetcher.image.repository) "docker.io/library/python" }}
{{- fail "jwksFetcher.image.repository: the official Python image only, docker.io/library/python" }}
{{- end }}
{{- if not (regexMatch "^[0-9][A-Za-z0-9.-]*(@sha256:[a-f0-9]{64})?$" (toString .Values.jwksFetcher.image.tag)) }}
{{- fail "jwksFetcher.image.tag: a tag of the Python image, such as 3.13.18-alpine3.25" }}
{{- end }}
{{- printf "%s:%s" .Values.jwksFetcher.image.repository (toString .Values.jwksFetcher.image.tag) }}
{{- end }}
