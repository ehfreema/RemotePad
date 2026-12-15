import Foundation

/// Arm/disarm state machine. Everything runs on `queue`.
final class Controller {
  static let grace: TimeInterval = 0.6
  static let watchdog: TimeInterval = 60
  static let pollInterval: DispatchTimeInterval = .milliseconds(20)

  let queue = DispatchQueue(label: "local.remotepad.helper", qos: .userInteractive)

  private var state: ArmState?
  private var tailer: TraceTailer?
  private var timer: DispatchSourceTimer?
  private var owner: ObjectIdentifier?
  private var client: RemotePadHelperClientProtocol?
  private var graceItem: DispatchWorkItem?
  private var watchdogItem: DispatchWorkItem?
  /// A reverted session whose trace files may still need deleting.
  private var pendingSweep: ArmState?
  private var sweepItem: DispatchWorkItem?
  /// A session whose preferences could not be restored yet (its state file is kept).
  private var pendingRestore: ArmState?
  private var restoreItem: DispatchWorkItem?

  /// Total packets sent to clients (for --capture).
  private(set) var sent = 0
  var stats: VoiceExtractor.Stats? { tailer?.extractor.stats }
  private(set) var lastStats: VoiceExtractor.Stats?

  // MARK: Client entry points (call on any thread)

  func arm(owner id: ObjectIdentifier, client c: RemotePadHelperClientProtocol, reply: @escaping (Bool) -> Void) {
    queue.async { reply(self.armLocked(owner: id, client: c)) }
  }

  func disarm(owner id: ObjectIdentifier) {
    queue.async {
      guard self.state != nil, self.owner == id, self.graceItem == nil else { return }
      let item = DispatchWorkItem { self.finish(notify: true) }
      self.graceItem = item
      self.queue.asyncAfter(deadline: .now() + Self.grace, execute: item)
    }
  }

  func installDriver(bundlePath: String, _ reply: @escaping (Bool) -> Void) {
    queue.async { reply(self.installDriverLocked(bundlePath: bundlePath)) }
  }

  private func installDriverLocked(bundlePath: String) -> Bool {
    let src = (bundlePath as NSString).appendingPathComponent("Contents/Resources/RemotePadMic.driver")
    let dst = "/Library/Audio/Plug-Ins/HAL/RemotePadMic.driver"
    let fm = FileManager.default
    guard fm.fileExists(atPath: src) else { log("installDriver: bundled driver missing at \(src)"); return false }
    try? fm.removeItem(atPath: dst)
    do { try fm.copyItem(atPath: src, toPath: dst) } catch {
      log("installDriver: copy failed \(error)"); return false
    }
    func run(_ launchPath: String, _ args: [String]) -> Bool {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: launchPath); p.arguments = args
      do { try p.run() } catch { return false }
      p.waitUntilExit()
      return p.terminationStatus == 0
    }
    guard run("/usr/bin/chown", ["-R", "root:wheel", dst]) else {
      log("installDriver: chown failed"); return false
    }
    _ = run("/usr/bin/killall", ["coreaudiod"])
    log("installDriver: installed to \(dst)")
    return true
  }

  func clientGone(_ id: ObjectIdentifier) {
    queue.async {
      guard self.owner == id else { return }
      self.client = nil
      self.finish(notify: false)
    }
  }

  /// Crash recovery: revert whatever a previous instance left armed.
  func recover() {
    queue.sync {
      guard let s = ArmState.load() else { return }
      log("recovering from an armed state")
      revert(s)
    }
  }

  /// SIGTERM/SIGINT: revert synchronously, then the caller exits. If the preferences cannot be
  /// restored, the state file stays for recovery at the next launch.
  func shutdown() {
    queue.sync {
      finish(notify: true)
      if let s = pendingRestore { revert(s) }
      if let s = pendingSweep {
        sweepItem?.cancel(); sweepItem = nil
        waitUntilTraceIdle(s)
        s.sweep()
        pendingSweep = nil
        ArmState.remove()
      }
    }
  }

  // MARK: Arming

  private func armLocked(owner id: ObjectIdentifier, client c: RemotePadHelperClientProtocol) -> Bool {
    if owner != id, let old = client { old.voiceEnded() }  // takeover
    owner = id
    client = c

    if state != nil {  // re-pressed during the grace period: same capture, same watchdog
      graceItem?.cancel(); graceItem = nil
      return true
    }
    if let p = pendingRestore {
      revert(p)
      guard pendingRestore == nil else { log("previous preferences not restored yet"); fail(); return false }
    }

    let now = Date().timeIntervalSince1970
    let prevHCI = readPref(Trace.hciKey, Trace.debugDomain)
    let prevHID = readPref(Trace.hidKey, Trace.btDomain)
    let configured = tracingConfigured(effectivePref(Trace.hciKey, Trace.debugDomain))
    let files = listTraceFiles()
    // Someone else's tracing: configured in any preference layer bluetoothd reads, or being written
    // right now (our own previous session's file aside).
    let foreign = configured
      || pendingSweep == nil && files.contains { $0.name == "bluetoothd-hci-latest.pklg" && now - $0.mtime < 2 }
    // Never raise the detail of traces we will not delete: use them only if already voice-capable.
    if foreign && !voiceTracingEffective() {
      log("HCI tracing is in use by someone else without voice/HID detail; not arming")
      fail()
      return false
    }

    // Session ownership. If the previous session's files are not swept yet, continue it.
    var s: ArmState
    if let p = pendingSweep {
      sweepItem?.cancel(); sweepItem = nil
      p.sweep()
      pendingSweep = nil
      s = ArmState(prevHCI: prevHCI, prevHID: prevHID, changedPrefs: !foreign,
                   ownsTracing: p.ownsTracing && !foreign, armTime: p.armTime, preInodes: p.preInodes)
    } else {
      s = ArmState(prevHCI: prevHCI, prevHID: prevHID, changedPrefs: !foreign, ownsTracing: !foreign,
                   armTime: now, preInodes: Set(files.map(\.ino)))
    }

    guard s.save() else { log("cannot write state file"); fail(); return false }
    state = s

    let before = fileInfo(Trace.latest)
    if s.changedPrefs {
      var hci = (prevHCI as? [String: Any]) ?? [:]
      hci["HCIFileTraces"] = true
      hci["RawAudioTrace"] = true
      let ok = writePref(Trace.hciKey, hci, Trace.debugDomain) && writePref(Trace.hidKey, true, Trace.btDomain)
      // A higher-priority layer (root's own domain, a profile) may override what we wrote.
      guard ok, voiceTracingEffective() else { log("arming failed: preferences not effective"); fail(); return false }
      guard signalBluetoothd() else { log("arming failed"); fail(); return false }
    }

    // Wait up to 1 s for bluetoothd to (re)start the trace.
    var current = fileInfo(Trace.latest)
    let deadline = Date().addingTimeInterval(1)
    while Date() < deadline {
      if let cur = current {
        if !s.changedPrefs { break }
        if let b = before {
          if cur.ino != b.ino || cur.size != b.size || cur.mtime != b.mtime { break }
        } else { break }
      }
      usleep(5_000)
      current = fileInfo(Trace.latest)
    }
    guard let cur = current else { log("no trace file"); fail(); return false }

    // Start at the end of a file that was already being written; at 0 of a new or truncated one.
    var start: (ino: UInt64, offset: Int64)?
    if let b = before, b.ino == cur.ino, cur.size >= b.size { start = (b.ino, b.size) }
    let t = TraceTailer(path: Trace.latest, start: start)
    tailer = t
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: Self.pollInterval, leeway: .milliseconds(2))
    timer.setEventHandler { [weak self] in self?.pump() }
    timer.resume()
    self.timer = timer
    startWatchdog()
    log("armed")
    return true
  }

  private func fail() {
    finish(notify: true)
  }

  private func startWatchdog() {
    watchdogItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      log("watchdog")
      self?.finish(notify: true)
    }
    watchdogItem = item
    queue.asyncAfter(deadline: .now() + Self.watchdog, execute: item)
  }

  private func pump() {
    guard let t = tailer else { return }
    let packets = t.poll()
    if !packets.isEmpty {
      sent += packets.count
      client?.voicePackets(packets)
    }
  }

  // MARK: Disarming

  /// Flush, revert prefs, tell the client, then delete our trace files once bluetoothd stopped writing.
  private func finish(notify: Bool) {
    graceItem?.cancel(); graceItem = nil
    watchdogItem?.cancel(); watchdogItem = nil
    timer?.cancel(); timer = nil
    if notify { pump() }
    lastStats = tailer?.extractor.stats ?? lastStats
    if let t = tailer { log("finish \(describe(t.extractor.stats)) sentTotal=\(sent)") }
    tailer?.close()
    tailer = nil

    let c = client
    client = nil
    owner = nil
    if let s = state {
      state = nil
      revert(s)
      log("disarmed")
    }
    if notify { c?.voiceEnded() }
  }

  /// Restore the preferences, stop the trace, then delete our files. Until the preferences read back
  /// as restored, nothing else happens: the state file stays and the restore is retried every 5 s.
  private func revert(_ s: ArmState) {
    restoreItem?.cancel(); restoreItem = nil
    guard s.restorePrefs() else {
      log("cannot restore preferences; retrying")
      pendingRestore = s
      let item = DispatchWorkItem { [weak self] in
        guard let self, let p = self.pendingRestore else { return }
        self.revert(p)
      }
      restoreItem = item
      queue.asyncAfter(deadline: .now() + 5, execute: item)
      return
    }
    pendingRestore = nil
    if s.changedPrefs { signalBluetoothd() }
    if s.ownsTracing { scheduleSweep(s) } else { ArmState.remove() }
  }

  /// Sweep when the trace file stops growing (max 1.5 s), then once more 2 s later for stragglers.
  private func scheduleSweep(_ s: ArmState) {
    pendingSweep = s
    var last = fileInfo(Trace.latest)?.size
    var stable = 0
    var ticks = 0
    func tick() {
      guard pendingSweep != nil else { return }
      ticks += 1
      let size = fileInfo(Trace.latest)?.size
      stable = size == last ? stable + 1 : 0
      last = size
      if size == nil || stable >= 3 || ticks >= 30 {
        s.sweep()
        scheduleSecondSweep(s)
        return
      }
      let item = DispatchWorkItem { tick() }
      sweepItem = item
      queue.asyncAfter(deadline: .now() + 0.05, execute: item)
    }
    let item = DispatchWorkItem { tick() }
    sweepItem = item
    queue.asyncAfter(deadline: .now() + 0.05, execute: item)
  }

  private func scheduleSecondSweep(_ s: ArmState) {
    pendingSweep = s
    let item = DispatchWorkItem { [weak self] in
      guard let self, self.pendingSweep != nil else { return }
      s.sweep()
      self.pendingSweep = nil
      self.sweepItem = nil
      ArmState.remove()
    }
    sweepItem = item
    queue.asyncAfter(deadline: .now() + 2, execute: item)
  }

  /// Blocking variant for recovery and shutdown.
  private func waitUntilTraceIdle(_ s: ArmState) {
    guard s.ownsTracing else { return }
    var last = fileInfo(Trace.latest)?.size
    var stable = 0
    for _ in 0..<30 {
      usleep(50_000)
      let size = fileInfo(Trace.latest)?.size
      stable = size == last ? stable + 1 : 0
      last = size
      if size == nil || stable >= 3 { return }
    }
  }
}
