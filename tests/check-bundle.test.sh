#!/bin/bash
# Runs check-bundle.ts against a scratch repo. Usage: tests/check-bundle.test.sh
# The scratch repo stays in the system temp folder; nothing here deletes it.
CHECK=$(cd "$(dirname "$0")/.." && pwd)/skills/project-plan/check-bundle.ts
T=$(mktemp -d)
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
git init -q --bare -b main "$T/origin"; git clone -q "$T/origin" "$T/r" 2>/dev/null; cd "$T/r" || exit 1
git checkout -q -b main
save() { git add -A; git commit -qm "$1"; git push -q origin main; }
mkdir -p .claude src plan
printf '%s\n' 'companions:' '  - when: "src/en.json"' '    also: ["src/es.json"]' 'merge:' '  human_paths: ["auth/**"]' > .claude/conventions.yaml
echo 1 > src/old.ts; echo 1 > src/kept.ts
bundle() { printf '%s\n' 'tickets:' '  - id: T-1' '    title: one' '    files:'; printf '      - %s\n' "$@"; }

fails=0
check() { # name, expected exit, text expected, text not expected
  local out rc; out=$(bun "$CHECK" plan/tickets.yaml 2>&1); rc=$?
  if [ $rc = "$2" ] && [[ "$out" == *"$3"* ]] && { [ -z "$4" ] || [[ "$out" != *"$4"* ]]; }; then echo "ok   $1"
  else echo "FAIL $1: exit $rc: $out"; fails=$((fails+1)); fi
}

save conventions; git remote set-head origin main
bundle src/old.ts src/kept.ts src/new.ts 'src/*.md' > plan/tickets.yaml
check "a bundle not committed yet is not compared" 0 "gone files not checked" "GONE"
save plan
check "nothing removed" 0 "0 gone since" "GONE"
git rm -q src/old.ts; save "remove old"
check "a removed file is reported" 0 "GONE T-1: src/old.ts" "src/kept.ts"
check "a file the ticket will create is not reported" 0 "1 gone since" "src/new.ts"
bundle src/kept.ts > plan/tickets.yaml; save "re-cut"
check "a re-cut bundle is clean again" 0 "0 gone since" "GONE"
bundle src/en.json auth/x.ts > plan/tickets.yaml
check "companions still fail, holds still print" 1 "COMPANION T-1: declare src/es.json"
check "holds" 1 "HOLD T-1: auth/x.ts"
[ $fails = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
