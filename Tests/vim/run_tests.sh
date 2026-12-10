#!/bin/sh
# Builds and runs the Vim differential tests without launching Pebble Code.
#   Tests/vim/run_tests.sh                       # everything
#   Tests/vim/run_tests.sh VimGT_undo            # one class (any -only-testing suffix)
# Failing cases are summarised one per line in build/vimtest/vim-failures.txt.
set -e
cd "$(dirname "$0")/../.."
xcodegen generate >/dev/null
rm -f build/vimtest/vim-failures.txt
ONLY=""
for t in "$@"; do ONLY="$ONLY -only-testing:PebbleCodeTests/$t"; done
xcodebuild test -project PebbleCode.xcodeproj -scheme PebbleCodeTests -derivedDataPath build/vimtest \
  -destination 'platform=macOS,arch=arm64' $ONLY 2>&1 | grep -E "^Test Suite .All tests.|Executed [0-9]+ tests|\.swift:[0-9]+:[0-9]+: error|\*\* TEST" | tail -6 || true
[ -f build/vimtest/vim-failures.txt ] && echo "$(wc -l < build/vimtest/vim-failures.txt) failing cases -> build/vimtest/vim-failures.txt" || echo "no failing cases"
