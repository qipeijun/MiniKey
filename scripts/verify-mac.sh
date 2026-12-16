#!/bin/bash
# Run on the development Mac. Does not connect to the Mac mini.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PATH:/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin"
bash scripts/verify-core.sh
for dest in 'platform=macOS' 'generic/platform=iOS Simulator' 'generic/platform=iOS'; do
  xcodebuild -project MiniKey.xcodeproj -scheme MiniKey -configuration Debug -destination "$dest" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build
done
