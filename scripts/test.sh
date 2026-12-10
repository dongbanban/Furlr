#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"

if [[ -d "$CLT_FRAMEWORKS/Testing.framework" ]]; then
  swift test --enable-swift-testing --disable-xctest \
    -Xswiftc -F -Xswiftc "$CLT_FRAMEWORKS" "$@"
else
  swift test "$@"
fi
