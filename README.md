<p align="center"><img src="docs/icon.png" width="128" alt="RemotePad icon"></p>

# RemotePad

Use an Apple TV Siri Remote as a Mac trackpad and microphone input. Runs in the menu bar.

| Remote | Mac |
|---|---|
| Touch surface | Pointer, with the system trackpad acceleration and your Tracking Speed |
| Start on the pad's outer ring, roll around it | Scroll: top/bottom scrolls vertically, left/right horizontally; rotation sets the direction. Starting in the centre never scrolls. **Reverse Scrolling** in the menu flips it |
| Click the pad | Click (hold to drag, double-click works) |
| Ring up / down / left / right | Arrow keys (repeat when held) |
| Back | Right-click |
| TV | Mission Control |
| Power | Control Center |
| Siri | System Dictation: tap to start/stop, or hold to talk. With **Dictation (remote mic)** on in the menu, Dictation listens to the remote's own microphone |
| Volume, mute, play/pause | Handled by macOS |

Tested with the USB-C Siri Remote (3rd generation).

## Install

1. Download `RemotePad.zip` from [Releases](../../releases), unzip, and move `RemotePad.app` to Applications.
2. The app is not notarized: the first time, right-click it and choose **Open**, or run
   `xattr -dr com.apple.quarantine /Applications/RemotePad.app`.
3. Allow RemotePad in **System Settings › Privacy & Security › Accessibility** (the menu has a shortcut).
4. Pair the remote: hold **Back + Volume Up** for 5 seconds near the Mac, then connect it in **System Settings › Bluetooth**.

Dictation must be on in **System Settings › Keyboard › Dictation** for the Siri button to work.
Requires macOS 14 or later.

### Remote microphone

Hold the Siri button (right edge) and speak into the remote to activate dictation.

## Build

```sh
./build.sh            # build/RemotePad.app
./build.sh --install  # also copy to ~/Applications and launch
```

Requires the Xcode command line tools. RemotePad reads the touch surface through Apple's private
MultitouchSupport framework, so a future macOS update could break it.

## License

MIT
