{{- define "forge-backup.labels" -}}
app.kubernetes.io/name: forge-backup
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "forge-backup.image" -}}
{{ printf "%s:%s" .repository .tag | quote }}
{{- end -}}

{{/* Pod security context: Pod Security `restricted`, UID 1000 like Forgejo. */}}
{{- define "forge-backup.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: 1000
runAsGroup: 1000
fsGroup: 1000
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{- define "forge-backup.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: [ALL]
{{- end -}}

{{/* Environment of Forgejo's commands, as in the chart of the forgejo Application. */}}
{{- define "forge-backup.forgejoEnv" -}}
- name: GITEA_APP_INI
  value: /data/gitea/conf/app.ini
- name: GITEA_CUSTOM
  value: /data/gitea
- name: GITEA_WORK_DIR
  value: /data
- name: GITEA_TEMP
  value: /tmp/gitea
- name: HOME
  value: /tmp
{{- end -}}

{{/* Environment of restic. */}}
{{- define "forge-backup.resticEnv" -}}
- name: AWS_DEFAULT_REGION
  value: {{ .Values.s3Region | quote }}
- name: RESTIC_CACHE_DIR
  value: /work/restic-cache
- name: HOME
  value: /work
{{- end -}}

{{/* Fetches a snapshot of the dump (SNAPSHOT, default latest) into /work/forgejo-dump.tar. */}}
{{- define "forge-backup.fetchContainer" -}}
- name: fetch
  image: {{ include "forge-backup.image" .Values.images.restic }}
  command: [/bin/sh, /scripts/fetch.sh]
  env:
    {{- include "forge-backup.resticEnv" . | nindent 4 }}
  envFrom:
    - secretRef:
        name: {{ .Values.secretName }}
  securityContext: {{- include "forge-backup.containerSecurityContext" . | nindent 4 }}
  resources: {{- toYaml .Values.resources | nindent 4 }}
  volumeMounts:
    - name: scripts
      mountPath: /scripts
      readOnly: true
    - name: work
      mountPath: /work
{{- end -}}

{{/* A label selector ("k=v,k=v") from a map of labels. */}}
{{- define "forge-backup.selector" -}}
{{- $pairs := list -}}
{{- range $key, $value := . -}}
{{- $pairs = append $pairs (printf "%s=%s" $key $value) -}}
{{- end -}}
{{- join "," $pairs -}}
{{- end -}}
