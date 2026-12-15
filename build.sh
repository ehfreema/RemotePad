#!/bin/zsh
# Builds RemotePad.app. Usage: ./build.sh [--install]
# SIGN_IDENTITY overrides the signing identity ("-" = ad-hoc). By default the first code-signing
# identity is used, so Accessibility access survives rebuilds.
set -euo pipefail
cd "$(dirname "$0")"

APP=build/RemotePad.app
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Universal binary (Apple silicon + Intel).
for ARCH in arm64 x86_64; do
  clang -O2 -Wall -Wno-deprecated-declarations -target $ARCH-apple-macos13.0 -c Sources/remotepad.c -o build/remotepad-$ARCH.o
  swiftc -O -target $ARCH-apple-macos13.0 Sources/*.swift build/remotepad-$ARCH.o \
    -import-objc-header Sources/remotepad.h \
    -F/System/Library/PrivateFrameworks -framework MultitouchSupport \
    -framework ApplicationServices -framework IOKit -framework AppKit -framework ServiceManagement \
    -o build/RemotePad-$ARCH
done
lipo -create build/RemotePad-arm64 build/RemotePad-x86_64 -output "$APP/Contents/MacOS/RemotePad"

cp Info.plist "$APP/Contents/Info.plist"
# Absolute paths: actool mis-resolves relative ones.
ROOT=$PWD
xcrun actool "$ROOT/Resources/AppIcon.icon" --compile "$ROOT/$APP/Contents/Resources" --app-icon AppIcon \
  --platform macosx --target-device mac --minimum-deployment-target 13.0 \
  --output-partial-info-plist "$ROOT/build/icon-partial.plist" >/dev/null

IDENTITY=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk 'NR==1 && /\)/ {print $2}')}
codesign --force --sign "${IDENTITY:--}" "$APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  pkill -x RemotePad 2>/dev/null || true
  rm -rf ~/Applications/RemotePad.app
  cp -R "$APP" ~/Applications/
  open ~/Applications/RemotePad.app
  echo "Installed ~/Applications/RemotePad.app"
fi
