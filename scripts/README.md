# scripts

Scripts the owner, or the `technocomplex` command, runs from their machine. They never change the
cluster by themselves unless their header says so.

| Script | What it does |
| --- | --- |
| [`forge/buildkit-certs.sh`](forge/buildkit-certs.sh) | Generates the mutual TLS material of the forge's BuildKit service, to copy into the secret store (see [docs/forge.md](../docs/forge.md#buildkit-certificates)) |
| [`forge/forge-tokens.py`](forge/forge-tokens.py) | Issues the forge tokens of the factory's accounts, with the scopes of their role, into files for the secret store (see [docs/forge.md](../docs/forge.md#tokens)); it changes the forge's tokens, nothing else |
| [`forge/forge-volume.sh`](forge/forge-volume.sh) | Before a Forgejo upgrade that cannot be undone: stops Forgejo (Argo CD's automatic sync off), copies its whole volume to a tar on the owner's machine, puts it back if the upgrade fails, starts Forgejo again (see [docs/forge.md](../docs/forge.md#upgrade)); it changes the cluster, as its header says |
