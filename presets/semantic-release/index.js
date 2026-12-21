// Shared semantic-release preset of the AI Factory.
export default {
  branches: ['main'],
  tagFormat: 'v${version}',
  plugins: [
    ['@semantic-release/commit-analyzer', {
      preset: 'conventionalcommits',
      // Projects stay in 0.x in v1: a breaking change gives a minor version.
      releaseRules: [{ breaking: true, release: 'minor' }],
    }],
    ['@semantic-release/release-notes-generator', { preset: 'conventionalcommits' }],
    // No comment on the released issues and pull requests, no issue on failure.
    ['@semantic-release/github', { successCommentCondition: false, failCommentCondition: false }],
  ],
};
