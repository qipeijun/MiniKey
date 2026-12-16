#!/bin/bash
# 使用一次性密钥和无业务功能的 Mac 测试包，无需联网或启动应用。
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc scripts/sign-update.swift -o "$tmp/sign"
swiftc -swift-version 6 Sources/App/Services/{ReleaseCheck,MacUpdate}.swift Tests/UpdateTests.swift -o "$tmp/tests"
cd "$tmp"
./sign generate > key
export MINIKEY_UPDATE_PUBLIC_KEY
MINIKEY_UPDATE_PUBLIC_KEY=$(./sign public < key)
mkdir -p MiniKey.app/Contents/MacOS
echo 'int main(void) { return 0; }' | clang -x c - -o MiniKey.app/Contents/MacOS/MiniKey
plist=MiniKey.app/Contents/Info.plist
plutil -create xml1 "$plist"
plutil -insert CFBundleIdentifier -string local.minikey.fixture "$plist"
plutil -insert CFBundleExecutable -string MiniKey "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CFBundleShortVersionString -string 0.10.0 "$plist"
plutil -insert MiniKeyUpdatePublicKey -string "$MINIKEY_UPDATE_PUBLIC_KEY" "$plist"
codesign --force --sign - --timestamp=none --options runtime MiniKey.app
zip=MiniKey-0.10.0-macOS-universal.zip
ditto -c -k --keepParent MiniKey.app "$zip"
shasum -a 256 "$zip" > SHA256SUMS
if ./sign generate | ./sign sign SHA256SUMS 2>/dev/null; then
    echo '签名工具接受了不匹配的密钥' >&2
    exit 1
fi
./sign sign SHA256SUMS < key
./tests "$tmp" "$MINIKEY_UPDATE_PUBLIC_KEY"
