#!/bin/bash
# arm-pr.sh <pr> [head-sha] — arm squash auto-merge, pinned to the head SHA,
# unless the default branch's .claude/conventions.yaml says not to:
# - `merge.human_paths`: the PR touches a path the repo merges by hand, under a
#   renamed file's old name or its new one. Exit 3.
# - `merge.verify_paths`: the PR changes runtime behaviour and its body has no
#   current `## Verification` section (format in /ship step 4). Exit 4.
# Exit 0 = armed. Exit 1 = could not check, so not armed.
# The checks live here, not in a skill's prose, so a run that loaded its
# instructions before the policy changed still honours it (P-SIGN-102).
# Usage: REPO_DIR=<repo> arm-pr.sh <pr> [sha]   (ARM_DRY_RUN=1 checks without arming)
cd "${REPO_DIR:-.}" || exit 1
P=$1
SHA=${2:-$(gh pr view "$P" --json headRefOid --jq .headRefOid)}

# Read the policy from the default branch's conventions, not the PR's.
git fetch -q origin 2>/dev/null
conv=$(git show origin/HEAD:.claude/conventions.yaml 2>/dev/null || cat .claude/conventions.yaml 2>/dev/null)

merge_list() { # the string list at merge.<key>
  printf '%s\n' "$conv" | awk -v key="$1" '
    /^merge:/ {m=1; next}
    m && /^[^ #]/ {m=0}
    !m || /^ *(#|$)/ {next}
    $0 ~ "^  " key ":" {k=1; next}
    k && /^    - / {g=$0; sub(/^    - /,"",g); sub(/ +#.*$/,"",g); gsub(/["\047]/,"",g); print g; next}
    {k=0}'
}

matching() { # filter the paths on stdin to those matching a glob in $1
  local f g
  while IFS= read -r f; do
    while IFS= read -r g; do
      # bash [[ == ]] globbing: `*` also matches `/`, so `dir/**` and `**/*x*` work.
      [[ -n "$g" && "$f" == $g ]] && { printf '%s\n' "$f"; break; }
    done <<< "$1"
  done
}

# Tests, docs and generated files show nothing at runtime.
runtime() { grep -vE '(^|/)__tests__/|\.(test|spec)\.|\.generated\.|\.mdx?$'; }

human=$(merge_list human_paths)
verify=$(merge_list verify_paths)

if [ -n "$human$verify" ]; then
  files=$(gh api --paginate "repos/{owner}/{repo}/pulls/$P/files?per_page=100" --jq '.[] | "\(.filename)\t\(.previous_filename // "")"') && [ -n "$files" ] ||
    { echo "#$P NOT ARMED: could not list its files, so the merge policy is unchecked"; exit 1; }
fi

# human_paths reads both names of a renamed file: moving code out of a protected
# folder is a change to that folder. verify_paths reads only the new one.
held=$(matching "$human" <<< "$(tr '\t' '\n' <<< "$files" | grep .)" | tr '\n' ' ')
files=$(cut -f1 <<< "$files")
if [ -n "$held" ]; then
  echo "#$P HELD for a person: touches merge.human_paths: $held"
  exit 3
fi

unverified() { echo "#$P NOT VERIFIED: $1"; exit 4; }

touched=$(matching "$verify" <<< "$files" | runtime)
if [ -n "$touched" ]; then
  body=$(gh pr view "$P" --json body --jq .body) || { echo "#$P NOT ARMED: could not read its body"; exit 1; }
  section=$(tr -d '\r' <<< "$body" | awk '/^## /{s=($0 ~ /^## Verification *$/); next} s')
  waiver=$(grep -E '^(- )?Nothing to run: *[^< ]' <<< "$section" | head -1)
  if [ -n "$waiver" ]; then
    echo "#$P unverified by its author's claim, check it: ${waiver#- }"
  else
    seen=$(sed -nE 's/^- Ran on: .*commit `?([0-9a-f]{7,40}).*/\1/p' <<< "$section" | head -1)
    [ -n "$seen" ] || unverified "no '## Verification' section with a 'Ran on: <where>, commit <sha>' line, and it changes $(head -1 <<< "$touched")"
    grep -vE '^- Ran on:' <<< "$section" | grep -qE '^- [^<].*(→|->) *[^< ]' ||
      unverified "its '## Verification' section records no result ('- <criterion>: <what you did> → <what you saw>')"
    git fetch -q origin "pull/$P/head" 2>/dev/null
    git cat-file -e "$SHA^{commit}" 2>/dev/null || { echo "#$P NOT ARMED: head $SHA is not in this clone"; exit 1; }
    git merge-base --is-ancestor "$seen" "$SHA" 2>/dev/null || unverified "it was verified at $seen, which is not in the branch now"
    # What the branch itself changed since. Commits merged in from the default
    # branch don't count, so a refresh keeps the evidence; --cc still lists a
    # file whose conflict was resolved by hand.
    changed=$(git log --cc --name-only --format= "$seen..$SHA" --not origin/HEAD) ||
      { echo "#$P NOT ARMED: could not compare $seen with $SHA"; exit 1; }
    stale=$(matching "$verify" <<< "$changed" | runtime | sort -u | tr '\n' ' ')
    [ -z "$stale" ] || unverified "changed since it was verified at $seen: $stale"
  fi
fi

[ -n "$ARM_DRY_RUN" ] && { echo "#$P would arm at $SHA (dry run)"; exit 0; }
gh pr merge "$P" --auto --squash --match-head-commit "$SHA" && echo "#$P armed at $SHA"
