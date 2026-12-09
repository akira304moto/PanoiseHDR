#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
VERIFY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/panorama-preview.XXXXXX")
trap 'rm -rf "$VERIFY_DIR"' EXIT
# 复用真实 AppModel，去掉应用入口，使用验证程序自己的 @main。
sed '/^@main$/d' Sources/App.swift > "$VERIFY_DIR/App.swift"
sources=()
for source in Sources/*.swift; do
  if [[ "$source" != "Sources/App.swift" ]]; then sources+=("$source"); fi
done
swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos15.0" "${sources[@]}" \
  "$VERIFY_DIR/App.swift" Tools/VerifyPreview.swift -o "$VERIFY_DIR/verify-preview"
"$VERIFY_DIR/verify-preview"
