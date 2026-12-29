#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

# Builds the open-remote helper (Go: WebRTC transport for remote sessions) into
# the app as Contents/MacOS/open-remote. Without Go, copies .build/open-remote-darwin
# from the repository if present.
set -e
REPO="$SRCROOT/../../.."
OUT="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/open-remote"
# Build the separate socket-activated AWDL daemon alongside the transport.
AWDL="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/org.openremote.app.awdl"
mkdir -p "$(dirname "$AWDL")"
set --
for arch in ${ARCHS:-$(uname -m)}; do
  set -- "$@" -arch "$arch"
done
xcrun --sdk macosx clang "$@" -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-12.0}" \
  -Os -Wall -Wextra -Werror "$SRCROOT/Runner/awdl_helper.c" -o "$AWDL"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$AWDL"

GO="$(command -v go || true)"
for candidate in /opt/homebrew/bin/go /usr/local/go/bin/go /usr/local/bin/go; do
  if [ -z "$GO" ] && [ -x "$candidate" ]; then GO="$candidate"; fi
done
mkdir -p "$(dirname "$OUT")"
if [ -n "$GO" ]; then
  parts=""
  services=""
  for arch in ${ARCHS:-arm64}; do
    goarch="$arch"
    [ "$arch" = "x86_64" ] && goarch="amd64"
    (cd "$REPO" && env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      CGO_ENABLED=1 CC="$(xcrun --sdk macosx -f clang)" GOOS=darwin GOARCH="$goarch" "$GO" build -trimpath -ldflags="-s -w" \
      -o "$DERIVED_FILE_DIR/open-remote-$arch" ./cmd/open-remote)
    parts="$parts $DERIVED_FILE_DIR/open-remote-$arch"
    (cd "$REPO" && env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      CGO_ENABLED=1 CC="$(xcrun --sdk macosx -f clang)" GOOS=darwin GOARCH="$goarch" "$GO" build -trimpath -ldflags="-s -w" \
      -o "$DERIVED_FILE_DIR/openremote-pairing-$arch" ./cmd/openremote-pairing)
    services="$services $DERIVED_FILE_DIR/openremote-pairing-$arch"
  done
  lipo -create $parts -output "$OUT"
  # Xcode seals nested code before the final, pinned signing pass. Carry a
  # non-executable build resource until sign-macos can sign the helper itself.
  lipo -create $services -output "$DERIVED_FILE_DIR/openremote-pairing"
  resource="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/openremote-pairing.gz"
  mkdir -p "$(dirname "$resource")"
  /usr/bin/gzip -cn "$DERIVED_FILE_DIR/openremote-pairing" > "$resource"
  /bin/chmod 644 "$resource"
elif [ -f "$REPO/.build/open-remote-darwin" ]; then
  cp "$REPO/.build/open-remote-darwin" "$OUT"
else
  echo "warning: Go not found and no .build/open-remote-darwin: remote sessions are unavailable"
  exit 0
fi
chmod 755 "$OUT"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$OUT"
