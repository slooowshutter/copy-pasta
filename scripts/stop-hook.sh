#!/bin/bash
# Claude Code's Stop hook (.claude/settings.json): when this branch changes code and scripts/check.sh
# hasn't passed on it as it is now, Claude is told so before it stops, once for each state of the
# code. This only looks at files: running the check from here made a stop take up to 4 minutes on a
# busy Mac.
set -u
cd "$(dirname "$0")/.." || exit 0

grep -q '"stop_hook_active" *: *true' && exit 0 # told already

# Against where this branch left main, not main's tip: what others merged since isn't its doing.
BASE="$(git merge-base HEAD origin/main)" || exit 0
CODE=(Sources Tests Package.swift build.sh scripts)
git diff --quiet "$BASE" -- "${CODE[@]}" && [[ -z "$(git ls-files -o --exclude-standard -- "${CODE[@]}")" ]] && exit 0

# Nothing changed since the check passed, or since Claude was told. Folders count too: deleting or
# renaming a file changes its folder's time.
for since in .build/check/passed .build/check/told; do
    [[ -e "$since" && -z "$(find "${CODE[@]}" -newer "$since" -print -quit)" ]] && exit 0
done
mkdir -p .build/check && touch .build/check/told

cat >&2 <<'MESSAGE'
scripts/check.sh hasn't passed on this branch's code as it is now. Run it and fix what fails. If
that has to wait (for the user's answer, say), tell them it hasn't run. Either way, end with your
whole final message again: the user may only see the last one.
MESSAGE
exit 2
