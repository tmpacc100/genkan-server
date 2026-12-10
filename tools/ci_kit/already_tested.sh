#!/bin/bash
# Was this exact tree already gated green? Used by the `route` job of quality.yml to skip duplicate runs.
#
# Prints the URL of an earlier successful quality run and exits 0 when the pushed commit's tree was already
# tested, otherwise prints nothing and exits 1. Two cases cover almost all duplicates (2026-11-04..07:
# 18 of 63 push runs):
#   - a merge commit on main whose tree equals one parent's tree (`gh pr merge --merge` of a branch that was
#     up to date with main): the branch head already passed with exactly this content
#   - a new branch pushed before its first commit: the same SHA already ran on main (or another branch)
# Any error (API, missing commit) prints nothing and exits 1, so the gate runs as usual.
#
# input env:
#   SHA     the pushed commit (github.sha)
#   REPO    owner/name (github.repository)
#   GH_TOKEN  token with actions:read + contents:read
set -u
: "${SHA:?}" "${REPO:?}"

commit_tree() { gh api "repos/$REPO/commits/$1" --jq '.commit.tree.sha' 2>/dev/null; }
green_run() {
  gh api "repos/$REPO/actions/workflows/quality.yml/runs?head_sha=$1&status=success&per_page=1" \
    --jq '.workflow_runs[0].html_url // empty' 2>/dev/null
}

tree=$(commit_tree "$SHA") || exit 1
[ -n "$tree" ] || exit 1
parents=$(gh api "repos/$REPO/commits/$SHA" --jq '.parents[].sha' 2>/dev/null) || exit 1

candidates=("$SHA")
for p in $parents; do
  [ "$(commit_tree "$p")" = "$tree" ] && candidates+=("$p")
done

for c in "${candidates[@]}"; do
  url=$(green_run "$c")
  if [ -n "$url" ]; then
    echo "$url"
    echo "tree $tree already passed at ${c:0:8}: $url" >&2
    exit 0
  fi
done
exit 1
