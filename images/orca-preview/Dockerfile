# Dev's preview proxy (docs/dev.md): Caddy in front of whatever an agent runs on port 8080 in the
# pod, with its Caddyfile baked in. Built from the repository root:
#   docker build -f images/orca-preview/Dockerfile .
# The `images` workflow publishes it with each factory release (docs/forge.md#the-tools-image).
# The base image is pinned by digest (Renovate updates it).
FROM docker.io/library/caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0
COPY images/orca-preview/Caddyfile /etc/caddy/Caddyfile
