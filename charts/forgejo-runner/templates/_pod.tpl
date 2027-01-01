{{- define "forgejo-runner.containerSecurityContext" -}}
runAsNonRoot: true
runAsUser: 1000
runAsGroup: 1000
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: [ALL]
{{- end -}}

{{/*
The mode in use: `keda` or `cronJob`. `auto` is `keda` once the cluster serves KEDA's API (Argo CD
gives Helm the cluster's API versions), `cronJob` before.
*/}}
{{- define "forgejo-runner.mode" -}}
{{- if eq .Values.mode "auto" -}}
{{- .Capabilities.APIVersions.Has "keda.sh/v1alpha1/ScaledJob" | ternary "keda" "cronJob" -}}
{{- else if has .Values.mode (list "keda" "cronJob") -}}
{{- .Values.mode -}}
{{- else -}}
{{- fail (printf "mode must be auto, keda or cronJob, not %s" .Values.mode) -}}
{{- end -}}
{{- end -}}

{{/*
The tools image: toolsImage.repository, or the forge's registry by default,
<registry.host>/<keda.organization>/forge-runner (lowercase, as the registry names it).
*/}}
{{- define "forgejo-runner.toolsImage" -}}
{{- $repository := .Values.toolsImage.repository -}}
{{- if not $repository -}}
{{- $host := required "registry.host is required: the forge's domain, whose registry serves the tools image (docs/forge.md#the-tools-image)" .Values.registry.host -}}
{{- if not (regexMatch "^[a-z0-9.-]+(:[0-9]+)?$" $host) -}}
{{- fail (printf "registry.host must be a host name, optionally with a port, not %s" $host) -}}
{{- end -}}
{{- $repository = printf "%s/%s/forge-runner" $host (lower .Values.keda.organization) -}}
{{- end -}}
{{- printf "%s:%s" $repository (toString .Values.toolsImage.tag) -}}
{{- end -}}

{{/*
jobTimeout in seconds: a Go duration of hours, minutes and seconds (`3h`, `90m`, `1h30m`).
*/}}
{{- define "forgejo-runner.jobTimeoutSeconds" -}}
{{- $timeout := toString .Values.jobTimeout -}}
{{- $parts := regexFindAll "[0-9]+[hms]" $timeout -1 -}}
{{- if or (not $parts) (ne (join "" $parts) $timeout) -}}
{{- fail (printf "jobTimeout must be hours, minutes and seconds such as 3h or 1h30m, not %s" $timeout) -}}
{{- end -}}
{{- $seconds := 0 -}}
{{- range $parts -}}
{{- $n := int (trimSuffix "h" (trimSuffix "m" (trimSuffix "s" .))) -}}
{{- $seconds = add $seconds (mul $n (ternary 3600 (ternary 60 1 (hasSuffix "m" .)) (hasSuffix "h" .))) -}}
{{- end -}}
{{- $seconds -}}
{{- end -}}

{{- define "forgejo-runner.labels" -}}
app.kubernetes.io/name: forgejo-runner
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
The labels of a tier's pods: `component` tells the warm runners from the fresh pods.
Argument: (dict "root" $ "tier" "warm"|"fresh"|"cron").
*/}}
{{- define "forgejo-runner.podLabels" -}}
{{ include "forgejo-runner.labels" .root }}
app.kubernetes.io/component: {{ ternary "warm-runner" "fresh-runner" (eq .tier "warm") }}
{{- end -}}

{{/*
The runner labels of a tier: the warm runners take `labels`, the fresh pods of keda mode
`freshLabels`, the CronJob both (every job then gets a fresh pod).
*/}}
{{- define "forgejo-runner.tierLabels" -}}
{{- if eq .tier "warm" -}}
{{- toYaml .root.Values.labels -}}
{{- else if eq .tier "fresh" -}}
{{- toYaml .root.Values.freshLabels -}}
{{- else -}}
{{- toYaml (concat .root.Values.labels .root.Values.freshLabels) -}}
{{- end -}}
{{- end -}}

{{/* The name of a tier's ConfigMap: the fresh pods of keda mode have their own. */}}
{{- define "forgejo-runner.configName" -}}
{{- if eq .tier "fresh" }}{{ .root.Release.Name }}-fresh{{ else }}{{ .root.Release.Name }}{{ end -}}
{{- end -}}

{{/*
The Job around a fresh pod (keda mode's ScaledJob, the CronJob). A failed CI job is reported by
Forgejo; the pod is never retried. Argument: (dict "root" $ "tier" "fresh"|"cron").
*/}}
{{- define "forgejo-runner.jobSpec" -}}
backoffLimit: 0
{{- with .root.Values.activeDeadlineSeconds }}
activeDeadlineSeconds: {{ . }}
{{- end }}
ttlSecondsAfterFinished: 3600
template: {{- include "forgejo-runner.podTemplate" . | nindent 2 }}
{{- end -}}

{{/*
A runner's pod, rendered as a pod template at column 0. Argument: (dict "root" $ "tier" t):
  warm   a warm runner of the StatefulSet: `forgejo-runner daemon`, one job after another; the
         Docker daemon's data on the pod's cache volume, a janitor beside it;
  fresh  a fresh pod of keda mode's ScaledJob: one job (`one-job`), then the pod exits with its
         Docker daemon; it registers as the fresh runner (fresh.name, derived secret);
  cron   the CronJob's pod: as `fresh`, as the main runner, for every label.
*/}}
{{- define "forgejo-runner.podTemplate" -}}
{{- $root := .root -}}
{{- $tier := .tier -}}
{{- $values := $root.Values -}}
{{- $warm := eq $tier "warm" -}}
{{- $podLabels := include "forgejo-runner.podLabels" . | fromYaml -}}
metadata:
  labels: {{- toYaml $podLabels | nindent 4 }}
  annotations:
    checksum/config: {{ include "forgejo-runner.configMap" . | sha256sum }}
spec:
  restartPolicy: {{ ternary "Always" "Never" $warm }}
  {{- if $warm }}
  # A stopped warm runner finishes its running job first (runner shutdown_timeout), and its
  # Docker daemon, a native sidecar, stops after it.
  terminationGracePeriodSeconds: {{ add $values.warm.stopTimeoutSeconds 60 }}
  {{- end }}
  automountServiceAccountToken: false
  enableServiceLinks: false
  {{- with $values.registry.pullSecretName }}
  # The forge's registry requires a login (docs/forge.md#the-tools-image).
  imagePullSecrets:
    - name: {{ . }}
  {{- end }}
  # Non-root everywhere but in the Docker daemon, which runs as root and privileged.
  securityContext:
    {{- if not $warm }}
    fsGroup: 1000
    {{- else }}
    # No fsGroup on a warm runner: the kubelet would change the group of every file of its cache
    # volume (the Docker daemon's image layers) at each start. Nothing needs it: the emptyDirs are
    # writable by all, the Secret's files readable by all, and only the daemon (root) writes the
    # cache volume.
    {{- end }}
    seccompProfile:
      type: RuntimeDefault
  initContainers:
    # Copies the runner binary and writes its registration file (no call to Forgejo: Forgejo
    # registered the same secret on its side). Two runners, since Forgejo keeps the labels a runner
    # declares last: the main one (warm runners, CronJob) and, for the fresh pods of keda mode, the
    # fresh one. Each secret is derived from the shared one by a one-way hash, as Forgejo's
    # `register-runner` sidecar derives it (values/forgejo/values.yaml): a job reads its own
    # runner's registration file, but neither the shared secret (mounted here only) nor so the
    # other runner's. Container names are unique across initContainers and containers.
    - name: install-runner
      image: {{ printf "%s:%s" $values.runnerImage.repository $values.runnerImage.tag | quote }}
      command:
        - /bin/sh
        - -ec
        - |
          cp /bin/forgejo-runner /runner/forgejo-runner
          cd /runner
          shared="$(cat /secret/runner-secret)"
          secret="$(printf '{{ ternary "fresh" "main" (eq $tier "fresh") }}:%s' "$shared" | sha1sum | cut -c1-40)"
          forgejo-runner create-runner-file --instance "$FORGEJO_URL" \
            --name "$RUNNER_NAME" --secret "$secret"
      env:
        - name: FORGEJO_URL
          value: {{ $values.forgejo.url | quote }}
        - name: RUNNER_NAME
          value: {{ ternary $values.fresh.name $values.name (eq $tier "fresh") | quote }}
      securityContext: {{- include "forgejo-runner.containerSecurityContext" $root | nindent 8 }}
      resources: {{- toYaml $values.smallResources | nindent 8 }}
      volumeMounts:
        - name: runner
          mountPath: /runner
        - name: secret
          mountPath: /secret
          readOnly: true
    # The jobs' Docker daemon (Docker-in-Docker), a native sidecar: it starts before the runner
    # and stops after it. The only privileged container of the forge, in the only namespace
    # labelled Pod Security `privileged` (docs/forge.md#actions-runner).
    - name: dind
      image: {{ printf "%s:%s" $values.dind.image.repository $values.dind.image.tag | quote }}
      restartPolicy: Always
      command:
        - /bin/sh
        - -ec
        # Only a Unix socket, in the volume shared with the runner, for the runner's group (not in
        # /run/docker, the daemon's own state directory). The daemon's networks take the pod's
        # MTU: the cluster's overlay is often below 1500, and larger packets of the job
        # containers would be dropped.
        - |
          mtu="$(cat /sys/class/net/eth0/mtu)"
          exec dockerd-entrypoint.sh dockerd --host=unix:///run/dind/docker.sock --group=1000 \
            --mtu="$mtu" --default-network-opt="bridge=com.docker.network.driver.mtu=$mtu" "$@"
        - dind
        {{- /* Forgejo's registry through its Service, in clear HTTP inside the cluster: the images
        workflow pushes there, never through the public address (docs/forge.md#the-tools-image).
        Docker 29 allows clear HTTP to the loopback only while no insecure registry is set, so any
        insecure registry (this one or one of dind.extraArgs) comes with that default: a job's test
        still pushes to a registry on 127.0.0.1. */}}
        {{- $forge := urlParse $values.forgejo.url }}
        {{- $insecure := eq $forge.scheme "http" }}
        {{- range $values.dind.extraArgs }}
        {{- if hasPrefix "--insecure-registry" (toString .) }}{{ $insecure = true }}{{ end }}
        {{- end }}
        {{- if eq $forge.scheme "http" }}
        - {{ printf "--insecure-registry=%s" $forge.host | quote }}
        {{- end }}
        {{- if $insecure }}
        - "--insecure-registry=127.0.0.0/8"
        - "--insecure-registry=::1/128"
        {{- end }}
        {{- range $values.dind.extraArgs }}
        - {{ . | quote }}
        {{- end }}
      env:
        # No TCP listener, so no TLS certificates to generate.
        - name: DOCKER_TLS_CERTDIR
          value: ""
      securityContext:
        privileged: true
        # Implied by `privileged`; said so that the policy tests name what they allow.
        allowPrivilegeEscalation: true
        runAsUser: 0
        runAsGroup: 0
        runAsNonRoot: false
      resources: {{- toYaml $values.dind.resources | nindent 8 }}
      volumeMounts:
        - name: docker-socket
          mountPath: /run/dind
        - name: docker-data
          mountPath: /var/lib/docker
        # The runner's HOME and /tmp at the same paths, so that a `host` job's
        # `docker run -v "$PWD:/w"` mounts its work directory.
        - name: home
          mountPath: /home/runner
        - name: tmp
          mountPath: /tmp
  containers:
    - name: runner
      {{- if eq $tier "fresh" }}
      # A fresh pod takes `fresh` jobs only, whose steps all run in job containers: its runner
      # needs a shell and the Docker client, not the tools image. The Docker image does, so that a
      # fresh pod starts on a forge whose registry has no tools image yet, and publishes it
      # (docs/forge.md#the-tools-image).
      image: {{ printf "%s:%s" $values.dind.image.repository $values.dind.image.tag | quote }}
      {{- else }}
      image: {{ include "forgejo-runner.toolsImage" $root | quote }}
      {{- end }}
      {{- if $warm }}
      # Waits for the daemon (two minutes at most); removes what a job of a previous runner
      # process may have left running (none of it can belong to a job any more); then takes one
      # job after another. A daemon that never answers fails the container, which restarts.
      command:
        - /bin/bash
        - -ec
        - |
          for _ in $(seq 120); do docker version > /dev/null 2>&1 && break; sleep 1; done
          docker ps -aq | xargs -r docker rm -f > /dev/null
          docker network prune -f > /dev/null
          docker volume prune -af > /dev/null
          exec /runner/forgejo-runner daemon --config /etc/forgejo-runner/config.yaml
      {{- else }}
      # Waits for the daemon (two minutes at most), then takes one job. A daemon that never
      # answers fails the pod (the runner cannot start), and a new pod takes its place (KEDA at
      # its next poll, the CronJob a minute later), rather than a pod stuck waiting.
      command:
        - /bin/sh
        - -ec
        - |
          for _ in $(seq 120); do docker version > /dev/null 2>&1 && break; sleep 1; done
          exec /runner/forgejo-runner one-job --wait --config /etc/forgejo-runner/config.yaml
      {{- end }}
      env:
        - name: HOME
          value: /home/runner
        - name: DOCKER_HOST
          value: unix:///run/dind/docker.sock
        - name: BUILDKIT_HOST
          value: {{ $values.buildkit.address | quote }}
        - name: BUILDKIT_TLS_DIR
          value: /etc/buildkit-client
        {{- with $values.extraEnv }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      securityContext: {{- include "forgejo-runner.containerSecurityContext" $root | nindent 8 }}
      resources: {{- toYaml $values.resources | nindent 8 }}
      volumeMounts:
        - name: runner
          mountPath: /runner
        - name: docker-socket
          mountPath: /run/dind
        - name: config
          mountPath: /etc/forgejo-runner
          readOnly: true
        - name: buildkit-client
          mountPath: /etc/buildkit-client
          readOnly: true
        - name: home
          mountPath: /home/runner
        - name: tmp
          mountPath: /tmp
    {{- if $warm }}
    # Bounds what the warm runner keeps between jobs (files/janitor.sh): what jobs left behind,
    # and the daemon's data once above warm.cache.pruneAboveGB. The Docker client of the dind
    # image, as the runner's group, through the daemon's socket.
    - name: janitor
      image: {{ printf "%s:%s" $values.dind.image.repository $values.dind.image.tag | quote }}
      command: [/bin/sh, /etc/forgejo-runner/janitor.sh]
      env:
        - name: DOCKER_HOST
          value: unix:///run/dind/docker.sock
        # The Docker client's configuration directory: none, nothing is written.
        - name: DOCKER_CONFIG
          value: /run/janitor-docker
        - name: MAX_AGE_SECONDS
          value: {{ $values.warm.stopTimeoutSeconds | quote }}
        - name: PRUNE_ABOVE_GB
          value: {{ $values.warm.cache.pruneAboveGB | quote }}
        - name: INTERVAL_SECONDS
          value: {{ mul $values.warm.cache.janitorIntervalMinutes 60 | quote }}
        - name: SCRATCH
          value: /scratch/tmp
      securityContext: {{- include "forgejo-runner.containerSecurityContext" $root | nindent 8 }}
      resources: {{- toYaml $values.smallResources | nindent 8 }}
      volumeMounts:
        - name: docker-socket
          mountPath: /run/dind
        - name: config
          mountPath: /etc/forgejo-runner
          readOnly: true
        - name: tmp
          mountPath: /scratch/tmp
    {{- end }}
  volumes:
    - name: runner
      emptyDir:
        sizeLimit: 256Mi
    - name: secret
      secret:
        secretName: {{ $values.secretName }}
        items:
          - key: runner-secret
            path: runner-secret
    - name: config
      configMap:
        name: {{ include "forgejo-runner.configName" . }}
    - name: buildkit-client
      secret:
        secretName: {{ $values.buildkit.tlsSecret }}
        # Optional: jobs build images with the pod's Docker daemon by default.
        optional: true
    - name: docker-socket
      emptyDir:
        sizeLimit: 1Mi
    {{- if not $warm }}
    - name: docker-data
      emptyDir:
        sizeLimit: {{ $values.dind.storageSizeLimit }}
    {{- end }}
    - name: home
      emptyDir:
        sizeLimit: {{ $values.workSizeLimit }}
    - name: tmp
      emptyDir:
        sizeLimit: {{ $values.workSizeLimit }}
  {{- with $values.nodeSelector }}
  nodeSelector: {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with $values.tolerations }}
  tolerations: {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with $values.affinity }}
  affinity: {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end -}}
