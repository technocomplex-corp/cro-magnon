{{- define "forge-config.labels" -}}
app.kubernetes.io/name: forge-config
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{/* The desired state read by scripts/forge_config.py. */}}
{{- define "forge-config.config" -}}
{{- $config := dict
  "organization" .Values.organization
  "owners" .Values.owners
  "requiredApprovals" .Values.requiredApprovals
  "requiredChecks" .Values.requiredChecks
  "emailDomain" .Values.emailDomain
  "accounts" .Values.accounts -}}
{{- toPrettyJson $config -}}
{{- end -}}
