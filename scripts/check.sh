#!/bin/bash
# Every check before a merge. CI runs this same script on each PR.
# It never opens your clipboard history and never calls a paid API.
set -euo pipefail
cd "$(dirname "$0")/.."

# The release's Xcode: a newer Swift, like the beta's, accepts code the release then refuses.
# In CI the runner's default is already the one the release uses.
if [[ -z "${CI:-}" && -d /Applications/Xcode.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
for tool in shellcheck actionlint; do
    command -v "$tool" >/dev/null || { echo "error: $tool is missing: brew install shellcheck actionlint" >&2; exit 1; }
done

COPYPASTA_DATA_DIR="$(mktemp -d)"
export COPYPASTA_DATA_DIR
trap 'rm -rf "$COPYPASTA_DATA_DIR"' EXIT
unset COPYPASTA_GEMINI_TEST COPYPASTA_GEMMA_LIVE_TEST COPYPASTA_LIVE_TEST_AUDIO # the paid tests

# A build folder of its own: sharing .build with another Swift would rebuild it all each time.
BUILD=.build/check
mkdir -p "$BUILD"
touch "$BUILD/started"

shellcheck build.sh scripts/*.sh
actionlint -ignore SC2337 # it's about pipefail, which GitHub's shell for these steps doesn't set
swift --version
swift build --build-tests --scratch-path "$BUILD"
swift test --skip-build --scratch-path "$BUILD"
for check in --check-migration --check-copy-tricks --check-dictation-import; do
    "$BUILD/debug/CopyPasta" "$check"
done

mv "$BUILD/started" "$BUILD/passed" # for stop-hook.sh, which looks for code newer than this
echo "CHECK PASSED in ${SECONDS}s"
