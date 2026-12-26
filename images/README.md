# images

Container images the factory builds itself, published to GHCR by their workflow. Each directory
holds a `Dockerfile` and a `VERSION`: a published version is never rebuilt, so any change to the
directory comes with a new `VERSION`, and the chart that uses the image is updated to it.

| Image | Used by | Workflow |
| --- | --- | --- |
| [`forge-runner/`](forge-runner/): `ghcr.io/technocomplex-corp/forge-runner-tools` | The forge's Actions runner ([docs/forge.md](../docs/forge.md#actions-runner)) | [`forge`](../.github/workflows/forge.yaml) |
