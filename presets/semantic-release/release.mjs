// Runs semantic-release with the shared preset on the repository in the current directory.
// With --dry-run, only computes the next version. Writes it to $GITHUB_OUTPUT as `version`,
// empty when nothing is worth a release.
import { execFileSync } from 'node:child_process';
import { appendFileSync } from 'node:fs';
import semanticRelease from 'semantic-release';
import preset from './index.js';

const git = (...args) => execFileSync('git', args, { encoding: 'utf8' }).trim();

// semantic-release starts at 1.0.0 when there is no tag. A v0.0.0 tag on the first commit makes it
// start from there; the first release pushes it along with its own tag.
if (!git('tag', '--list', 'v*')) {
  git('tag', 'v0.0.0', git('rev-list', '--max-parents=0', 'HEAD').split('\n').at(-1));
}

const dryRun = process.argv.includes('--dry-run');
const result = await semanticRelease({ ...preset, dryRun });
const version = result ? result.nextRelease.version : '';
if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, `version=${version}\n`);
if (process.env.GITHUB_STEP_SUMMARY) {
  appendFileSync(process.env.GITHUB_STEP_SUMMARY,
    version ? `${dryRun ? 'Next version' : 'Released'}: ${version}\n` : 'Nothing to release.\n');
}
