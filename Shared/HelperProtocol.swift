import Foundation

/// Mach service of the privileged helper (launch daemon registered with SMAppService.daemon).
let kHelperMachService = "local.remotepad.helper"
/// Name of the launchd plist inside Contents/Library/LaunchDaemons.
let kHelperPlistName = "local.remotepad.helper.plist"

/// App -> helper (runs as root).
@objc protocol RemotePadHelperProtocol {
  /// Siri pressed: start capturing the remote's voice. Reply true once capture is live.
  func arm(withReply reply: @escaping (Bool) -> Void)
  /// Siri released: stop after a short grace period for trailing packets, then fully revert.
  func disarm()
  /// Helper build number, to detect a stale installed helper.
  func version(withReply reply: @escaping (Int) -> Void)
  /// Copy the bundled "Siri Remote" virtual-mic driver (from the app bundle at
  /// bundlePath) into /Library/Audio/Plug-Ins/HAL and restart coreaudiod so it loads.
  /// Reply true on success.
  func installDriver(fromBundlePath bundlePath: String, withReply reply: @escaping (Bool) -> Void)
}

/// Helper -> app (exported by the app on the same connection).
@objc protocol RemotePadHelperClientProtocol {
  /// Raw Opus packets (TOC byte first), in order, as they arrive (CELT wideband, 20 ms, 16 kHz mono).
  func voicePackets(_ packets: [Data])
  /// The capture for the current arm() has ended (disarmed, timed out, or failed).
  func voiceEnded()
}

let kHelperVersion = 3
