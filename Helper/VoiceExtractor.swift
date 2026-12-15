import Foundation

/// Incremental PacketLogger (.pklg) parser that extracts only the Siri Remote's Opus voice packets.
///
/// Record: u32 BE len (= 9 + payload), u32 BE sec, u32 BE usec, u8 type, payload.
/// Only type 3 (ACL received) is looked at; ACL is reassembled into L2CAP per connection handle,
/// and only ATT (CID 4) Handle Value Notifications (0x1B) whose value has the voice layout
/// [2B ?][2B seq LE][1B opus_len][opus packet] are kept. Everything else is discarded.
final class VoiceExtractor {
  struct Stats {
    var records = 0, aclIn = 0, truncated = 0, malformed = 0
    var candidates = 0, emitted = 0, duplicates = 0
  }

  static let maxRecord = 0x10000 + 64
  static let maxPDU = 4096
  static let minOpus = 16
  static let maxStreams = 32

  private struct Stream {
    var confirmed = false
    var pending: [(seq: UInt16, opus: Data)] = []
    var recent: [[UInt8]] = []
  }

  private var carry: [UInt8] = []
  private var reasm: [UInt16: [UInt8]] = [:]
  private var streams: [UInt32: Stream] = [:]
  /// Record-aligned. False after starting mid-file or losing framing: then a position is only
  /// accepted once three consecutive plausible headers chain from it.
  private var synced = true
  private var lastSec: UInt32?
  private(set) var stats = Stats()

  /// Start of a new file (or of the same file after truncation): record-aligned.
  func resetCarry() { carry = []; reasm = [:]; synced = true; lastSec = nil }

  /// Reading starts at an arbitrary offset: find record framing before parsing.
  func resync() { carry = []; reasm = [:]; synced = false; lastSec = nil }

  func feed(_ bytes: UnsafeRawBufferPointer) -> [Data] {
    carry.append(contentsOf: bytes)
    return drain()
  }

  func feed(_ bytes: [UInt8]) -> [Data] {
    bytes.withUnsafeBytes { feed($0) }
  }

  private enum Header { case valid(len: Int, sec: UInt32), invalid, needMore }

  /// Plausibility of the record header at `i`: length, microseconds, time close to `near`, and
  /// (when hunting for framing) a PacketLogger record type.
  private func header(at i: Int, near: UInt32?, window: UInt32, checkType: Bool) -> Header {
    let n = carry.count
    if n - i < 4 { return .needMore }
    let len = Int(be32(carry, i))
    if len < 9 || len > Self.maxRecord { return .invalid }
    if n - i < 13 { return .needMore }
    let sec = be32(carry, i + 4)
    guard be32(carry, i + 8) < 1_000_000 else { return .invalid }
    if let near, (sec > near ? sec - near : near - sec) > window { return .invalid }
    if checkType { let t = carry[i + 12]; guard t < 0x20 || t >= 0xF0 else { return .invalid } }
    return .valid(len: len, sec: sec)
  }

  /// Whether `i` starts three chained plausible records (nil: not enough data yet).
  private func chains(at i: Int) -> Bool? {
    var j = i
    var near: UInt32?
    for _ in 0..<3 {
      switch header(at: j, near: near, window: 60, checkType: true) {
      case .needMore: return nil
      case .invalid: return false
      case let .valid(len, sec): near = sec; j += 4 + len
      }
    }
    return true
  }

  private func drain() -> [Data] {
    var out: [Data] = []
    var i = 0
    let n = carry.count
    while n - i >= 4 {
      if !synced {
        guard let ok = chains(at: i) else { break }
        if !ok { i += 1; continue }
        synced = true
      }
      switch header(at: i, near: lastSec, window: 3600, checkType: false) {
      case .needMore: break
      case .invalid:
        stats.malformed += 1
        synced = false
        reasm = [:]
        lastSec = nil
        i += 1
        continue
      case let .valid(len, sec):
        if n - i < 4 + len { break }
        lastSec = sec
        stats.records += 1
        if carry[i + 12] == 3 { acl(from: i + 13, to: i + 4 + len, into: &out) }
        i += 4 + len
        continue
      }
      break
    }
    if i > 0 { carry.removeFirst(i) }
    return out
  }

  private func acl(from start: Int, to end: Int, into out: inout [Data]) {
    stats.aclIn += 1
    guard end - start >= 4 else { stats.malformed += 1; return }
    let hh = le16(carry, start)
    let handle = hh & 0x0FFF
    let pb = (hh >> 12) & 3
    let dlen = Int(le16(carry, start + 2))
    guard start + 4 + dlen <= end else { stats.truncated += 1; reasm[handle] = nil; return }
    let data = carry[(start + 4)..<(start + 4 + dlen)]

    var buf: [UInt8]
    switch pb {
    case 0, 2: buf = Array(data)
    case 1:
      guard let b = reasm[handle] else { return }
      buf = b
      buf.append(contentsOf: data)
    default: reasm[handle] = nil; return
    }
    if buf.count < 4 { reasm[handle] = buf; return }
    let l2len = Int(le16(buf, 0))
    if l2len > Self.maxPDU { stats.malformed += 1; reasm[handle] = nil; return }
    if buf.count < 4 + l2len { reasm[handle] = buf; return }
    reasm[handle] = nil
    guard buf.count == 4 + l2len else { stats.malformed += 1; return }
    guard le16(buf, 2) == 4, l2len >= 3, buf[4] == 0x1B else { return }  // ATT notification
    notification(conn: handle, attr: le16(buf, 5), value: buf[7...], into: &out)
  }

  /// Voice layout: [2B ?][2B seq LE][1B opus_len][opus packet][zero padding to a fixed
  /// notification size]. opus_len is the exact Opus packet length; padding may follow.
  static func isVoice(_ v: ArraySlice<UInt8>) -> Bool {
    let b = v.startIndex
    guard v.count >= 5 + minOpus else { return false }
    let opusLen = Int(v[b + 4])
    guard opusLen >= minOpus, 5 + opusLen <= v.count else { return false }
    let toc = v[b + 5]
    return toc >> 3 >= 16 && toc & 0x07 == 0
  }

  private func notification(conn: UInt16, attr: UInt16, value v: ArraySlice<UInt8>, into out: inout [Data]) {
    let key = UInt32(conn) << 16 | UInt32(attr)
    guard Self.isVoice(v) else {
      if streams[key]?.confirmed == false { streams[key]?.pending = [] }
      return
    }
    stats.candidates += 1
    if streams[key] == nil, streams.count >= Self.maxStreams {
      streams = streams.filter { $0.value.confirmed }
    }
    var s = streams[key] ?? Stream()
    let bytes = Array(v)
    if s.recent.contains(bytes) { stats.duplicates += 1; return }
    s.recent.append(bytes)
    if s.recent.count > 8 { s.recent.removeFirst() }

    let opusLen = Int(v[v.startIndex + 4])
    let opus = Data(v[(v.startIndex + 5)..<(v.startIndex + 5 + opusLen)])
    if s.confirmed {
      out.append(opus)
      stats.emitted += 1
    } else {
      // A stream is trusted once it looks like a real voice stream: two packets with an advancing
      // sequence number, or three voice-shaped packets. Until then nothing leaves the parser.
      let seq = UInt16(v[v.startIndex + 2]) | UInt16(v[v.startIndex + 3]) << 8
      s.pending.append((seq, opus))
      let n = s.pending.count
      let advancing = n >= 2 && (1...16).contains(seq &- s.pending[n - 2].seq)
      if advancing || n >= 3 {
        s.confirmed = true
        out.append(contentsOf: s.pending.map(\.opus))
        stats.emitted += n
        s.pending = []
      }
    }
    streams[key] = s
  }
}

@inline(__always) private func be32(_ a: [UInt8], _ i: Int) -> UInt32 {
  UInt32(a[i]) << 24 | UInt32(a[i + 1]) << 16 | UInt32(a[i + 2]) << 8 | UInt32(a[i + 3])
}

@inline(__always) private func le16(_ a: [UInt8], _ i: Int) -> UInt16 {
  UInt16(a[i]) | UInt16(a[i + 1]) << 8
}

/// frames.bin format: [u8 len][opus packet] per packet.
func framesBin(_ packets: [Data]) -> Data {
  var d = Data()
  for p in packets where p.count <= 255 {
    d.append(UInt8(p.count))
    d.append(p)
  }
  return d
}
