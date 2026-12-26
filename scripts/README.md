# scripts

Scripts the owner, or the `technocomplex` command, runs from their machine. They never change the
cluster by themselves unless their header says so.

| Script | What it does |
| --- | --- |
| [`forge/buildkit-certs.sh`](forge/buildkit-certs.sh) | Generates the mutual TLS material of the forge's BuildKit service, to copy into the secret store (see [docs/forge.md](../docs/forge.md#buildkit-certificates)) |
