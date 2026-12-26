# The factory command

Each factory instance has a `factory` command at the root of its private infra repository: it
creates and operates that instance from the owner's machine (see the infra repository's
README). The command itself lives in the infra repository; this repository ships only its
one-line installer, [`install/factory.sh`](../install/factory.sh), because the infra
repository is private and cannot serve a script to `curl`.

> **Superseded by the three layers** (owner, 2026-12-23): the `factory` command moves into this
> repository, renamed `technocomplex` (owner, 2026-12-26), and no longer creates the cluster,
> which is created outside the factory (for the owner's installation, by the justfile of the
> cluster repository).
> See [The factory command](product-spec.md#the-factory-command) and the
> [migration](product-spec.md#migration-to-the-three-layers). This page describes the installer
> as it works until that move.

## Install

On a machine with bash, git and Docker, and an SSH key that GitHub accepts:

```sh
curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
  | bash -s -- git@github.com:<org>/<instance-repo>.git
```

Replace `<org>/<instance-repo>` with your infra repository. Instead of the argument, the
repository can be given in `FACTORY_REPO`:

```sh
curl -fsSL https://raw.githubusercontent.com/technocomplex-corp/cro-magnon/main/install/factory.sh \
  | FACTORY_REPO=git@github.com:<org>/<instance-repo>.git bash
```

Then, from any directory:

```sh
factory --help
```

## What it does

1. **Checks the prerequisites**, and installs nothing on the host. When one is missing, it lists
   every missing one with what to do, then stops before changing anything:
   - git;
   - Docker, with its daemon reachable by your user (on Linux, your user in the `docker` group);
   - for a GitHub SSH URL, SSH access to GitHub (`ssh -T git@github.com`); git asks for the
     passphrase of a key that has one, or load the key first with `ssh-add`;
   - read access to the instance repository (`git ls-remote`).
2. **Clones** the instance repository into `~/.local/share/factory/<repo name>`. A repository
   without a `factory` command at its root is refused and leaves nothing behind. When the
   clone already exists, **updates** it with `git pull --ff-only`. It never discards local
   work: it stops and explains when the clone has uncommitted changes to tracked files, is not
   on a branch tracking a remote branch, has diverged from it, or is a clone of another
   repository (the same repository spelled differently, for example with or without `.git`, is
   accepted). Untracked files are left alone. Commits not pushed yet are kept, with a warning.
3. **Writes the launcher** `~/.local/bin/factory`, a small script that runs
   `<clone>/factory` with the same arguments. It never overwrites a `~/.local/bin/factory` it
   did not write. There is one launcher: installing another instance points it at that
   instance, with a warning, and running the one-liner of the first instance points it back.
4. **Warns** when `~/.local/bin` is not in your `PATH`, with the line to add to your shell
   startup file.

Running the one-liner again updates the clone and the launcher: it is idempotent.

It works on Ubuntu and macOS (bash 3.2). The whole script is read before anything runs, so an
interrupted download runs nothing.

## Test

[`test/install/factory.sh`](../test/install/factory.sh) runs the installer against a local
bare repository instead of GitHub, in a temporary `HOME`, with a stub `docker`. The
`installer` workflow runs it on Ubuntu and on macOS, with shellcheck, when the installer or its
test changes. To run it locally:

```sh
test/install/factory.sh
```
