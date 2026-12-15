import CryptoKit
import Foundation
import Security

// RemotePadHelper: root launch daemon that captures the Siri Remote's voice packets from bluetoothd's
// HCI file trace while Siri is held. Only Opus voice packets ever leave this process.
//
//   RemotePadHelper                         launch daemon (XPC service local.remotepad.helper)
//   RemotePadHelper --parse <in.pklg> [out] extract voice packets (frames.bin format; out "-" = stdout)
//   RemotePadHelper --selftest <in.pklg>    whole-file parse vs. random-chunk incremental parse
//   RemotePadHelper --tail <file> <s> <out> follow a growing file for s seconds (no arming)
//   RemotePadHelper --capture <s> <out>     root: arm, collect for s seconds, disarm

// MARK: - XPC

final class Session: NSObject, RemotePadHelperProtocol {
  private weak var connection: NSXPCConnection?
  private let id: ObjectIdentifier
  private let controller: Controller

  init(_ c: NSXPCConnection, _ controller: Controller) {
    connection = c
    id = ObjectIdentifier(c)
    self.controller = controller
  }

  func arm(withReply reply: @escaping (Bool) -> Void) {
    guard let proxy = connection?.remoteObjectProxyWithErrorHandler({ _ in }) as? RemotePadHelperClientProtocol
    else { reply(false); return }
    controller.arm(owner: id, client: proxy, reply: reply)
  }

  func disarm() { controller.disarm(owner: id) }

  func version(withReply reply: @escaping (Int) -> Void) { reply(kHelperVersion) }

  func installDriver(fromBundlePath bundlePath: String, withReply reply: @escaping (Bool) -> Void) {
    controller.installDriver(bundlePath: bundlePath, reply)
  }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
  let controller: Controller
  let requirement = clientRequirement()

  init(_ controller: Controller) { self.controller = controller }

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
    guard let requirement else { return false }
    guard clientIsHardened(c.processIdentifier, requirement) else {
      log("refusing client: not RemotePad with hardened runtime")
      return false
    }
    c.setCodeSigningRequirement(requirement)
    c.exportedInterface = NSXPCInterface(with: RemotePadHelperProtocol.self)
    let remote = NSXPCInterface(with: RemotePadHelperClientProtocol.self)
    remote.setClasses(NSSet(array: [NSArray.self, NSData.self]) as! Set<AnyHashable>,
                      for: #selector(RemotePadHelperClientProtocol.voicePackets(_:)), argumentIndex: 0, ofReply: false)
    c.remoteObjectInterface = remote
    c.exportedObject = Session(c, controller)
    let id = ObjectIdentifier(c)
    let controller = controller
    c.invalidationHandler = { controller.clientGone(id) }
    c.interruptionHandler = { controller.clientGone(id) }
    c.resume()
    return true
  }
}

/// Clients must be RemotePad signed by the same team (or certificate) as this helper;
/// ad-hoc builds fall back to an identifier-only requirement.
/// nil (serve nobody) only if the helper's own signature cannot be read.
func clientRequirement() -> String? {
  let base = "identifier \"local.remotepad\""
  var code: SecCode?
  var staticCode: SecStaticCode?
  var info: CFDictionary?
  guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
        SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
        SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
        let dict = info as? [String: Any]
  else {
    log("cannot read own signature; refusing all clients")
    return nil
  }
  if let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty {
    return base + " and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
  }
  if let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
    let hash = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02X", $0) }.joined()
    return base + " and certificate leaf = H\"\(hash)\""
  }
  // Ad-hoc signed (public download): no team/certificate to pin. Fall back to the
  // identifier-only requirement; the hardened-runtime check in clientIsHardened
  // still applies on top of it.
  log("helper is ad-hoc signed; using identifier-only client requirement")
  return base
}

/// The connecting process satisfies `requirement` and runs with the hardened runtime, so it cannot
/// have been injected into with DYLD_INSERT_LIBRARIES or unsigned libraries. (NSXPC enforces the
/// requirement per message as well, by audit token.)
func clientIsHardened(_ pid: pid_t, _ requirement: String) -> Bool {
  var code: SecCode?
  var req: SecRequirement?
  var info: CFDictionary?
  guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
        let code,
        SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req,
        SecCodeCheckValidity(code, [], req) == errSecSuccess,
        SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self),
                                      SecCSFlags(rawValue: kSecCSDynamicInformation), &info) == errSecSuccess,
        let status = (info as? [String: Any])?[kSecCodeInfoStatus as String] as? NSNumber
  else { return false }
  return status.uint32Value & SecCodeSignatureFlags.runtime.rawValue != 0
}

// MARK: - Signals

var signalSources: [DispatchSourceSignal] = []

func onTerminate(_ handler: @escaping () -> Void) {
  for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler(handler: handler)
    src.resume()
    signalSources.append(src)
  }
}

// MARK: - Test / manual modes

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(1)
}

func write(_ data: Data, to path: String) {
  if path == "-" { FileHandle.standardOutput.write(data); return }
  guard FileManager.default.createFile(atPath: path, contents: data) else { fail("cannot write \(path)") }
  // Hand the file to the invoking user when run with sudo.
  if let u = ProcessInfo.processInfo.environment["SUDO_UID"].flatMap(UInt32.init),
     let g = ProcessInfo.processInfo.environment["SUDO_GID"].flatMap(UInt32.init) {
    chown(path, u, g)
  }
}

func describe(_ s: VoiceExtractor.Stats) -> String {
  "records \(s.records), acl-in \(s.aclIn), truncated \(s.truncated), malformed \(s.malformed), "
    + "voice-shaped \(s.candidates), emitted \(s.emitted), duplicates \(s.duplicates)"
}

func parseMode(_ args: [String]) -> Never {
  guard args.count >= 1, let data = FileManager.default.contents(atPath: args[0]) else { fail("cannot read input") }
  let x = VoiceExtractor()
  let packets = x.feed([UInt8](data))
  let out = args.count >= 2 ? args[1] : "-"
  write(framesBin(packets), to: out)
  let summary = "voice packets: \(packets.count)\n\(describe(x.stats))\n"
  (out == "-" ? FileHandle.standardError : FileHandle.standardOutput).write(Data(summary.utf8))
  exit(0)
}

func selftestMode(_ args: [String]) -> Never {
  guard args.count >= 1, let data = FileManager.default.contents(atPath: args[0]) else { fail("cannot read input") }
  let bytes = [UInt8](data)
  let whole = VoiceExtractor().feed(bytes)
  print("whole file: \(whole.count) packets")
  var ok = true
  for seed in 1...20 {
    var rng = SplitMix(seed: UInt64(seed))
    let x = VoiceExtractor()
    var got: [Data] = []
    var i = 0
    let maxChunk = [1, 7, 64, 500, 4096, 65536][seed % 6]
    while i < bytes.count {
      let n = min(bytes.count - i, Int(rng.next() % UInt64(maxChunk)) + 1)
      got += x.feed(Array(bytes[i..<(i + n)]))
      i += n
    }
    let same = got == whole
    ok = ok && same
    print("chunked seed \(seed) (max \(maxChunk) B): \(got.count) packets, \(same ? "identical" : "MISMATCH")")
  }
  print(ok ? "PASS" : "FAIL")
  exit(ok ? 0 : 1)
}

struct SplitMix {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

func tailMode(_ args: [String]) -> Never {
  guard args.count >= 3, let seconds = Double(args[1]) else { fail("usage: --tail <file> <seconds> <out>") }
  let t = TraceTailer(path: args[0], start: nil)
  var packets: [Data] = []
  let end = Date().addingTimeInterval(seconds)
  while Date() < end {
    packets += t.poll()
    usleep(20_000)
  }
  packets += t.poll()
  write(framesBin(packets), to: args[2])
  print("voice packets: \(packets.count)\n\(describe(t.extractor.stats))")
  exit(0)
}

final class CaptureClient: NSObject, RemotePadHelperClientProtocol {
  var packets: [Data] = []
  var batches = 0
  var ended: (() -> Void)?
  func voicePackets(_ p: [Data]) { packets += p; batches += 1 }
  func voiceEnded() { ended?() }
}

func captureMode(_ args: [String]) -> Never {
  guard args.count >= 2, let seconds = Double(args[0]) else { fail("usage: --capture <seconds> <out>") }
  guard geteuid() == 0 else { fail("--capture must run as root") }
  let out = args[1]
  let controller = Controller()
  controller.recover()
  onTerminate { controller.shutdown(); exit(1) }
  let client = CaptureClient()
  let me = ObjectIdentifier(client)
  let t0 = Date()
  client.ended = {
    DispatchQueue.main.async {
      let data = framesBin(client.packets)
      write(data, to: out)
      print(String(format: "%.1f s: %d voice packets (%.1f s of audio, %d bytes) in %d batches",
                   Date().timeIntervalSince(t0), client.packets.count, Double(client.packets.count) * 0.02,
                   data.count, client.batches))
      if let s = controller.lastStats { print(describe(s)) }
      controller.shutdown()  // finishes the trace-file sweep before exiting
      exit(0)
    }
  }
  controller.arm(owner: me, client: client) { ok in
    if !ok { print("arm failed") ; return }  // voiceEnded follows
    print(String(format: "armed after %.0f ms; hold Siri and speak", Date().timeIntervalSince(t0) * 1000))
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { controller.disarm(owner: me) }
  }
  dispatchMain()
}

// MARK: - Entry

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "--parse": parseMode(Array(args.dropFirst()))
case "--selftest": selftestMode(Array(args.dropFirst()))
case "--tail": tailMode(Array(args.dropFirst()))
case "--capture": captureMode(Array(args.dropFirst()))
case nil: break
default: fail("unknown option \(args[0])")
}

guard geteuid() == 0 else { fail("must run as root (launch daemon)") }
let controller = Controller()
controller.recover()
onTerminate {
  controller.shutdown()
  exit(0)
}
let delegate = ListenerDelegate(controller)
let listener = NSXPCListener(machServiceName: kHelperMachService)
listener.delegate = delegate
listener.resume()
log("listening")
dispatchMain()
