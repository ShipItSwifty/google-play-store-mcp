#!/usr/bin/env bash
# Checks that each argument, a PR title or a commit subject, is a Conventional Commit.
# Release Please reads these to choose the next version, and ignores what it cannot parse.
set -euo pipefail

pattern='^(feat|fix|perf|deps|revert|docs|chore|ci|build|test|refactor|style)(\([A-Za-z0-9./_-]+\))?!?: [^ ].*$'
failed=0
for subject in "$@"; do
  if [[ ! "$subject" =~ $pattern ]]; then
    printf '::error::Not a Conventional Commit: %s\n' "${subject//$'\n'/ }"
    failed=1
  fi
done
if ((failed)); then
  echo 'Use "type: summary" or "type(scope): summary", with ! before the colon for a breaking change.'
  echo 'Types: feat, fix, perf, deps, revert, docs, chore, ci, build, test, refactor, style.'
  exit 1
fi
