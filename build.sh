#!/bin/zsh
# Builds RemotePad.app. Usage: ./build.sh [--install]
# SIGN_IDENTITY overrides the signing identity ("-" = ad-hoc). By default the first code-signing
# identity is used, so Accessibility access survives rebuilds.
set -euo pipefail
cd "$(dirname "$0")"

APP=build/RemotePad.app
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchDaemons"

# Universal binaries (Apple silicon + Intel). macOS 14+: Opus decode via AVAudioConverter.
for ARCH in arm64 x86_64; do
  clang -O2 -Wall -Wno-deprecated-declarations -target $ARCH-apple-macos14.0 -c Sources/remotepad.c -o build/remotepad-$ARCH.o
  clang -O2 -Wall -target $ARCH-apple-macos14.0 -c Sources/vmic_feeder.c -o build/vmic-$ARCH.o
  swiftc -O -target $ARCH-apple-macos14.0 Sources/*.swift Shared/*.swift build/remotepad-$ARCH.o build/vmic-$ARCH.o \
    -import-objc-header Sources/remotepad.h \
    -F/System/Library/PrivateFrameworks -framework MultitouchSupport \
    -framework ApplicationServices -framework IOKit -framework AppKit -framework ServiceManagement \
    -framework AVFoundation -framework Speech -framework Security -framework NaturalLanguage \
    -framework CryptoKit -framework AudioToolbox \
    -o build/RemotePad-$ARCH
  swiftc -O -target $ARCH-apple-macos14.0 Helper/*.swift Shared/*.swift \
    -framework Security -framework CryptoKit \
    -o build/RemotePadHelper-$ARCH
done
lipo -create build/RemotePad-arm64 build/RemotePad-x86_64 -output "$APP/Contents/MacOS/RemotePad"
lipo -create build/RemotePadHelper-arm64 build/RemotePadHelper-x86_64 -output "$APP/Contents/MacOS/RemotePadHelper"
cp Helper/local.remotepad.helper.plist "$APP/Contents/Library/LaunchDaemons/"

# Virtual microphone driver ("Siri Remote"); installed into /Library/Audio/Plug-Ins/HAL on demand.
mkdir -p "$APP/Contents/Resources/RemotePadMic.driver/Contents/MacOS"
clang -O2 -Wall -Wno-unused-parameter -mmacosx-version-min=14.0 -arch arm64 -arch x86_64 \
  -bundle -fvisibility=hidden -o "$APP/Contents/Resources/RemotePadMic.driver/Contents/MacOS/RemotePadMic" \
  Driver/RemotePadMic.c -framework CoreAudio -framework CoreFoundation
cp Driver/Info.plist "$APP/Contents/Resources/RemotePadMic.driver/Contents/Info.plist"
cp Resources/install-helper.sh "$APP/Contents/Resources/install-helper.sh"
chmod 755 "$APP/Contents/Resources/install-helper.sh"

cp Info.plist "$APP/Contents/Info.plist"
# Absolute paths: actool mis-resolves relative ones.
ROOT=$PWD
xcrun actool "$ROOT/Resources/AppIcon.icon" --compile "$ROOT/$APP/Contents/Resources" --app-icon AppIcon \
  --platform macosx --target-device mac --minimum-deployment-target 14.0 \
  --output-partial-info-plist "$ROOT/build/icon-partial.plist" >/dev/null

IDENTITY=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk 'NR==1 && /\)/ {print $2}')}
# Hardened runtime: the helper refuses clients without it. Sign the helper first, then the app.
codesign --force --options runtime --identifier local.remotepad.helper --sign "${IDENTITY:--}" "$APP/Contents/MacOS/RemotePadHelper"
codesign --force --sign "${IDENTITY:--}" "$APP/Contents/Resources/RemotePadMic.driver"
codesign --force --options runtime --sign "${IDENTITY:--}" "$APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  pkill -x RemotePad 2>/dev/null || true
  rm -rf ~/Applications/RemotePad.app
  cp -R "$APP" ~/Applications/
  open ~/Applications/RemotePad.app
  echo "Installed ~/Applications/RemotePad.app"
fi
