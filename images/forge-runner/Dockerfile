# syntax=docker/dockerfile:1
# Tools image of the forge's Actions runner (docs/forge.md#actions-runner): the job steps of the
# `host` label run in it. Built from the repository root:
#   docker buildx build -f images/forge-runner/Dockerfile .
# Every tool is pinned and each download is checked against its SHA-256: a version is updated by
# hand together with its checksum, and with a new VERSION. Renovate updates the base image.
# linux/amd64 only (the nodes' architecture), see docs/forge.md#image-builds.

# Debian's CA certificates, only for the first apt run below: the slim base image has none, and
# apt reaches the Debian mirrors over https (#116). Mounted for that run, never copied into the
# image, which installs the ca-certificates package itself.
FROM gcr.io/distroless/static-debian13:latest@sha256:4c2cd1dee442c9a99924a378c7c126fac8fef14771579ef567c3f2bdd7a5122a AS debian-ca

# Node 26: the semantic-release preset needs it (presets/semantic-release/package.json).
FROM docker.io/library/node:26.15.1-trixie-slim

ARG HELM_VERSION=v4.3.3
ARG HELM_SHA256=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656
ARG GITLEAKS_VERSION=8.30.1
ARG GITLEAKS_SHA256=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
ARG LYCHEE_VERSION=0.24.2
ARG LYCHEE_SHA256=73657a111819a30c47c08352896796f23d64e4eb2b3ed39b6d32149241566fc5
ARG DOCKER_VERSION=29.10.2
ARG DOCKER_SHA256=6813af07af22b513006ef8c5a06ce9de8e19342274fdd300999ebd11ef5501d9
ARG BUILDX_VERSION=v0.39.1
ARG BUILDX_SHA256=903090816da68f8bc1a2ff5346dd163a5adacfce4548d003c75df42cd47a9bf4
ARG YQ_VERSION=v4.55.1
ARG YQ_SHA256=6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
ARG KUBECONFORM_VERSION=v0.8.0
ARG KUBECONFORM_SHA256=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
ARG CRANE_VERSION=v0.22.1
ARG CRANE_SHA256=0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# From the Debian mirrors over https, not the image's http: a network that drops port 80 to the
# mirror's address must not break the build (#116).
RUN --mount=type=bind,from=debian-ca,source=/etc/ssl/certs/ca-certificates.crt,target=/tmp/debian-ca.crt \
  sed -i -E 's#http://(deb|security)\.debian\.org/#https://\1.debian.org/#g' \
    /etc/apt/sources.list.d/debian.sources \
  && ! grep -qE '^URIs: *http://' /etc/apt/sources.list.d/debian.sources \
  && apt-get -o Acquire::https::CAInfo=/tmp/debian-ca.crt update \
  && apt-get -o Acquire::https::CAInfo=/tmp/debian-ca.crt install -y --no-install-recommends \
    bash ca-certificates curl git jq openssh-client python3 shellcheck tar xz-utils \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/tools
RUN fetch() { curl -fsSLo "$2" "$1" && echo "$3  $2" | sha256sum -c -; } \
  && fetch "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" helm.tgz "$HELM_SHA256" \
  && tar -xzf helm.tgz --strip-components=1 -C /usr/local/bin linux-amd64/helm \
  && fetch "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_x64.tar.gz" gitleaks.tgz "$GITLEAKS_SHA256" \
  && tar -xzf gitleaks.tgz -C /usr/local/bin gitleaks \
  && fetch "https://github.com/lycheeverse/lychee/releases/download/lychee-v${LYCHEE_VERSION}/lychee-x86_64-unknown-linux-musl.tar.gz" lychee.tgz "$LYCHEE_SHA256" \
  && tar -xzf lychee.tgz --strip-components=1 -C /usr/local/bin lychee-x86_64-unknown-linux-musl/lychee \
  && fetch "https://download.docker.com/linux/static/stable/x86_64/docker-${DOCKER_VERSION}.tgz" docker.tgz "$DOCKER_SHA256" \
  && tar -xzf docker.tgz --strip-components=1 -C /usr/local/bin docker/docker \
  && mkdir -p /usr/local/lib/docker/cli-plugins \
  && fetch "https://github.com/docker/buildx/releases/download/${BUILDX_VERSION}/buildx-${BUILDX_VERSION}.linux-amd64" /usr/local/lib/docker/cli-plugins/docker-buildx "$BUILDX_SHA256" \
  && chmod 755 /usr/local/lib/docker/cli-plugins/docker-buildx \
  && fetch "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64" /usr/local/bin/yq "$YQ_SHA256" \
  && chmod 755 /usr/local/bin/yq \
  && fetch "https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}/kubeconform-linux-amd64.tar.gz" kubeconform.tgz "$KUBECONFORM_SHA256" \
  && tar -xzf kubeconform.tgz -C /usr/local/bin kubeconform \
  && fetch "https://github.com/google/go-containerregistry/releases/download/${CRANE_VERSION}/go-containerregistry_Linux_x86_64.tar.gz" crane.tgz "$CRANE_SHA256" \
  && tar -xzf crane.tgz -C /usr/local/bin crane \
  && chown root:root /usr/local/bin/* \
  && rm -rf /tmp/tools

# commitlint and semantic-release, at the versions of the factory's presets (their lock files).
COPY presets/commitlint/package.json presets/commitlint/package-lock.json /opt/presets/commitlint/
COPY presets/semantic-release/package.json presets/semantic-release/package-lock.json /opt/presets/semantic-release/
RUN npm ci --prefix /opt/presets/commitlint --ignore-scripts --no-audit --no-fund \
  && npm ci --prefix /opt/presets/semantic-release --ignore-scripts --no-audit --no-fund \
  && ln -s /opt/presets/commitlint/node_modules/.bin/commitlint /usr/local/bin/commitlint \
  && ln -s /opt/presets/semantic-release/node_modules/.bin/semantic-release /usr/local/bin/semantic-release \
  && npm cache clean --force

COPY images/forge-runner/bin/ /usr/local/bin/

# The `node` user of the base image (UID 1000), with HOME on the pod's emptyDir.
USER 1000:1000
ENV HOME=/home/runner
WORKDIR /home/runner
