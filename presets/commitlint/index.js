// Shared commitlint preset of the AI Factory.
//
// It applies Conventional Commits (https://www.conventionalcommits.org/) through
// @commitlint/config-conventional. Factory-specific rules go here, so every repository that
// extends this preset gets them.
export default {
  extends: ['@commitlint/config-conventional'],
};
