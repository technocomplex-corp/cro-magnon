#!/usr/bin/env bash
# Prints, one per line, the arguments of `forgejo admin user create-authorized-integration` that
# create the publication's Authorized Integration (docs/forge.md#the-tools-image): owned by the
# release account, it lets the `images` workflow of the factory's repository, on main or a version
# tag, pushed or started by hand there, write packages, and nothing else. The one definition of
# those rules: `technocomplex forge-accounts` runs it in Forgejo's pod, and the permission tests
# (test/forge/accounts.sh) against a throwaway Forgejo, so Forgejo itself checks them in CI.
#
# Usage: scripts/forge/publish-integration-args.sh ORGANIZATION REPOSITORY RELEASE_ACCOUNT
#
# Access: every repository the release account reaches (no `--repo`, Forgejo's default "all"),
# since Forgejo refuses a repository-specific integration with a package scope ("invalid scope:
# cannot be combined with scope write:package", #139). Its only scope is write:package, and the
# claims below hold it to this one workflow of this one repository.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 ORGANIZATION REPOSITORY RELEASE_ACCOUNT" >&2
  exit 2
fi
organization=$1 repository=$2 release=$3
# The names technocomplex forge-accounts accepts.
name_re='^[A-Za-z0-9._-]+$'
for value in "$organization" "$repository" "$release"; do
  [[ $value =~ $name_re ]] || { echo "error: '$value' is not a Forgejo name" >&2; exit 2; }
done

workflow=$organization/$repository/.forgejo/workflows/images.yaml
printf '%s\n' \
  --username "$release" \
  --name "publish-$repository-$(date -u +%Y%m%d%H%M%S)" \
  --description "The images workflow of $organization/$repository pushes to the registry (technocomplex forge-accounts)" \
  --issuer urn:forgejo:authorized-integrations:actions \
  --claim-eq "repository=$organization/$repository" \
  --claim-glob-in "workflow_ref=$workflow@refs/heads/main,$workflow@refs/tags/v*" \
  --claim-glob-in "ref=refs/heads/main,refs/tags/v*" \
  --claim-in "event_name=push,workflow_dispatch" \
  --scope write:package
