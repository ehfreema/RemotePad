import AVFoundation

/// Remote voice: Opus CELT wideband, 20 ms packets, 16 kHz mono.
let kVoiceFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!

/// Decodes raw Opus packets (TOC byte first, no container) to 16 kHz mono Int16.
final class OpusDecoder {
  private let input: AVAudioFormat
  private let converter: AVAudioConverter

  init?() {
    var asbd = AudioStreamBasicDescription(
      mSampleRate: 16000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
      mFramesPerPacket: 320, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
    guard let f = AVAudioFormat(streamDescription: &asbd), let c = AVAudioConverter(from: f, to: kVoiceFormat) else { return nil }
    input = f; converter = c
  }

  func decode(_ packet: Data) -> AVAudioPCMBuffer? {
    guard !packet.isEmpty, packet.count <= 1275 else { return nil }
    let cb = AVAudioCompressedBuffer(format: input, packetCapacity: 1, maximumPacketSize: 1275)
    packet.withUnsafeBytes { cb.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
    cb.byteLength = UInt32(packet.count)
    cb.packetCount = 1
    cb.packetDescriptions?[0] = AudioStreamPacketDescription(
      mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
    guard let pcm = AVAudioPCMBuffer(pcmFormat: kVoiceFormat, frameCapacity: 1920) else { return nil }
    var fed = false
    var error: NSError?
    let status = converter.convert(to: pcm, error: &error) { _, s in
      if fed { s.pointee = .noDataNow; return nil }
      fed = true; s.pointee = .haveData; return cb
    }
    return status == .error || pcm.frameLength == 0 ? nil : pcm
  }
}

/// Streaming PCM -> PCM conversion (sample rate / sample format).
final class PCMConverter {
  private let converter: AVAudioConverter
  private let output: AVAudioFormat

  init?(from: AVAudioFormat, to: AVAudioFormat) {
    guard let c = AVAudioConverter(from: from, to: to) else { return nil }
    converter = c; output = to
  }

  func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    let ratio = output.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
    guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
    var fed = false
    var error: NSError?
    let status = converter.convert(to: out, error: &error) { _, s in
      if fed { s.pointee = .noDataNow; return nil }
      fed = true; s.pointee = .haveData; return buffer
    }
    return status == .error || out.frameLength == 0 ? nil : out
  }
}
