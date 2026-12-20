#!/usr/bin/env bash
# Print a git tree id for the working tree as it is now: committed, staged,
# unstaged, and untracked (non-ignored) content. Works on a copy of the index,
# so the real index, the working tree, and all refs stay as they are.
# Usage: snapshot.sh [path-to-exclude ...]   (files or directories, relative to the repo root)
# An excluded path appears as it is in HEAD, or not at all if HEAD lacks it.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
real_index=$(git rev-parse --git-path index)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# -p keeps the mtime, which git needs to notice a same-size edit made in the
# same second that the file was staged.
if [ -f "$real_index" ]; then cp -p "$real_index" "$scratch/index"; fi
export GIT_INDEX_FILE="$scratch/index"

# Paths that exist only in HEAD (staged deletions and renames) can be excluded too.
head=$(git rev-parse -q --verify HEAD || true)
specs=(.)
for path in "$@"; do
  if [ -z "$(git ls-files -co --exclude-standard ${head:+--with-tree=HEAD} -- ":(top,literal)$path")" ]; then
    echo "exclude matches no tracked or untracked file: $path" >&2
    exit 2
  fi
  specs+=(":(exclude,top,literal)$path")
done

git status --porcelain=v2 | awk '$3 ~ /^S.(M.|.U)$/ {
  sub(/^([^ ]+ ){8}/, ""); print "warning: uncommitted edits inside submodule are not in the snapshot: " $0 }' >&2

git add -A -- "${specs[@]}"
for path in "$@"; do git reset -q -- ":(top,literal)$path"; done
git write-tree
