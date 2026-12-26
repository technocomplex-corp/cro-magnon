# install

Installers for the owner's machine. They hold no secret and nothing specific to one
installation: the instance and the cluster are always parameters.

| File | Contents |
| --- | --- |
| [`factory.sh`](factory.sh) | One-line installer of `technocomplex`, the factory command, from this repository, with its launcher and config file (see [docs/factory-command.md](../docs/factory-command.md)) |

Tested by [`test/install/`](../test/install/) in the `installer` workflow, on Ubuntu and on
macOS (bash 3.2), with shellcheck.
