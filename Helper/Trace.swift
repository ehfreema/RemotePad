import Foundation
import os

let logger = Logger(subsystem: "local.remotepad.helper", category: "helper")

func log(_ message: String) {
  logger.notice("\(message, privacy: .public)")
  FileHandle.standardError.write(Data((message + "\n").utf8))
}

enum Trace {
  static let dir = "/private/var/root/Library/Logs/Bluetooth"
  static let latest = dir + "/bluetoothd-hci-latest.pklg"
  static let stateDir = "/Library/Application Support/RemotePad"
  static let stateFile = stateDir + "/helper-state.plist"

  static let debugDomain = "com.apple.MobileBluetooth.debug" as CFString
  static let btDomain = "com.apple.bluetooth" as CFString
  static let hciKey = "HCITraces"
  static let hidKey = "enableHIDLogging"
}

// MARK: - Preferences

/// The layer we write (as root: /Library/Preferences/<domain>.plist).
func readPref(_ key: String, _ domain: CFString) -> Any? {
  CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
  return CFPreferencesCopyValue(key as CFString, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
}

/// The value bluetoothd (root) sees: root's own domain, ByHost, /Library/Preferences and managed profiles.
func effectivePref(_ key: String, _ domain: CFString) -> Any? {
  CFPreferencesAppSynchronize(domain)
  return CFPreferencesCopyAppValue(key as CFString, domain)
}

func prefEqual(_ a: Any?, _ b: Any?) -> Bool {
  switch (a, b) {
  case (nil, nil): return true
  case let (x?, y?): return (x as? NSObject)?.isEqual(y) == true
  default: return false
  }
}

@discardableResult
func writePref(_ key: String, _ value: Any?, _ domain: CFString) -> Bool {
  CFPreferencesSetValue(key as CFString, value as CFPropertyList?, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
  return CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
}

func tracingConfigured(_ hci: Any?) -> Bool {
  (hci as? [String: Any])?["HCIFileTraces"] as? Bool == true
}

/// File tracing with voice and untruncated HID payloads, as bluetoothd sees it.
func voiceTracingEffective() -> Bool {
  let hci = effectivePref(Trace.hciKey, Trace.debugDomain)
  return tracingConfigured(hci) && (hci as? [String: Any])?["RawAudioTrace"] as? Bool == true
    && effectivePref(Trace.hidKey, Trace.btDomain) as? Bool == true
}

// MARK: - Trace files

struct TraceFile {
  let name: String
  let ino: UInt64
  let size: Int64
  let mtime: Double
}

func fileInfo(_ path: String) -> TraceFile? {
  var st = stat()
  guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
  let mt = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
  return TraceFile(name: (path as NSString).lastPathComponent, ino: UInt64(st.st_ino), size: Int64(st.st_size), mtime: mt)
}

func listTraceFiles() -> [TraceFile] {
  let names = (try? FileManager.default.contentsOfDirectory(atPath: Trace.dir)) ?? []
  return names
    .filter { $0.hasPrefix("bluetoothd-hci-") && $0.hasSuffix(".pklg") }  // not bluetoothd-hcilite-*
    .compactMap { fileInfo(Trace.dir + "/" + $0) }
}

// MARK: - bluetoothd

/// Root processes running `path`.
func rootPids(running path: String) -> [pid_t] {
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
  var size = 0
  guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return [] }
  let stride = MemoryLayout<kinfo_proc>.stride
  let capacity = size / stride + 32
  var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
  size = capacity * stride
  guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [] }
  let name = (path as NSString).lastPathComponent
  return procs.prefix(size / stride).compactMap { p in
    let pid = p.kp_proc.p_pid
    guard pid > 0, p.kp_eproc.e_ucred.cr_uid == 0, p.kp_eproc.e_pcred.p_ruid == 0 else { return nil }
    var comm = p.kp_proc.p_comm
    guard withUnsafeBytes(of: &comm, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == name else { return nil }
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0,
          String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == path
    else { return nil }
    return pid
  }
}

/// SIGUSR1 makes bluetoothd re-read its trace configuration.
@discardableResult
func signalBluetoothd() -> Bool {
  let found = rootPids(running: "/usr/sbin/bluetoothd")
  var ok = false
  for pid in found where kill(pid, SIGUSR1) == 0 { ok = true }
  if !ok { log("bluetoothd not signalled (\(found.count) found)") }
  return ok
}

// MARK: - Arm state (persisted for crash recovery)

struct ArmState {
  var prevHCI: Any?
  var prevHID: Any?
  /// We wrote the prefs and signalled bluetoothd.
  var changedPrefs: Bool
  /// Tracing was off before we armed: every trace file we leave behind is ours to delete.
  var ownsTracing: Bool
  var armTime: Double
  /// Inodes of bluetoothd-hci-*.pklg present before arming (kept even if bluetoothd renames them).
  var preInodes: Set<UInt64>

  var plist: [String: Any] {
    var d: [String: Any] = [
      "changedPrefs": changedPrefs, "ownsTracing": ownsTracing, "armTime": armTime,
      "preInodes": preInodes.map { NSNumber(value: $0) },
    ]
    d["prevHCI"] = prevHCI
    d["prevHID"] = prevHID
    return d
  }

  init(prevHCI: Any?, prevHID: Any?, changedPrefs: Bool, ownsTracing: Bool, armTime: Double, preInodes: Set<UInt64>) {
    self.prevHCI = prevHCI; self.prevHID = prevHID; self.changedPrefs = changedPrefs
    self.ownsTracing = ownsTracing; self.armTime = armTime; self.preInodes = preInodes
  }

  init?(plist d: [String: Any]) {
    guard let c = d["changedPrefs"] as? Bool, let o = d["ownsTracing"] as? Bool, let t = d["armTime"] as? Double
    else { return nil }
    let inodes = Set(((d["preInodes"] as? [NSNumber]) ?? []).map(\.uint64Value))
    self.init(prevHCI: d["prevHCI"], prevHID: d["prevHID"], changedPrefs: c, ownsTracing: o, armTime: t, preInodes: inodes)
  }

  func save() -> Bool {
    guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    else { return false }
    mkdir(Trace.stateDir, 0o700)
    var st = stat()
    guard lstat(Trace.stateDir, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return false }
    if st.st_uid != 0 || st.st_mode & 0o022 != 0 {
      guard chown(Trace.stateDir, 0, 0) == 0, chmod(Trace.stateDir, 0o700) == 0 else { return false }
    }
    let tmp = Trace.stateFile + ".tmp"
    unlink(tmp)
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    let synced = fsync(fd) == 0
    close(fd)
    guard written == data.count, synced, rename(tmp, Trace.stateFile) == 0 else { unlink(tmp); return false }
    return true
  }

  static func load() -> ArmState? {
    guard let info = fileInfo(Trace.stateFile) else { return nil }
    var st = stat()
    guard lstat(Trace.stateFile, &st) == 0, st.st_uid == 0, info.size < 1 << 20,
          let data = FileManager.default.contents(atPath: Trace.stateFile),
          let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { return nil }
    return ArmState(plist: d)
  }

  static func remove() { unlink(Trace.stateFile) }

  /// Put back exactly what was there before arming. False unless both values read back as restored.
  func restorePrefs() -> Bool {
    guard changedPrefs else { return true }
    let wroteHCI = writePref(Trace.hciKey, prevHCI, Trace.debugDomain)
    let wroteHID = writePref(Trace.hidKey, prevHID, Trace.btDomain)
    return wroteHCI && wroteHID && prefEqual(readPref(Trace.hciKey, Trace.debugDomain), prevHCI)
      && prefEqual(readPref(Trace.hidKey, Trace.btDomain), prevHID)
  }

  /// Delete trace files written during our session (never when someone else had tracing on).
  func sweep() {
    guard ownsTracing else { return }
    var n = 0
    for f in listTraceFiles() where !preInodes.contains(f.ino) || f.mtime >= armTime {
      if unlink(Trace.dir + "/" + f.name) == 0 { n += 1 }
    }
    if n > 0 { log("deleted \(n) trace file(s)") }
  }
}

// MARK: - Tailing

/// Follows the live trace file, surviving truncation, replacement and rotation (rename).
final class TraceTailer {
  let path: String
  let extractor = VoiceExtractor()
  private var fd: Int32 = -1
  private var ino: UInt64 = 0
  private var offset: off_t = 0
  /// Where to start if the first file opened is this inode (tracing was already running).
  private var start: (ino: UInt64, offset: Int64)?
  private var buf = [UInt8](repeating: 0, count: 256 * 1024)

  init(path: String, start: (ino: UInt64, offset: Int64)?) {
    self.path = path
    self.start = start
  }

  deinit { close() }

  func close() {
    if fd >= 0 { Darwin.close(fd); fd = -1 }
  }

  /// Read everything new. Returns voice packets found.
  func poll() -> [Data] {
    var out: [Data] = []
    if fd < 0 && !open() { return out }
    var st = stat()
    if fstat(fd, &st) == 0, st.st_size < offset {  // truncated in place
      offset = 0
      extractor.resetCarry()
    }
    drain(into: &out)
    var ps = stat()
    if stat(path, &ps) == 0, UInt64(ps.st_ino) != ino {  // replaced or rotated away
      drain(into: &out)
      close()
      if open() { drain(into: &out) }
    }
    return out
  }

  private func open() -> Bool {
    let f = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard f >= 0 else { return false }
    var st = stat()
    guard fstat(f, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { Darwin.close(f); return false }
    fd = f
    ino = UInt64(st.st_ino)
    if let s = start, s.ino == ino, Int64(st.st_size) >= s.offset { offset = off_t(s.offset) } else { offset = 0 }
    start = nil
    // Mid-file (tracing was already running): the offset may not be on a record boundary.
    if offset > 0 { extractor.resync() } else { extractor.resetCarry() }
    return true
  }

  private func drain(into out: inout [Data]) {
    var total = 0
    while total < 16 << 20 {
      let n = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
      if n <= 0 { break }
      offset += off_t(n)
      total += n
      out += buf.withUnsafeBytes { extractor.feed(UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
      if n < buf.count { break }
    }
  }
}
