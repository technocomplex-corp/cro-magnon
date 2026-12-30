# technocomplex

`technocomplex`, the factory command: it installs and operates a factory on an existing
Kubernetes cluster, from the owner's machine. It manages the factory only, never the cluster.
See [docs/factory-command.md](../docs/factory-command.md) for its installation, configuration and
commands, and the [product specification](../docs/product-spec.md#the-factory-command).

| Path | Contents |
| --- | --- |
| [`technocomplex`](technocomplex) | The command (bash 4.4 or later). It runs every tool in the toolbox |
| [`scripts/install.sh`](scripts/install.sh) | `technocomplex install`, run in the toolbox |
| [`scripts/toolbox-env.sh`](scripts/toolbox-env.sh) | The environment of a toolbox run: the owner's Infisical session kept on the machine, the kubeconfig read from Infisical; `technocomplex logout` |
| [`scripts/status.sh`](scripts/status.sh) | `technocomplex status`, run in the toolbox |
| [`scripts/forge-init.sh`](scripts/forge-init.sh) | `technocomplex forge init`, run in the toolbox |
| [`scripts/forge-secrets.sh`](scripts/forge-secrets.sh) | `technocomplex forge-secrets`, run in the toolbox |
| [`scripts/forge-accounts.sh`](scripts/forge-accounts.sh) | `technocomplex forge-accounts`, run in the toolbox |
| [`scripts/secrets.sh`](scripts/secrets.sh) | `technocomplex secrets`, run in the toolbox |
| [`scripts/agent-kubeconfig.sh`](scripts/agent-kubeconfig.sh) | `technocomplex agent-kubeconfig`, run in the toolbox ([docs/agent-reader.md](../docs/agent-reader.md)) |
| [`scripts/forge-migrate.sh`](scripts/forge-migrate.sh) | `technocomplex forge migrate`, run in the toolbox; the repositories move with ai-factory's [`scripts/forge/forge-migrate.py`](../scripts/forge/forge-migrate.py) |
| [`../scripts/backup/rollback.sh`](../scripts/backup/rollback.sh) | `technocomplex rollback`, run in the toolbox in the current directory (a script of the backups, [docs/backup.md](../docs/backup.md#rollback)) |
| [`toolbox/Dockerfile`](toolbox/Dockerfile) | The toolbox image, built locally, tagged with a hash of `toolbox/` |

It is generic: nothing in it names an installation. Tested by
[`test/technocomplex/`](../test/technocomplex/) in the `technocomplex` workflow.
