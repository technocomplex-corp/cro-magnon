{{- define "dev.labels" -}}
{{ include "dev.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- /* Also the labels of the home's claim: K8up's Schedule selects the pod and the claim by them. */ -}}
{{- define "dev.selectorLabels" -}}
app.kubernetes.io/name: dev
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- /*
An image of `images`: (list $ "runtime"). Its repository and tag are required (the instance's
registry); a digest pins it by content too. The console falls back to the runtime's image.
*/ -}}
{{- define "dev.image" -}}
{{- $root := index . 0 }}
{{- $part := index . 1 }}
{{- $image := get $root.Values.images $part }}
{{- if and (eq $part "console") (not $image.repository) }}
{{- $part = "runtime" }}
{{- $image = $root.Values.images.runtime }}
{{- end }}
{{- $repository := required (printf "images.%s.repository is required: the image in the instance's registry (docs/dev.md#images)" $part) $image.repository }}
{{- $tag := required (printf "images.%s.tag is required: a pinned version, never latest (docs/dev.md#images)" $part) (toString $image.tag) }}
{{- if eq $tag "latest" }}
{{- fail (printf "images.%s.tag: latest is not a pinned version" $part) }}
{{- end }}
{{- if $image.digest }}
{{- printf "%s:%s@%s" $repository $tag $image.digest }}
{{- else }}
{{- printf "%s:%s" $repository $tag }}
{{- end }}
{{- end -}}

{{- /* The port the native clients dial, appended to a pairing address without one. */ -}}
{{- /* A NodePort is reached on its node port, from outside the cluster. */ -}}
{{- define "dev.pairingPort" -}}
{{- $s := .Values.pairingService }}
{{- if and $s.enabled (eq $s.type "NodePort") }}
{{- required "pairingService.nodePort is required with the type NodePort: the port the native clients dial" $s.nodePort }}
{{- else if $s.enabled }}
{{- $s.port }}
{{- else }}
{{- .Values.runtime.port }}
{{- end }}
{{- end -}}

{{- /*
The address the native clients dial, computed once for the runtime and the console (the console
passes it as is to `orca-ide pair --address`, which otherwise writes the runtime's own port into
the link): the pairing port is added only to an address without one that is not a URL, and an IPv6
address gets its brackets. A URL is kept as is: it carries its own port. The image's entrypoint,
for the image run on its own, adds ORCA_HOST_PORT to a host without a port and leaves an address
with one as is, so the port is never added twice.
*/ -}}
{{- define "dev.pairingAddress" -}}
{{- $address := required "runtime.pairingAddress is required: the address the native clients dial (docs/dev.md#access)" (.Values.runtime.pairingAddress | default "" | toString | trim) }}
{{- $given := $address }}
{{- $invalid := printf "runtime.pairingAddress '%s': a host name or address, optionally with :port, or a URL (docs/dev.md#access)" $given }}
{{- $host := "[A-Za-z0-9._-]+|\\[[0-9A-Fa-f:.]+\\]" }}
{{- if regexMatch "^[A-Za-z][A-Za-z0-9+.-]*://" $address }}
{{- $address }}
{{- else }}
{{- $port := "" }}
{{- if regexMatch (printf "^(%s):[0-9]+$" $host) $address }}
{{- $port = regexFind "[0-9]+$" $address }}
{{- $address = regexReplaceAll ":[0-9]+$" $address "" }}
{{- else if and (regexMatch "^[0-9A-Fa-f:.]+$" $address) (gt (len (splitList ":" $address)) 2) }}
{{- $address = printf "[%s]" $address }}
{{- else if not (regexMatch (printf "^(%s)$" $host) $address) }}
{{- fail $invalid }}
{{- end }}
{{- if has $address (list "0.0.0.0" "[::]") }}
{{- fail (printf "runtime.pairingAddress '%s' cannot be advertised: the address the native clients dial (docs/dev.md#access)" $given) }}
{{- end }}
{{- $port = $port | default (include "dev.pairingPort" .) }}
{{- if or (lt (atoi $port) 1) (gt (atoi $port) 65535) }}
{{- fail $invalid }}
{{- end }}
{{- printf "%s:%s" $address $port }}
{{- end }}
{{- end -}}

{{- /*
Where the runtime and the console mount the forge's Secret (key `token`): read-only, in memory,
out of the environment of Orca's terminals and agents.
*/ -}}
{{- define "dev.forgeTokenMount" -}}
/run/secrets/orca-forge
{{- end -}}

{{- /* The forge's Secret, mounted by the runtime and the console (with forge.enabled). */ -}}
{{- define "dev.forgeTokenVolumeMount" -}}
{{- if .Values.forge.enabled }}
- name: forge-token
  mountPath: {{ include "dev.forgeTokenMount" . }}
  readOnly: true
{{- end }}
{{- end -}}

{{- /* The environment the runtime and the console share. */ -}}
{{- define "dev.commonEnv" -}}
- name: HOME
  value: {{ .Values.home.path | quote }}
- name: ORCA_PORT
  value: {{ .Values.runtime.port | quote }}
- name: ORCA_HOST_PORT
  value: {{ include "dev.pairingPort" . | quote }}
- name: ORCA_PAIRING_ADDRESS
  value: {{ include "dev.pairingAddress" . | quote }}
{{- if .Values.forge.enabled }}
{{- $url := trimSuffix "/" (required "forge.url is required with forge.enabled" .Values.forge.url) }}
# Orca's forge integration (Gitea and Forgejo), through the forge's Service: the server reads both
# from its own environment, and removes the token from its terminals' and agents'.
- name: ORCA_GITEA_API_BASE_URL
  value: {{ printf "%s/api/v1" $url | quote }}
- name: ORCA_GITEA_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ .Values.forge.tokenSecret }}
      key: token
# git: Dev's token for the forge's Service, read at each use from the Secret's read-only volume
# (dev.forgeTokenMount) by the image's helper: Orca Server removes ORCA_GITEA_TOKEN from its
# terminals and agents, where git runs. The empty helper first drops any other helper for that
# address, such as a store a login configured. With the forge's external address, its remotes are
# rewritten to the Service.
- name: GIT_CONFIG_COUNT
  value: {{ ternary "4" "3" (not (empty .Values.forge.externalURL)) | quote }}
- name: GIT_CONFIG_KEY_0
  value: {{ printf "credential.%s/.username" $url | quote }}
- name: GIT_CONFIG_VALUE_0
  value: {{ .Values.forge.username | quote }}
- name: GIT_CONFIG_KEY_1
  value: {{ printf "credential.%s/.helper" $url | quote }}
- name: GIT_CONFIG_VALUE_1
  value: ""
- name: GIT_CONFIG_KEY_2
  value: {{ printf "credential.%s/.helper" $url | quote }}
- name: GIT_CONFIG_VALUE_2
  value: {{ printf "/usr/local/bin/orca-forge-file-credential %s/token" (include "dev.forgeTokenMount" .) | quote }}
{{- with .Values.forge.externalURL }}
- name: GIT_CONFIG_KEY_3
  value: {{ printf "url.%s/.insteadOf" $url | quote }}
- name: GIT_CONFIG_VALUE_3
  value: {{ printf "%s/" (trimSuffix "/" .) | quote }}
{{- end }}
{{- end }}
{{- with .Values.extraEnv }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{- /* Pod Security `restricted`, for every container. */ -}}
{{- define "dev.containerSecurityContext" -}}
allowPrivilegeEscalation: false
capabilities:
  drop: [ALL]
runAsNonRoot: true
{{- end -}}

{{/*
The agents' own automatic updates, off (docs/orca-server-image.md#versions-and-updates): each agent
stays at the version installed from the console until the user updates it there. For the runtime,
whose agents inherit it, and the console, which installs them and shows it. Not DISABLE_UPDATES: it
would also block `claude install`, which Claude Code's installer runs.
*/}}
{{- define "dev.agentsEnv" -}}
- name: DISABLE_AUTOUPDATER
  value: "1"
- name: OPENCODE_DISABLE_AUTOUPDATE
  value: "1"
{{- end }}

{{- /*
Values of the AppImage image's chart, gone with the Orca Server image (docs/dev.md#migration-to-the-orca-server-image):
refused rather than silently ignored, so that the instance's values drop them with the runtime's
Ingress, its DNS record and its Access application.
*/ -}}
{{- define "dev.removedValues" -}}
{{- if (.Values.ingress.hosts | default dict).runtime }}
{{- fail "ingress.hosts.runtime: the runtime has no Ingress any more (Orca Server has no browser client); remove it, with its DNS record and Access application (docs/dev.md#migration-to-the-orca-server-image)" }}
{{- end }}
{{- if .Values.runtime.publicAddress }}
{{- fail "runtime.publicAddress: there is no browser client any more (Orca Server has none); remove it (docs/dev.md#migration-to-the-orca-server-image)" }}
{{- end }}
{{- if hasKey .Values "shmSize" }}
{{- fail "shmSize: Orca Server runs no Chromium; remove it (docs/dev.md#migration-to-the-orca-server-image)" }}
{{- end }}
{{- end -}}
