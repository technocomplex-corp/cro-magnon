# Toolbox image of the technocomplex command: every tool the command runs, at pinned versions.
# Built locally by technocomplex (never pushed to a registry); the tag is a hash of this
# directory, so any change here triggers a rebuild.
#
# Versions are tracked by Renovate: base images by digest, ARGs through their `# renovate:`
# annotation. kubectl, helm and yq serve install, doctor and shell; the Infisical CLI,
# openssl and python3 (of the base image) serve forge-secrets, forge-accounts and secrets; git fetches ai-factory at
# the version the instance pins; sops and age decrypt the bootstrap secrets of an instance that
# still keeps them in SOPS, until SOPS is retired (step 5 of the migration to the three layers,
# docs/product-spec.md).
#
# Every downloaded binary is checked against the checksum file of its release; age is built
# from source with `go install`, which checks its modules against the Go checksum database.

FROM golang:1.27-trixie@sha256:0927a69e8e51ee2a7c8a9eebd81faf0dc9b363f3192a7e84f8c9b41635565f3c AS age

# renovate: datasource=go depName=filippo.io/age
ARG AGE_VERSION=v1.4.0

RUN CGO_ENABLED=0 GOBIN=/out go install -trimpath \
      -ldflags "-X main.Version=${AGE_VERSION}" \
      "filippo.io/age/cmd/age@${AGE_VERSION}" \
      "filippo.io/age/cmd/age-keygen@${AGE_VERSION}"

FROM python:3.14-slim-trixie@sha256:03d49e06b761277805c529646a538515c22d7b1e2240fc62b704b0e027a2ae2e

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

# Set by BuildKit (amd64 or arm64); the legacy builder leaves it empty, see the fallback below.
ARG TARGETARCH
# Close to the Kubernetes version of the clusters it manages: kubectl supports one minor of skew
# either way.
# renovate: datasource=github-releases depName=kubernetes/kubernetes
ARG KUBECTL_VERSION=v1.37.4
# renovate: datasource=github-releases depName=helm/helm
ARG HELM_VERSION=v4.3.3
# renovate: datasource=github-releases depName=getsops/sops
ARG SOPS_VERSION=v3.13.3
# renovate: datasource=github-releases depName=mikefarah/yq
ARG YQ_VERSION=v4.55.1
# renovate: datasource=github-releases depName=Infisical/cli
ARG INFISICAL_VERSION=v0.45.14

# Packages of the pinned Debian base image; the image digest fixes their versions. From the
# Debian mirrors over https, not the image's http: a network that drops port 80 to the mirror's
# address must not break the build (#116); the base image has ca-certificates.
# hadolint ignore=DL3008
RUN sed -i -E 's#http://(deb|security)\.debian\.org/#https://\1.debian.org/#g' \
      /etc/apt/sources.list.d/debian.sources \
 && ! grep -qE '^URIs: *http://' /etc/apt/sources.list.d/debian.sources \
 && apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git openssl \
 && rm -rf /var/lib/apt/lists/*

# The downloads happen in a temporary directory removed in the same layer.
# hadolint ignore=DL3003
RUN TARGETARCH="${TARGETARCH:-$(dpkg --print-architecture)}" \
 && tmp="$(mktemp -d)" && cd "${tmp}" \
 && fetch() { curl -sSfL --retry 3 -o "$@"; } \
 \
 && base="https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}" \
 && fetch kubectl "${base}/kubectl" \
 && fetch kubectl.sha256 "${base}/kubectl.sha256" \
 && echo "$(cat kubectl.sha256)  kubectl" | sha256sum -c - \
 && install -m 0755 kubectl /usr/local/bin/kubectl \
 \
 && file="helm-${HELM_VERSION}-linux-${TARGETARCH}.tar.gz" \
 && fetch "${file}" "https://get.helm.sh/${file}" \
 && fetch "${file}.sha256sum" "https://get.helm.sh/${file}.sha256sum" \
 && sha256sum -c "${file}.sha256sum" \
 && tar -xzf "${file}" "linux-${TARGETARCH}/helm" \
 && install -m 0755 "linux-${TARGETARCH}/helm" /usr/local/bin/helm \
 \
 && base="https://github.com/getsops/sops/releases/download/${SOPS_VERSION}" \
 && file="sops-${SOPS_VERSION}.linux.${TARGETARCH}" \
 && fetch "${file}" "${base}/${file}" \
 && fetch sops.checksums.txt "${base}/sops-${SOPS_VERSION}.checksums.txt" \
 && grep " ${file}\$" sops.checksums.txt | sha256sum -c - \
 && install -m 0755 "${file}" /usr/local/bin/sops \
 \
 && base="https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}" \
 && file="yq_linux_${TARGETARCH}" \
 && fetch "${file}" "${base}/${file}" \
 && fetch yq.checksums "${base}/checksums" \
 && fetch yq.checksums_hashes_order "${base}/checksums_hashes_order" \
 && column="$(awk '$0 == "SHA-256" { print NR + 1; exit }' yq.checksums_hashes_order)" \
 && test -n "${column}" \
 && awk -v f="${file}" -v c="${column}" '$1 == f { print $c "  " f }' yq.checksums | sha256sum -c - \
 && install -m 0755 "${file}" /usr/local/bin/yq \
 \
 && version="${INFISICAL_VERSION#v}" \
 && base="https://github.com/Infisical/cli/releases/download/${INFISICAL_VERSION}" \
 && file="cli_${version}_linux_${TARGETARCH}.tar.gz" \
 && fetch "${file}" "${base}/${file}" \
 && fetch infisical.checksums.txt "${base}/checksums.txt" \
 && grep " ${file}\$" infisical.checksums.txt | sha256sum -c - \
 && tar -xzf "${file}" infisical \
 && install -m 0755 infisical /usr/local/bin/infisical \
 \
 && cd / && rm -rf "${tmp}"

COPY --from=age /out/age /out/age-keygen /usr/local/bin/

# technocomplex runs the container as the calling user (any UID), so HOME must be writable by all.
ENV HOME=/tmp
WORKDIR /workspace
CMD ["bash"]
