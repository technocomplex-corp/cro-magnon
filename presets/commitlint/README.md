# commitlint preset

Shared [commitlint](https://commitlint.js.org/) preset of the factory. It enforces
[Conventional Commits](https://www.conventionalcommits.org/) through
`@commitlint/config-conventional`, and is the place for any factory-specific rule.

## Where it is used

- The `pr-title` workflow of this repository lints every pull request title with it.
  Pull requests are squash merged, so the title becomes the commit message on `main`.
- Projects generated from the template will extend it in their own `commitlint.config.js`.

## Run it locally

```sh
npm ci --prefix presets/commitlint --ignore-scripts
echo "chore: update stuff" | presets/commitlint/node_modules/.bin/commitlint \
  --config presets/commitlint/index.js
```
