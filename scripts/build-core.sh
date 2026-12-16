#!/bin/bash
# Xcode build phase. Only build an archive for the selected SDK and architecture.
set -euo pipefail
export PATH="$PATH:/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin"
if ! command -v go >/dev/null || ! go version 2>/dev/null | grep -q '^go version go1\.'; then
  echo 'error: 请先安装 Go 1.26 或以上版本（go.dev/dl），然后重启 Xcode。'
  exit 1
fi
cd "$SRCROOT/Sources/Core"
export GOWORK=off CGO_ENABLED=1
export CC="$(xcrun --sdk "$PLATFORM_NAME" --find clang)"
sysroot="$(xcrun --sdk "$PLATFORM_NAME" --show-sdk-path)"
mkdir -p "$DERIVED_FILE_DIR"
archives=()
for arch in $ARCHS; do
  case "$arch" in
    arm64) export GOARCH=arm64 ;;
    x86_64) export GOARCH=amd64 ;;
    *) echo "error: unsupported CPU $arch"; exit 1 ;;
  esac
  case "$PLATFORM_NAME" in
    macosx) export GOOS=darwin; triple="$arch-apple-macos14.0" ;;
    iphoneos) export GOOS=ios; triple="$arch-apple-ios17.0" ;;
    iphonesimulator) export GOOS=ios; triple="$arch-apple-ios17.0-simulator" ;;
    *) echo "error: unsupported platform $PLATFORM_NAME"; exit 1 ;;
  esac
  export CGO_CFLAGS="-target $triple -isysroot \"$sysroot\""
  export CGO_LDFLAGS="$CGO_CFLAGS"
  archive="$DERIVED_FILE_DIR/libMiniKey-$arch.a"
  go build -buildvcs=false -mod=readonly -trimpath -buildmode=c-archive -o "$archive" .
  archives+=("$archive")
done
if [ "${#archives[@]}" = 1 ]; then
  cp "${archives[0]}" "$DERIVED_FILE_DIR/libMiniKey.a"
else
  xcrun lipo -create "${archives[@]}" -output "$DERIVED_FILE_DIR/libMiniKey.a"
fi
