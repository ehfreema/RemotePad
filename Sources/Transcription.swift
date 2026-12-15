import AVFoundation
import Speech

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

/// One push-to-talk utterance. All calls on the main actor.
@MainActor protocol Transcription: AnyObject {
  /// 16 kHz mono Int16 (kVoiceFormat).
  func append(_ buffer: AVAudioPCMBuffer)
  /// End of audio. `done` is called exactly once with the final text (possibly empty),
  /// at the latest after `timeout` seconds (with whatever was finalized by then).
  func finish(timeout: TimeInterval, _ done: @escaping @MainActor (String) -> Void)
  func cancel()
  /// Called if the engine fails before finishing (so the caller can fall back).
  var onFailure: (@MainActor () -> Void)? { get set }
}

/// Joins final segments, adding a space where two segments would otherwise run together.
func appendSegment(_ text: inout String, _ segment: String) {
  guard let first = segment.first else { return }
  if let last = text.last, !last.isWhitespace, !first.isWhitespace { text += " " }
  text += segment
}

// MARK: - SpeechAnalyzer + DictationTranscriber (macOS 26+)

@available(macOS 26, *)
@MainActor final class AnalyzerTranscription: Transcription {
  private static var locale: Locale?
  private static var format: AVAudioFormat?
  private static var assetsChecked = false

  var onFailure: (@MainActor () -> Void)?
  private let input: AsyncStream<AnalyzerInput>.Continuation
  private let stream: AsyncStream<AnalyzerInput>
  private var analyzer: SpeechAnalyzer?
  private var resultsTask: Task<Void, Never>?
  private var converter: PCMConverter?
  private var pending: [AVAudioPCMBuffer]? = []  // until the analyzer format is known
  private var text = ""
  private var done: (@MainActor (String) -> Void)?
  private var resultsEnded = false
  private var finished = false
  private var cancelled = false
  private var started = false
  private var failed = false

  static func makeModule(_ locale: Locale) -> DictationTranscriber {
    DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                         reportingOptions: [], attributeOptions: [])
  }

  /// Ensures the on-device model for the current locale is installed. Returns false if unsupported.
  @discardableResult
  static func prepareAssets() async -> Bool {
    guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale.current) else { return false }
    let module = makeModule(locale)
    if await AssetInventory.status(forModules: [module]) != .installed {
      do {
        try await AssetInventory.assetInstallationRequest(supporting: [module])?.downloadAndInstall()
      } catch {
        micLog("speech assets error: \(error)")
        NSLog("RemotePad: speech assets: \(error)")
      }
    }
    assetsChecked = true
    return true
  }

  init() {
    (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
    Task { await start() }
  }

  private func start() async {
    if Self.locale == nil { Self.locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale.current) }
    guard let locale = Self.locale else { return fail() }
    let module = Self.makeModule(locale)
    if Self.format == nil {
      Self.format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: kVoiceFormat)
    }
    let format = Self.format ?? kVoiceFormat
    if format != kVoiceFormat {
      guard let c = PCMConverter(from: kVoiceFormat, to: format) else { return fail() }
      converter = c
    }
    for b in pending ?? [] { feed(b) }
    pending = nil
    if finished { input.finish() }

    let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
    self.analyzer = analyzer
    resultsTask = Task {
      do {
        for try await r in module.results where r.isFinal { appendSegment(&text, String(r.text.characters)) }
      } catch {
        NSLog("RemotePad: transcription: \(error)")
      }
      resultsEnded = true
      complete()
    }
    do {
      try await analyzer.prepareToAnalyze(in: format)
      try await analyzer.start(inputSequence: stream)
    } catch {
      NSLog("RemotePad: analyzer: \(error)")
      return fail()
    }
    started = true
    if cancelled { await analyzer.cancelAndFinishNow() } else if finished { finalize() }
    if !Self.assetsChecked {
      Self.assetsChecked = true
      Task.detached(priority: .utility) { await AnalyzerTranscription.prepareAssets() }
    }
  }

  private func feed(_ buffer: AVAudioPCMBuffer) {
    if let converter {
      if let b = converter.convert(buffer) { input.yield(AnalyzerInput(buffer: b)) }
    } else {
      input.yield(AnalyzerInput(buffer: buffer))
    }
  }

  func append(_ buffer: AVAudioPCMBuffer) {
    guard !finished, !failed else { return }
    if pending != nil { pending!.append(buffer) } else { feed(buffer) }
  }

  func finish(timeout: TimeInterval, _ done: @escaping @MainActor (String) -> Void) {
    guard !finished else { return }
    finished = true
    self.done = done
    if pending == nil { input.finish() }
    if started { finalize() }
    if failed || resultsEnded { return complete() }
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
      guard let self, self.done != nil else { return }
      if let analyzer = self.analyzer { Task { await analyzer.cancelAndFinishNow() } }
      self.complete()
    }
  }

  private func finalize() {
    guard let analyzer else { return }
    Task {
      do { try await analyzer.finalizeAndFinishThroughEndOfInput() } catch { await analyzer.cancelAndFinishNow() }
    }
  }

  func cancel() {
    finished = true
    cancelled = true
    done = nil
    onFailure = nil
    input.finish()
    if started, let analyzer { Task { await analyzer.cancelAndFinishNow() } }
  }

  private func complete() {
    guard finished, let d = done else { return }
    done = nil
    d(text)
  }

  private func fail() {
    micLog("analyzer transcription FAILED")
    guard !failed else { return }
    failed = true
    input.finish()
    resultsTask?.cancel()
    Self.format = nil
    Self.locale = nil
    Self.assetsChecked = false
    if let f = onFailure { onFailure = nil; done = nil; f() } else { complete() }
  }
}

// MARK: - SFSpeechRecognizer fallback

@MainActor final class RecognizerTranscription: Transcription {
  var onFailure: (@MainActor () -> Void)?
  private let request = SFSpeechAudioBufferRecognitionRequest()
  private var task: SFSpeechRecognitionTask?
  private let converter: PCMConverter?
  private var text = ""
  private var done: (@MainActor (String) -> Void)?
  private var ended = false

  static var authorized: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

  init?() {
    guard Self.authorized, let recognizer = SFSpeechRecognizer(locale: Locale.current), recognizer.isAvailable else { return nil }
    let native = request.nativeAudioFormat
    converter = native == kVoiceFormat ? nil : PCMConverter(from: kVoiceFormat, to: native)
    request.shouldReportPartialResults = false
    request.addsPunctuation = true
    if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
    task = recognizer.recognitionTask(with: request) { [weak self] result, error in
      let final = result.flatMap { $0.isFinal ? $0.bestTranscription.formattedString : nil }
      let over = error != nil || final != nil
      DispatchQueue.main.async {
        guard let self else { return }
        if let final { self.text = final }
        if over { self.ended = true; self.complete() }
      }
    }
  }

  func append(_ buffer: AVAudioPCMBuffer) {
    guard done == nil, !ended else { return }
    if let converter {
      if let b = converter.convert(buffer) { request.append(b) }
    } else {
      request.append(buffer)
    }
  }

  func finish(timeout: TimeInterval, _ done: @escaping @MainActor (String) -> Void) {
    guard self.done == nil else { return }
    self.done = done
    request.endAudio()
    if ended { return complete() }
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
      guard let self, self.done != nil else { return }
      self.task?.cancel()
      self.complete()
    }
  }

  func cancel() {
    done = nil
    task?.cancel()
  }

  private func complete() {
    guard let d = done else { return }
    done = nil
    d(text)
  }
}

@MainActor func makeTranscription() -> Transcription? {
  if #available(macOS 26, *) { return AnalyzerTranscription() }
  return RecognizerTranscription()
}
