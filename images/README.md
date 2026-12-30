# images

Container images the factory builds itself, built and tested by their workflow on the forge and
published to the forge's own registry by the [`images`](../.forgejo/workflows/images.yaml) workflow
when their `VERSION` changes on `main` ([docs/forge.md](../docs/forge.md#the-tools-image)), as
`<forge domain>/<organization>/<directory>:<VERSION>`. Each directory
holds a `Dockerfile` and a `VERSION`: a published version is never rebuilt, so any change to the
directory comes with a new `VERSION` (the workflow refuses it otherwise), and the chart that uses
the image is updated to it. The tools image also copies the lock files of the commitlint and
semantic-release presets: when they change, the published image keeps the previous versions
until the next `VERSION` (the workflow warns); workflows that install a preset with `npm ci`, as
the factory's do, are not affected.

| Image | Used by | Workflow |
| --- | --- | --- |
| [`forge-runner/`](forge-runner/): `<forge domain>/<organization>/forge-runner` | The forge's Actions runner ([docs/forge.md](../docs/forge.md#actions-runner)) | [`forge`](../.forgejo/workflows/forge.yaml) (checks), [`images`](../.forgejo/workflows/images.yaml) (publication) |
