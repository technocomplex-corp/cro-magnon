// Shared commitlint preset of the AI Factory.
//
// It applies Conventional Commits (https://www.conventionalcommits.org/) through
// @commitlint/config-conventional. Factory-specific rules go here, so every repository that
// extends this preset gets them.
export default {
  extends: ['@commitlint/config-conventional'],
  rules: {
    // The types of @commitlint/config-conventional, listed here so that Dev's branch prefixes
    // (charts/forge-config/values.yaml, accounts.dev.branchPrefixes: these types and tune/) stay
    // the same list: test/forge/forge_config_globs_test.py fails when they differ. A type added
    // here is added there too (docs/forge.md#how-the-protections-work).
    'type-enum': [2, 'always', ['build', 'chore', 'ci', 'docs', 'feat', 'fix', 'perf', 'refactor', 'revert', 'style', 'test']],
  },
};
