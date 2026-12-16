#!/bin/bash
# Builds a native test library. Only Go's local test fixtures make connections.
set -euo pipefail
cd "$(dirname "$0")/.."
export GOWORK=off
if [[ "$(uname -s)" == "Darwin" ]]; then
    # 让测试静态库和 Swift 测试程序使用相同的最低系统版本。
    export CGO_CFLAGS="-target $(uname -m)-apple-macos14.0 -isysroot \"${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}\""
    export CGO_LDFLAGS="$CGO_CFLAGS"
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
(cd Sources/Core
go mod verify
go test -count=1 -buildvcs=false -race ./...
go vet -buildvcs=false ./...
go build -buildvcs=false -mod=readonly -buildmode=c-archive -o "$tmp/libMiniKey.a" .
)
extra=()
if [[ "$(uname -s)" == "Darwin" ]]; then
    extra=(-framework CoreFoundation -framework Security -lresolv -target "$(uname -m)-apple-macos14.0")
else
    extra=(-use-ld=lld -Xlinker -lpthread)
fi
swiftc -frontend -parse Sources/App/*/*.swift
swiftc -frontend -parse Sources/Widget/*.swift
swiftc -swift-version 5 -parse-as-library -import-objc-header Sources/App/Bridge.h \
   Sources/App/Devices/Profiles.swift Sources/App/Connection/*.swift Tests/Runner.swift \
   "$tmp/libMiniKey.a" "${extra[@]}" -o "$tmp/tests"
"$tmp/tests"
