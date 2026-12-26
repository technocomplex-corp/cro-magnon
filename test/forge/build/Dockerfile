# Image built by test/forge/buildkit-build.sh through the BuildKit service: one RUN step, so that
# BuildKit runs a process under its seccomp profile and without a process sandbox.
FROM docker.io/library/busybox:1.38.0
RUN echo "built by the forge's BuildKit" > /built && grep -E '^(Seccomp|NoNewPrivs):' /proc/self/status
CMD ["cat", "/built"]
