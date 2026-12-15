import AppKit
import ApplicationServices
import AVFoundation
import CoreAudio
import CryptoKit
import Security
import ServiceManagement

/// Local debug log for the microphone path (~/Library/Logs/RemotePad/mic.log).
func micLog(_ message: String) {
  let dir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/RemotePad", isDirectory: true)
  try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let url = dir.appendingPathComponent("mic.log")
  let line = "\(Date()) \(message)\n"
  if let h = try? FileHandle(forWritingTo: url) {
    h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
  } else {
    try? line.write(to: url, atomically: true, encoding: .utf8)
  }
}

// MARK: - Helper connection

/// Receives helper -> app messages (arbitrary XPC queue) and forwards them, in order, to the main queue.
private final class HelperClient: NSObject, RemotePadHelperClientProtocol {
  weak var link: HelperLink?
  func voicePackets(_ packets: [Data]) {
    DispatchQueue.main.async { [weak self] in self?.link?.onPackets?(packets) }
  }
  func voiceEnded() {
    DispatchQueue.main.async { [weak self] in self?.link?.onEnded?() }
  }
}

/// XPC link to the privileged helper (launch daemon). Connects lazily, reconnects after invalidation.
@MainActor final class HelperLink {
  static let daemon = SMAppService.daemon(plistName: kHelperPlistName)

  var onPackets: (([Data]) -> Void)?
  var onEnded: (() -> Void)?
  /// Connection interrupted or invalidated (any capture in progress is over).
  var onLost: (() -> Void)?
  /// Helper answered the version probe: true if present with a matching version
  /// (SMAppService-registered or legacy-installed), false if missing/stale.
  var onVersionOK: ((Bool) -> Void)?

  private var connection: NSXPCConnection?
  private let client = HelperClient()
  private var reregistered = false

  init() { client.link = self }

  private func connect() -> NSXPCConnection {
    if let c = connection { return c }
    let c = NSXPCConnection(machServiceName: kHelperMachService, options: .privileged)
    c.remoteObjectInterface = NSXPCInterface(with: RemotePadHelperProtocol.self)
    c.exportedInterface = NSXPCInterface(with: RemotePadHelperClientProtocol.self)
    c.exportedObject = client
    c.setCodeSigningRequirement(Self.helperRequirement)
    c.interruptionHandler = { [weak self] in
      DispatchQueue.main.async { self?.onLost?() }
    }
    c.invalidationHandler = { [weak self, weak c] in
      DispatchQueue.main.async {
        guard let self else { return }
        if self.connection === c { self.connection = nil }
        self.onLost?()
      }
    }
    connection = c
    c.resume()
    checkVersion(c)
    return c
  }

  private func proxy(_ failure: @escaping () -> Void) -> RemotePadHelperProtocol? {
    connect().remoteObjectProxyWithErrorHandler { error in
      NSLog("RemotePad: helper: \(error)")
      DispatchQueue.main.async { failure() }
    } as? RemotePadHelperProtocol
  }

  /// Opens the connection early so a stale helper is replaced before the first press.
  func warmUp() { _ = connect() }

  func arm(_ reply: @escaping (Bool) -> Void) {
    var replied = false
    let once: (Bool) -> Void = { ok in
      DispatchQueue.main.async {
        guard !replied else { return }
        replied = true
        reply(ok)
      }
    }
    guard let p = proxy({ once(false) }) else { return once(false) }
    p.arm(withReply: once)
  }

  func disarm() { proxy({})?.disarm() }

  func installDriver(_ reply: @escaping (Bool) -> Void) {
    var replied = false
    let once: (Bool) -> Void = { ok in
      DispatchQueue.main.async {
        guard !replied else { return }
        replied = true
        reply(ok)
      }
    }
    guard let p = proxy({ once(false) }) else { return once(false) }
    p.installDriver(fromBundlePath: Bundle.main.bundlePath, withReply: once)
  }

  func invalidate() {
    connection?.invalidate()
    connection = nil
  }

  private func checkVersion(_ c: NSXPCConnection) {
    let p = c.remoteObjectProxyWithErrorHandler { _ in
      DispatchQueue.main.async { [weak self] in self?.onVersionOK?(false) }
    } as? RemotePadHelperProtocol
    p?.version { [weak self] v in
      DispatchQueue.main.async {
        guard let self else { return }
        if v == kHelperVersion { self.onVersionOK?(true) }
        else { self.onVersionOK?(false); self.reregister() }
      }
    }
  }

  /// The installed helper is from another build: replace it.
  private func reregister() {
    guard !reregistered else { return }
    reregistered = true
    NSLog("RemotePad: helper version mismatch, re-registering")
    invalidate()
    Self.daemon.unregister { error in
      if let error { NSLog("RemotePad: helper unregister: \(error)") }
      DispatchQueue.main.async {
        do { try HelperLink.daemon.register() } catch { NSLog("RemotePad: helper register: \(error)") }
      }
    }
  }

  /// The helper must be signed with our identifier and by the same team (or certificate) as this app.
  private static let helperRequirement: String = {
    var req = "identifier \"\(kHelperMachService)\""
    var code: SecCode?
    var staticCode: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any] else { return req }
    if let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty {
      req = "anchor apple generic and \(req) and certificate leaf[subject.OU] = \"\(team)\""
    } else if let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
      // Code requirements identify a certificate by its SHA-1 hash.
      let hash = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
      req += " and certificate leaf = H\"\(hash.map { String(format: "%02X", $0) }.joined())\""
    }
    return req
  }()
}

// MARK: - Dictation controller

/// Selector-based distributed-notification sink with deliverImmediately suspension
/// behaviour. The block-based addObserver API defaults to .coalesce, which defers
/// delivery to background apps indefinitely — Dictation's started/stopped posts
/// (deliverImmediately: false) then never arrive while another app is frontmost.
final class DistObs: NSObject {
  var onStarted: (() -> Void)?
  var onStopped: (() -> Void)?
  var onAny: ((String) -> Void)?

  @objc func started(_ note: Notification) {
    onAny?(note.name.rawValue)
    DispatchQueue.main.async { [weak self] in self?.onStarted?() }
  }
  @objc func stopped(_ note: Notification) {
    onAny?(note.name.rawValue)
    DispatchQueue.main.async { [weak self] in self?.onStopped?() }
  }
  @objc func any(_ note: Notification) { onAny?(note.name.rawValue) }
}

/// Streams decoded remote voice (48 kHz float32) into the "Siri Remote" virtual
/// microphone's shared-memory ring buffer (see Driver/vmic_shared.h).
final class VMicFeeder {
  private var ring: UnsafeMutableRawPointer?
  private let decoder: OpusDecoder?
  private let upsampler: PCMConverter?
  private(set) var fedFrames = 0

  init() {
    decoder = OpusDecoder()
    let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)
    upsampler = out.flatMap { PCMConverter(from: kVoiceFormat, to: $0) }
    if upsampler == nil { micLog("vmic upsampler unavailable") }
  }

  func begin() {
    if ring == nil { ring = rp_vmic_open() }
    guard ring != nil else { micLog("vmic open FAILED"); return }
    fedFrames = 0
    rp_vmic_begin(ring)
  }

  func end() { if let ring { rp_vmic_end(ring) } }

  /// Appends silence so Dictation's input ends on silence (not mid-word) even if
  /// its reader is running behind the ring.
  func feedSilence(seconds: Double) {
    guard let ring else { return }
    let zeros = [Float](repeating: 0, count: Int(seconds * 48000))
    zeros.withUnsafeBufferPointer { rp_vmic_write(ring, $0.baseAddress, UInt32($0.count)) }
    fedFrames += zeros.count
  }

  func feed(_ packet: Data) {
    guard let ring, let decoder, let upsampler, let pcm = decoder.decode(packet),
          let up = upsampler.convert(pcm), let ch = up.floatChannelData else { return }
    rp_vmic_write(ring, ch[0], UInt32(up.frameLength))
    fedFrames += Int(up.frameLength)
  }
}

/// Push-to-talk through *system* Dictation, listening to the remote's microphone
/// via the "Siri Remote" virtual device. Main actor only.
@MainActor final class Dictation {
  static let shared = Dictation()

  /// Status item feedback: true while a press is being captured.
  var onListening: ((Bool) -> Void)?

  private let helper = HelperLink()
  private let feeder = VMicFeeder()
  private var streaming = false
  private var startedListening = false
  private var tappedStart = false
  private var released = false
  private var stopTapped = false
  private var savedPref: (id: String?, name: String?)?
  private var restoreItem: DispatchWorkItem?
  private var distObs: DistObs?
  /// A current-version helper answered the XPC version probe (either install path).
  private(set) var helperReachable = false
  private var retriedRegister = false

  private static let vmicUID = "local.remotepad.vmic.device"
  private static let vmicName = "Siri Remote"
  private static let prefDomain = "com.apple.speech.recognition.AppleSpeechRecognition.prefs" as CFString

  private init() {
    helper.onPackets = { [weak self] in self?.packets($0) }
    helper.onEnded = { [weak self] in self?.finish() }
    helper.onLost = { [weak self] in self?.finish() }
    helper.onVersionOK = { [weak self] ok in
      guard let self else { return }
      self.helperReachable = ok
      micLog("helper reachable=\(ok)")
      // Approved in Login Items but the job isn't loaded (e.g. externally stopped):
      // re-register once to get smd to submit it, then re-probe.
      if !ok, !self.retriedRegister, HelperLink.daemon.status == .enabled {
        self.retriedRegister = true
        do { try HelperLink.daemon.register() } catch { micLog("re-register failed: \(error)") }
        self.helper.warmUp()
      }
    }
    // Selector-based registration with deliverImmediately: the block API defaults to
    // .coalesce suspension, which defers these posts indefinitely while another app
    // is frontmost (the usual case while dictating into a text field).
    let c = DistributedNotificationCenter.default()
    let obs = DistObs()
    distObs = obs
    obs.onAny = { name in micLog("notif \(name)") }
    obs.onStarted = { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.startedListening = true
        // Late start after the button was released: stop it immediately.
        if self.released, self.tappedStart, !self.stopTapped {
          self.stopTapped = true
          micLog("late start: immediate stop tap")
          self.tapDictationKey()
        }
      }
    }
    obs.onStopped = { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.startedListening = false
        self.tappedStart = false
        self.stopTapped = false
        self.restorePrefSoon()
      }
    }
    c.addObserver(obs, selector: #selector(DistObs.started(_:)),
                  name: .init("DictationIMNotificationStartedListening"), object: nil, suspensionBehavior: .deliverImmediately)
    c.addObserver(obs, selector: #selector(DistObs.stopped(_:)),
                  name: .init("DictationIMNotificationStoppedListening"), object: nil, suspensionBehavior: .deliverImmediately)
    for name in ["DictationIMNotificationWillStartListening", "DictationIMNotificationDidEnterDictationMode",
                 "DictationIMNotificationListeningStateChanged"] {
      c.addObserver(obs, selector: #selector(DistObs.any(_:)),
                    name: .init(name), object: nil, suspensionBehavior: .deliverImmediately)
    }
  }

  var enabled: Bool {
    get { UserDefaults.standard.bool(forKey: "dictation") }
    set { UserDefaults.standard.set(newValue, forKey: "dictation") }
  }

  /// Enabled but the helper still needs to be allowed in Login Items.
  var needsApproval: Bool { enabled && HelperLink.daemon.status == .requiresApproval }

  /// The "Siri Remote" virtual microphone driver is installed and visible to CoreAudio.
  var driverInstalled: Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return false }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var devices = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr else { return false }
    for d in devices {
      var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      var uid: CFString?
      var sz = UInt32(MemoryLayout<CFString?>.size)
      if AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &uid) == noErr, (uid as String?) == Self.vmicUID { return true }
    }
    return false
  }

  /// Installs the bundled virtual-mic driver via the helper (brief audio restart).
  func installDriver(_ reply: @escaping (Bool) -> Void) {
    guard HelperLink.daemon.status == .enabled || helperReachable else {
      micLog("installDriver ignored: helper not reachable"); return reply(false)
    }
    helper.installDriver(reply)
  }

  /// Call at launch.
  func start() {
    // Recover a mic preference left pointing at the virtual device by a killed session.
    if (CFPreferencesCopyAppValue("DictationIMMicrophoneIdentifier" as CFString, Self.prefDomain) as? String) == Self.vmicUID {
      writePref(id: nil, name: nil)
      micLog("cleaned stale vmic mic pref at launch")
    }
    guard enabled else { return }
    ensureRegistered()
    helper.warmUp()  // probes SMAppService and legacy installs alike
  }

  /// Enabled, but no current-version helper is reachable: offer the admin install.
  var needsInstall: Bool {
    enabled && !helperReachable && HelperLink.daemon.status != .enabled
  }

  /// Ad-hoc signed (public download): SMAppService.daemon registration is refused,
  /// so the helper must be installed via the admin script instead. Team-signed
  /// (source) builds use SMAppService + Login Items approval.
  var isAdHocSigned: Bool {
    var code: SecCode?
    var staticCode: SecStaticCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return true }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any] else { return true }
    let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
    return team == nil || team!.isEmpty
  }

  /// One-click admin install (for ad-hoc builds, where SMAppService.daemon is refused):
  /// runs the bundled install-helper.sh via `do shell script with administrator privileges`,
  /// which installs the helper as a legacy launchd daemon and the virtual-mic driver.
  func installAllViaAdmin(_ completion: @escaping (Bool) -> Void) {
    guard let scriptPath = Bundle.main.path(forResource: "install-helper", ofType: "sh") else {
      micLog("admin install: script missing from bundle"); return completion(false)
    }
    func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let shellCmd = "\(shellQuote(scriptPath)) \(shellQuote(Bundle.main.bundlePath))"
    let literal = shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let source = "do shell script \"\(literal)\" with administrator privileges"
    micLog("admin install starting")
    DispatchQueue.global(qos: .userInitiated).async {
      var error: NSDictionary?
      NSAppleScript(source: source)?.executeAndReturnError(&error)
      let ok = error == nil
      micLog("admin install ok=\(ok) error=\(String(describing: error))")
      DispatchQueue.main.async {
        if ok { self.helper.warmUp() }
        completion(ok)
      }
    }
  }

  /// Registers the helper again if its registration was lost (failed re-register, moved bundle).
  private func ensureRegistered() {
    let daemon = HelperLink.daemon
    guard daemon.status == .notRegistered || daemon.status == .notFound else { return }
    do { try daemon.register() } catch { NSLog("RemotePad: helper register: \(error)") }
  }

  /// Menu toggle. Returns an error to show, if any.
  func setEnabled(_ on: Bool) -> Error? {
    let daemon = HelperLink.daemon
    if on {
      do { try daemon.register() } catch {
        if daemon.status != .requiresApproval && daemon.status != .enabled { return error }
      }
      enabled = true
      retriedRegister = false
      if daemon.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    } else {
      enabled = false
      helper.invalidate()
      daemon.unregister { error in if let error { NSLog("RemotePad: helper unregister: \(error)") } }
    }
    return nil
  }

  // MARK: Siri button

  func siri(_ down: Bool) {
    if down { preArm(); confirmHold() } else { siriUp() }
  }

  private var armed = false
  private var confirmed = false

  /// Siri went down: start capturing the remote's voice at once. Dictation itself
  /// starts at confirmHold(); the virtual mic's pre-roll replays what was said meanwhile.
  func preArm() {
    micLog("siri DOWN")
    guard enabled else { return }
    guard HelperLink.daemon.status == .enabled || helperReachable else {
      micLog("siri down ignored: helper not reachable"); return ensureRegistered()
    }
    guard !streaming else { return }
    restoreItem?.cancel(); restoreItem = nil
    feeder.begin()
    streaming = true
    armed = false
    confirmed = false
    tappedStart = false
    released = false
    stopTapped = false
    helper.arm { [weak self] ok in
      guard let self else { return }
      micLog("arm reply ok=\(ok)")
      guard self.streaming else { return }
      if !ok { self.finish(); return }
      self.armed = true
      if self.confirmed, !self.tappedStart { self.startDictation() }
    }
  }

  /// The press turned out to be a hold: start Dictation.
  func confirmHold() {
    guard streaming, !confirmed else { return }
    confirmed = true
    saveAndSetPref()
    onListening?(true)
    if armed { startDictation() }
  }

  /// The press was a tap: throw the capture away.
  func cancelTap() {
    guard streaming, !confirmed else { return }
    micLog("tap: capture cancelled")
    streaming = false
    helper.disarm()
    feeder.end()
  }

  private func startDictation() {
    tappedStart = true
    tapDictationKey()
  }

  private func siriUp() {
    micLog("siri UP")
    guard streaming else { return }
    released = true
    helper.disarm()  // grace period keeps trailing packets flowing; onEnded finishes
    // Stop Dictation after a drain: the helper delivers trailing packets for
    // ~0.6 s after release, and the virtual-mic reader lags real time by its
    // start latency — tap-stop too early and Dictation finalizes before the
    // last word reaches it. Polling until it reports listening (Started
    // observer covers late starts).
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
      self?.stopDictationWhenStarted(attempts: 40)
    }
  }

  private func packets(_ packets: [Data]) {
    guard streaming else { return }
    for p in packets { feeder.feed(p) }
  }

  private func finish() {
    guard streaming else { return }
    streaming = false
    feeder.feedSilence(seconds: 1.0)
    feeder.end()
    micLog("finish tappedStart=\(tappedStart) startedListening=\(startedListening) fedFrames=\(feeder.fedFrames)")
    if tappedStart && !stopTapped { stopDictationWhenStarted(attempts: 40) }
    onListening?(false)
    restorePrefSoon()
  }

  /// The Dictation key toggles: only tap to stop once Dictation is actually listening.
  private func stopDictationWhenStarted(attempts: Int) {
    guard tappedStart, !stopTapped else { return }
    if startedListening {
      stopTapped = true
      micLog("stop tap sent")
      tapDictationKey()
      return
    }
    guard attempts > 0 else { micLog("stop tap skipped: dictation never started"); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
      self?.stopDictationWhenStarted(attempts: attempts - 1)
    }
  }

  private func tapDictationKey() {
    func key(_ down: Bool) {
      let e = CGEvent(keyboardEventSource: nil, virtualKey: 176, keyDown: down)
      e?.flags = .maskSecondaryFn
      e?.post(tap: .cghidEventTap)
    }
    key(true)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { key(false) }
  }

  // MARK: Dictation microphone preference

  private func saveAndSetPref() {
    if savedPref == nil {
      let sid = CFPreferencesCopyAppValue("DictationIMMicrophoneIdentifier" as CFString, Self.prefDomain) as? String
      savedPref = (sid == Self.vmicUID ? nil : sid,
                   CFPreferencesCopyAppValue("DictationIMMicrophoneName" as CFString, Self.prefDomain) as? String)
    }
    writePref(id: Self.vmicUID, name: Self.vmicName)
    micLog("mic pref -> \(Self.vmicUID) (saved: \(savedPref?.id ?? "Automatic"))")
  }

  private func writePref(id: String?, name: String?) {
    CFPreferencesSetAppValue("DictationIMMicrophoneIdentifier" as CFString, id as CFString?, Self.prefDomain)
    CFPreferencesSetAppValue("DictationIMMicrophoneName" as CFString, name as CFString?, Self.prefDomain)
    CFPreferencesAppSynchronize(Self.prefDomain)
    DistributedNotificationCenter.default().postNotificationName(
      NSNotification.Name("DictationIMNotificationMicrophoneChanged"), object: nil, userInfo: nil, deliverImmediately: true)
  }

  private func restorePref() {
    guard let s = savedPref else { return }
    savedPref = nil
    writePref(id: s.id, name: s.name)
    micLog("mic pref restored -> \(s.id ?? "Automatic")")
  }

  private func restorePrefSoon() {
    restoreItem?.cancel()
    let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.restorePref() } }
    restoreItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
  }
}

