#!/bin/bash
# 构建同一版本的 macOS 通用包和 iOS 真机包，不访问远端。
set -euo pipefail
cd "$(dirname "$0")/.."

version=${1:-$(awk '$1 == "MARKETING_VERSION" {print $3}' Config/App/MiniKey.xcconfig)}
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "版本号格式应为 X.Y.Z，收到 $version" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
out="$PWD/build/release/$version"
mac="MiniKey-$version-macOS-universal.zip"
ios="MiniKey-$version-iOS-unsigned.ipa"

build_app() {
  local platform=$1 archs=$2
  xcodebuild -project MiniKey.xcodeproj -scheme MiniKey -configuration Release \
    -destination "generic/platform=$platform" -derivedDataPath "$work/$platform" \
    "ARCHS=$archs" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
    MARKETING_VERSION="$version" build
}

check_version() {
  local actual
  actual=$(plutil -extract CFBundleShortVersionString raw -o - "$1")
  if [[ "$actual" != "$version" ]]; then
    echo "$1 的版本 $actual 与发布版本 $version 不一致" >&2
    exit 1
  fi
}

build_app macOS "arm64 x86_64"
app="$work/macOS/Build/Products/Release/MiniKey.app"
check_version "$app/Contents/Info.plist"
for arch in arm64 x86_64; do
  lipo "$app/Contents/MacOS/MiniKey" -verify_arch "$arch"
done
# 仅正式发布包内置更新公钥。修改 Info.plist 必须在应用签名前完成。
if [[ -n "${MINIKEY_UPDATE_PUBLIC_KEY:-}" ]]; then
  plutil -insert MiniKeyUpdatePublicKey -string "$MINIKEY_UPDATE_PUBLIC_KEY" "$app/Contents/Info.plist"
fi
codesign --force --sign - --timestamp=none --options runtime \
  --entitlements Config/App/MiniKey-mac.entitlements "$app"
codesign --verify --deep --strict --verbose=2 "$app"
ditto -c -k --keepParent "$app" "$work/$mac"

build_app iOS arm64
app="$work/iOS/Build/Products/Release-iphoneos/MiniKey.app"
widget="$app/PlugIns/MiniKeyWidget.appex"
check_version "$app/Info.plist"
check_version "$widget/Info.plist"
lipo "$app/MiniKey" -verify_arch arm64
lipo "$widget/MiniKeyWidget" -verify_arch arm64
mkdir "$work/Payload"
ditto "$app" "$work/Payload/MiniKey.app"
ditto -c -k --norsrc --keepParent "$work/Payload" "$work/$ios"

# 两端都完成后才输出到发布目录，避免失败时混入半成品。
(
  cd "$work"
  unzip -tq "$mac"
  unzip -tq "$ios"
  shasum -a 256 "$mac" "$ios" > SHA256SUMS
  mkdir -p "$out"
  mv "$mac" "$ios" SHA256SUMS "$out/"
)
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "version=$version" >> "$GITHUB_OUTPUT"
fi
echo "构建完成 $out"
