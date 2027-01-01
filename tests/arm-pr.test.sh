#!/bin/bash
# Runs arm-pr.sh against a scratch repo and a stub `gh`. Usage: tests/arm-pr.test.sh
# The scratch repo stays in the system temp folder; nothing here deletes it.
ARM=$(cd "$(dirname "$0")/.." && pwd)/skills/project-start/arm-pr.sh
T=$(mktemp -d)
export T GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
mkdir "$T/bin"; cat > "$T/bin/gh" <<'GH'
#!/bin/bash
case "$*" in
  api*files*) [ "$(cat "$T/fail")" = 1 ] && exit 1
    # Run the script's own --jq filter, so the script decides which names it reads.
    while [ $# -gt 0 ]; do [ "$1" = --jq ] && exec jq -r "$2" "$T/files"; shift; done; exit 9 ;;
  *"--json body"*) cat "$T/body" ;;
  *"pr merge"*) echo "$*" >> "$T/merged" ;;
  *) echo "unexpected gh $*" >&2; exit 9 ;;
esac
GH
chmod +x "$T/bin/gh"; export PATH="$T/bin:$PATH"; echo 0 > "$T/fail"

git init -q --bare -b main "$T/origin"; git clone -q "$T/origin" "$T/r" 2>/dev/null; cd "$T/r" || exit 1
git checkout -q -b main
c() { mkdir -p "$(dirname "$1")"; echo "$RANDOM" >> "$1"; git add "$1"; git commit -qm "$1"; }
policy() { printf '%s\n' "$@" > .claude/conventions.yaml; git add .claude; git commit -qm policy; git push -q origin main; }
mkdir .claude
policy 'merge:' '  human_paths:' '    # comments inside a list are fine' '    - "auth/**"' '  verify_paths:' '    - "src/**"' 'other:' '  - "x"'
git remote set-head origin main
git checkout -q -b pr; c src/a.ts; V=$(git rev-parse HEAD)

fails=0
check() { # name, expected exit, expected output
  : > "$T/merged"; local out rc
  out=$(REPO_DIR="$T/r" bash "$ARM" 7 "$(git rev-parse pr)" 2>&1); rc=$?
  local armed=no; [ -s "$T/merged" ] && armed=yes
  local want=no; [ "$2" = 0 ] && want=yes
  if [ $rc = "$2" ] && [ $armed = $want ] && [[ "$out" == *"$3"* ]]; then echo "ok   $1"
  else echo "FAIL $1: exit $rc armed=$armed: $out"; fails=$((fails+1)); fi
}
files() { # each argument is a path, or "old>new" for a rename
  jq -n '[$ARGS.positional[] | split(">") | if length == 2 then {filename: .[1], previous_filename: .[0]} else {filename: .[0]} end]' --args "$@" > "$T/files"
}
body() { printf '%s\n' "$@" > "$T/body"; }
good() { body '## Summary' 'x' '## Verification' "- Ran on: https://p.example, commit $1" '- saves: clicked Save → "Saved"' '## Test plan' '- [ ] y'; }

files src/a.ts
body '## Summary' '- did a → b'
check "no section" 4 "no '## Verification'"
body '## Verification' '- Ran on: <preview URL>, commit <sha>' '- <criterion>: <did> → <saw>'
check "unfilled template" 4 "no '## Verification'"
body '## Verification' "- Ran on: local, commit $V"
check "no result" 4 "records no result"
body '## Verification' "- Ran on: local, commit $V" '- <criterion>: <did> → <saw>'
check "template result" 4 "records no result"
good "$V"; check "verified at head" 0 "armed"
good "${V:0:9}"; check "short sha" 0 "armed"
good "$V"; sed $'s/$/\r/' "$T/body" > "$T/crlf"; cat "$T/crlf" > "$T/body"
check "CRLF body" 0 "armed"
good 1234567; check "unknown sha" 4 "not in the branch"
body '## Verification' 'Nothing to run: only comments changed'
check "waiver is printed" 0 "only comments changed"
body '## Verification' '- Nothing to run: <reason>'
check "unfilled waiver" 4 "no '## Verification'"
body 'x'; files src/a.test.ts src/__tests__/b.ts docs/x.md README.md src/k.generated.ts
check "nothing at runtime" 0 "armed"
files auth/a.ts src/a.ts; check "human path wins" 3 "auth/a.ts"
files "auth/a.ts>lib/a.ts"; check "renamed out of a human path" 3 "auth/a.ts"
files "lib/a.ts>auth/a.ts"; check "renamed into a human path" 3 "auth/a.ts"
files "lib/a.ts>lib/b.ts"; check "renamed outside human paths" 0 "armed"
files "src/a.ts>lib/a.ts"; check "verify_paths reads only the new name" 0 "armed"
echo 1 > "$T/fail"; check "file list fails" 1 "could not list"; echo 0 > "$T/fail"
: > "$T/files"; check "empty file list" 1 "could not list"

files src/a.ts; good "$V"
c src/a.test.ts; check "test added since" 0 "armed"
git checkout -q main; c src/other.ts; c src/clash.ts; git push -q origin main
git checkout -q pr; git merge -q -m m main
check "refreshed from main" 0 "armed"
c src/a.ts; check "behaviour changed since" 4 "changed since it was verified"

echo ours > src/clash.ts; git commit -qam ours; good "$(git rev-parse HEAD)"
git checkout -q main; echo theirs > src/clash.ts; git commit -qam theirs; git push -q origin main
git checkout -q pr; git merge -q main >/dev/null 2>&1; echo both > src/clash.ts; git commit -qam resolve
check "conflict resolved by hand" 4 "src/clash.ts"

git checkout -q main; policy 'merge:' '  human_paths:' '    - "auth/**"'; git checkout -q pr; body 'x'
check "verify_paths unset" 0 "armed"
git checkout -q main; policy 'gate:' '  - x'; git checkout -q pr; echo 1 > "$T/fail"
check "no merge policy" 0 "armed"
if [ $fails = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
