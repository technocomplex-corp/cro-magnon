# images

Container images the factory builds itself, built and tested by their workflow on the forge and
published to the forge's own registry by the [`images`](../.forgejo/workflows/images.yaml) workflow
([docs/forge.md](../docs/forge.md#the-tools-image)), as `<forge domain>/<organization>/<directory>:<tag>`,
in one of two ways; a published tag is never rebuilt:

- **With a `VERSION`** (the factory's own tooling): published when the `VERSION` changes on `main`,
  tagged with it. Any change to the directory comes with a new `VERSION` (the workflow refuses it
  otherwise), and the chart that uses the image is updated to it.
- **Without a `VERSION`** (the components an instance runs, Dev's): published with each factory
  release, on its tag `v<version>`, tagged `<version>`. The instance pins that release's tag in its
  values.

Each directory holds a `Dockerfile`, built from the repository root, and may hold a
`smoke-test.sh IMAGE [TARGET]`, which the publication runs before it pushes, and a `TARGETS` file:
more targets of the same Dockerfile, one per line, each published as an image of that name next to
the default target's (`orca/`: `orca-dev`). The tools image also copies the lock files of the commitlint and
semantic-release presets: when they change, the published image keeps the previous versions
until the next `VERSION` (the workflow warns); workflows that install a preset with `npm ci`, as
the factory's do, are not affected.

| Image | Used by | Workflow |
| --- | --- | --- |
| [`forge-runner/`](forge-runner/): `<forge domain>/<organization>/forge-runner` (`VERSION`) | The forge's Actions runner ([docs/forge.md](../docs/forge.md#actions-runner)) | [`forge`](../.forgejo/workflows/forge.yaml) (checks), [`images`](../.forgejo/workflows/images.yaml) (publication) |
| [`orca/`](orca/): `<forge domain>/<organization>/orca` and `.../orca-dev` (release) | Dev's runtime and console, on Orca's Orca Server package; `orca-dev` adds the C toolchain ([docs/dev.md](../docs/dev.md#images)); [its README](orca/README.md): bump Orca | [`dev-images`](../.forgejo/workflows/dev-images.yaml) (build, smoke test), [`images`](../.forgejo/workflows/images.yaml) (publication) |
| [`orca-preview/`](orca-preview/): `<forge domain>/<organization>/orca-preview` (release) | Dev's preview proxy ([docs/dev.md](../docs/dev.md)) | [`dev-images`](../.forgejo/workflows/dev-images.yaml), [`images`](../.forgejo/workflows/images.yaml) |
