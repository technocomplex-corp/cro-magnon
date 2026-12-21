# semantic-release preset

Computes the version of a project from the Conventional Commits merged since its last release:
`feat` gives a minor version, `fix` and `perf` a patch. Projects stay in `0.x`, so a breaking
change gives a minor version too.

The [`project-release`](../../.github/workflows/project-release.yaml) workflow runs
`release.mjs` twice in the project: with `--dry-run` to know the version, then for real once the
image and the chart are published.
