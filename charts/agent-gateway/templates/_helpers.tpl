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
*/}}
{{- define "agent-gateway.rules" -}}
{{- $backends := include "agent-gateway.backends" . | fromJson }}
{{- $rules := list "false" }}
{{- if not (kindIs "slice" .Values.access) }}
{{- fail "access: a list of rules" }}
{{- end }}
{{- range $i, $rule := .Values.access }}
{{- if not (kindIs "map" $rule) }}
{{- fail (printf "access[%d]: a rule is a map with serviceAccount, backend and tools" $i) }}
{{- end }}
{{- range $key, $_ := $rule }}
{{- if not (has $key (list "serviceAccount" "backend" "tools")) }}
{{- fail (printf "access[%d]: unknown key %s (serviceAccount, backend, tools)" $i $key) }}
{{- end }}
{{- end }}
{{- $namespace := toString (dig "serviceAccount" "namespace" "" $rule) }}
{{- $account := toString (dig "serviceAccount" "name" "" $rule) }}
{{- if not (and (regexMatch (include "agent-gateway.dnsLabel" $) $namespace) (regexMatch "^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$" $account)) }}
{{- fail (printf "access[%d].serviceAccount: the namespace and name of the agent's ServiceAccount" $i) }}
{{- end }}
{{- $backend := toString (get $rule "backend") }}
{{- if not (hasKey $.Values.backends $backend) }}
{{- fail (printf "access[%d].backend: %q is not a backend of `backends`" $i $backend) }}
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
{{- if hasKey $backends $backend }}
{{- $rules = append $rules (printf "jwt.sub == %s && mcp.tool.target == %s && mcp.tool.name in %s" (printf "system:serviceaccount:%s:%s" $namespace $account | toJson) ($backend | toJson) ($tools | toJson)) }}
{{- end }}
{{- end }}
{{- toJson $rules }}
{{- end }}

{{/* The version of the image, checked against minimumVersion. */}}
{{- define "agent-gateway.checkVersion" -}}
{{- $version := .Values.image.tag | toString | splitList "@" | first | trimPrefix "v" }}
{{- if not (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+$" $version) }}
{{- fail (printf "image.tag: a release of agentgateway, vX.Y.Z (with an optional @sha256 digest), not %q" (toString .Values.image.tag)) }}
{{- end }}
{{- if not (semverCompare (printf ">=%s" (toString .Values.minimumVersion)) $version) }}
{{- fail (printf "image.tag: agentgateway %s is below %s, the release that fixed the last known MCP authorization advisories (docs/agent-gateway.md#version)" $version (toString .Values.minimumVersion)) }}
{{- end }}
{{- if not (semverCompare ">=1.4.0" (toString .Values.minimumVersion)) }}
{{- fail "minimumVersion: never below 1.4.0 (GHSA-mvgg-jvj2-4frq)" }}
{{- end }}
{{- end }}
