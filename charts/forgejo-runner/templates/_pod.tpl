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
The mode in use: `keda` or `cronJob`. `auto` is `keda` once the cluster serves KEDA's ScaledJob
(Argo CD gives Helm the cluster's API versions), `cronJob` before.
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

{{- define "forgejo-runner.labels" -}}
app.kubernetes.io/name: forgejo-runner
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
The Job around the pod, the same in both modes. A failed CI job is reported by Forgejo; the pod is
never retried.
*/}}
{{- define "forgejo-runner.jobSpec" -}}
backoffLimit: 0
{{- with .Values.activeDeadlineSeconds }}
activeDeadlineSeconds: {{ . }}
{{- end }}
ttlSecondsAfterFinished: 3600
template: {{- include "forgejo-runner.podTemplate" . | nindent 2 }}
{{- end -}}

{{/*
The runner's pod, the same in both modes (values `mode`): one job, then the pod exits with its
Docker daemon. Rendered as the `template` of a Job, at column 0.
*/}}
{{- define "forgejo-runner.podTemplate" -}}
{{- $labels := include "forgejo-runner.labels" . | fromYaml -}}
metadata:
  labels: {{- toYaml $labels | nindent 4 }}
  annotations:
    checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  enableServiceLinks: false
  # Non-root everywhere but in the Docker daemon, which runs as root and privileged.
  securityContext:
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  initContainers:
    # Copies the runner binary and writes its registration file from the shared secret
    # (no call to Forgejo: Forgejo registered the same secret on its side). Container names
    # are unique across initContainers and containers.
    - name: install-runner
      image: {{ printf "%s:%s" .Values.runnerImage.repository .Values.runnerImage.tag | quote }}
      command:
        - /bin/sh
        - -ec
        - |
          cp /bin/forgejo-runner /runner/forgejo-runner
          cd /runner
          forgejo-runner create-runner-file --instance "$FORGEJO_URL" \
            --name "$RUNNER_NAME" --secret "$(cat /secret/runner-secret)"
      env:
        - name: FORGEJO_URL
          value: {{ .Values.forgejo.url | quote }}
        - name: RUNNER_NAME
          value: {{ .Values.name | quote }}
      securityContext: {{- include "forgejo-runner.containerSecurityContext" . | nindent 8 }}
      volumeMounts:
        - name: runner
          mountPath: /runner
        - name: secret
          mountPath: /secret
          readOnly: true
    # The jobs' Docker daemon (Docker-in-Docker), a native sidecar: it starts before the
    # runner and stops when the runner exits, so each job gets a new, empty daemon. The
    # only privileged container of the forge, in the only namespace labelled Pod Security
    # `privileged` (docs/forge.md#actions-runner).
    - name: dind
      image: {{ printf "%s:%s" .Values.dind.image.repository .Values.dind.image.tag | quote }}
      restartPolicy: Always
      command:
        - /bin/sh
        - -ec
        # Only a Unix socket, in the volume shared with the runner, for the runner's group
        # (not in /run/docker, the daemon's own state directory). The daemon's networks
        # take the pod's MTU: the cluster's overlay is often below 1500, and larger
        # packets of the job containers would be dropped.
        - |
          mtu="$(cat /sys/class/net/eth0/mtu)"
          exec dockerd-entrypoint.sh dockerd --host=unix:///run/dind/docker.sock --group=1000 \
            --mtu="$mtu" --default-network-opt="bridge=com.docker.network.driver.mtu=$mtu" "$@"
        - dind
        {{- range .Values.dind.extraArgs }}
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
      resources: {{- toYaml .Values.dind.resources | nindent 8 }}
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
      image: {{ printf "%s:%s" .Values.toolsImage.repository .Values.toolsImage.tag | quote }}
      # Waits for the daemon (two minutes at most), then takes one job. A daemon that never
      # answers fails the pod (the runner cannot start), and a new pod takes its place (KEDA at
      # its next poll, the CronJob a minute later), rather than a pod stuck waiting.
      command:
        - /bin/bash
        - -ec
        - |
          for _ in $(seq 120); do docker version > /dev/null 2>&1 && break; sleep 1; done
          exec /runner/forgejo-runner one-job --wait --config /etc/forgejo-runner/config.yaml
      env:
        - name: HOME
          value: /home/runner
        - name: DOCKER_HOST
          value: unix:///run/dind/docker.sock
        - name: BUILDKIT_HOST
          value: {{ .Values.buildkit.address | quote }}
        - name: BUILDKIT_TLS_DIR
          value: /etc/buildkit-client
        {{- with .Values.extraEnv }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      securityContext: {{- include "forgejo-runner.containerSecurityContext" . | nindent 8 }}
      resources: {{- toYaml .Values.resources | nindent 8 }}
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
  volumes:
    - name: runner
      emptyDir:
        sizeLimit: 256Mi
    - name: secret
      secret:
        secretName: {{ .Values.secretName }}
        items:
          - key: runner-secret
            path: runner-secret
    - name: config
      configMap:
        name: {{ .Release.Name }}
    - name: buildkit-client
      secret:
        secretName: {{ .Values.buildkit.tlsSecret }}
        # Optional: jobs build images with the pod's Docker daemon by default.
        optional: true
    - name: docker-socket
      emptyDir:
        sizeLimit: 1Mi
    - name: docker-data
      emptyDir:
        sizeLimit: {{ .Values.dind.storageSizeLimit }}
    - name: home
      emptyDir:
        sizeLimit: {{ .Values.workSizeLimit }}
    - name: tmp
      emptyDir:
        sizeLimit: {{ .Values.workSizeLimit }}
  {{- with .Values.nodeSelector }}
  nodeSelector: {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.tolerations }}
  tolerations: {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.affinity }}
  affinity: {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end -}}
