{{/*
A tier's ConfigMap: the runner's configuration, and the janitor of the warm runners. Its checksum
restarts that tier's pods only. Argument: (dict "root" $ "tier" t).
*/}}
{{- define "forgejo-runner.configMap" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ include "forgejo-runner.configName" . }}
  namespace: {{ .root.Release.Namespace }}
  labels: {{- include "forgejo-runner.labels" .root | nindent 4 }}
data:
  config.yaml: |
    log:
      level: info
      job_level: info
    runner:
      # Written by the init container from the registration secret.
      file: /runner/.runner
      capacity: 1
      timeout: {{ .root.Values.jobTimeout }}
      {{- if eq .tier "warm" }}
      # A stopped warm runner takes no new job and finishes the running one first.
      shutdown_timeout: {{ .root.Values.warm.stopTimeoutSeconds }}s
      {{- end }}
      fetch_interval: 2s
      labels: {{- include "forgejo-runner.tierLabels" . | nindent 8 }}
    cache:
      # No cache server for actions/cache: the warm runners keep their Docker images and cloned
      # actions, and a fresh pod keeps nothing.
      enabled: false
    container:
      # The daemon of the Docker-in-Docker sidecar, also mounted in each job container at
      # /var/run/docker.sock, so that its steps can run `docker build` and `docker run`.
      docker_host: unix:///run/dind/docker.sock
      # A network per job, which its `services:` join.
      network: ""
      # Job containers are not privileged; the daemon itself is.
      privileged: false
      # Workflows may not bind-mount paths of the daemon's container.
      valid_volumes: []
      # An image already in the daemon is used as is: the warm runners keep them.
      force_pull: false
    host:
      # Also where the runner keeps the actions it clones.
      workdir_parent: /home/runner/work
  {{- if eq .tier "warm" }}
  janitor.sh: |
{{ .root.Files.Get "files/janitor.sh" | indent 4 }}
  {{- end }}
{{- end -}}
