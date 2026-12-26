# test

Tests of the factory itself, run locally and in CI.

| Directory | Contents |
| --- | --- |
| [`install/`](install/) | The installer of the `technocomplex` command, run against a local bare repository (run on pull requests, see [docs/factory-command.md](../docs/factory-command.md#test)) |
| [`technocomplex/`](technocomplex/) | The `technocomplex` command, with stubs of docker, kubectl, helm and sops instead of a cluster (run on pull requests, see [docs/factory-command.md](../docs/factory-command.md#test)) |
| [`bootstrap/`](bootstrap/) | Rendering checks (run on pull requests) and the kind end-to-end test (run by hand only) of the Argo CD bootstrap (see [docs/bootstrap.md](../docs/bootstrap.md#test-locally)) |
