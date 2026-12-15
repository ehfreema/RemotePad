#!/bin/zsh
# Installs the RemotePad privileged helper (legacy launchd daemon) and the
# "Siri Remote" virtual microphone driver. Run as root via:
#   do shell script "'install-helper.sh' '<path-to-RemotePad.app>'" with administrator privileges
# Ad-hoc builds cannot use SMAppService.daemon, hence this path.
set -eu
APP="${1:?usage: install-helper.sh <RemotePad.app path>}"
HELPER_SRC="$APP/Contents/MacOS/RemotePadHelper"
DRIVER_SRC="$APP/Contents/Resources/RemotePadMic.driver"
PH_DIR="/Library/PrivilegedHelperTools"
PH="$PH_DIR/local.remotepad.helper"
PLIST="/Library/LaunchDaemons/local.remotepad.helper.plist"
DST="/Library/Audio/Plug-Ins/HAL/RemotePadMic.driver"

mkdir -p "$PH_DIR" "$(dirname "$DST")"
# Stop any running copy first: overwriting a running executable gets it SIGKILLed by AMFI.
launchctl bootout system/local.remotepad.helper 2>/dev/null || true
cp "$HELPER_SRC" "$PH"
chown root:wheel "$PH"
chmod 755 "$PH"

cat > "$PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.remotepad.helper</string>
  <key>ProgramArguments</key>
  <array><string>/Library/PrivilegedHelperTools/local.remotepad.helper</string></array>
  <key>MachServices</key>
  <dict><key>local.remotepad.helper</key><true/></dict>
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
EOF
chown root:wheel "$PLIST"
chmod 644 "$PLIST"

launchctl bootout system/local.remotepad.helper 2>/dev/null || true
launchctl bootstrap system "$PLIST"

rm -rf "$DST"
cp -R "$DRIVER_SRC" "$DST"
chown -R root:wheel "$DST"
killall coreaudiod 2>/dev/null || true
echo "RemotePad helper and Siri Remote mic driver installed."
