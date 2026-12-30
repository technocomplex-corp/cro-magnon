{{/* The name of the ServiceAccount, its ClusterRole and its binding. */}}
{{- define "agent-reader.name" -}}agent-reader{{- end }}

{{/* Labels of every resource. */}}
{{- define "agent-reader.labels" -}}
app.kubernetes.io/name: agent-reader
app.kubernetes.io/part-of: technocomplex
{{- end }}
