{{- define "forge-mcp.labels" -}}
app.kubernetes.io/name: forge-mcp
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "forge-mcp.selectorLabels" -}}
app.kubernetes.io/name: forge-mcp
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- /* The Host names the server answers to: the Service's, with and without its port. */ -}}
{{- define "forge-mcp.allowedHosts" -}}
{{- $hosts := list }}
{{- $svc := .Release.Name }}
{{- range $name := list $svc (printf "%s.%s" $svc $.Release.Namespace) (printf "%s.%s.svc" $svc $.Release.Namespace) (printf "%s.%s.svc.%s" $svc $.Release.Namespace $.Values.clusterDomain) }}
{{- $hosts = append $hosts $name }}
{{- $hosts = append $hosts (printf "%s:%v" $name $.Values.port) }}
{{- end }}
{{- range .Values.extraAllowedHosts }}
{{- if not (regexMatch "^[A-Za-z0-9.-]+(:[0-9]+)?$" (toString .)) }}
{{- fail (printf "extraAllowedHosts: %v is not a host name, with an optional port" .) }}
{{- end }}
{{- $hosts = append $hosts (toString .) }}
{{- end }}
{{- join "," $hosts }}
{{- end -}}
