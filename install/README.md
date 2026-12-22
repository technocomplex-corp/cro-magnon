# install

Installers for the owner's machine. They hold no secret and nothing specific to one
installation: the instance repository is always a parameter.

| File | Contents |
| --- | --- |
| [`factory.sh`](factory.sh) | One-line installer of the `factory` command of a factory instance (see [docs/factory-command.md](../docs/factory-command.md)) |

Tested by [`test/install/`](../test/install/) in the `installer` workflow, on Ubuntu and on
macOS (bash 3.2), with shellcheck.
