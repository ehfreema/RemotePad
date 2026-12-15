import AppKit
import ApplicationServices
import NaturalLanguage

/// Types dictated text into the focused app.
@MainActor enum TextInsertion {
  /// Our previous insertion, standing in for the text before the caret where AX exposes none.
  private static var last: (target: Target, text: String, time: Date)?

  private struct Target {
    let element: AXUIElement?
    let pid: pid_t?
    func same(_ o: Target) -> Bool {
      if let a = element, let b = o.element { return CFEqual(a, b) }
      return pid != nil && pid == o.pid
    }
  }

  static func insert(_ raw: String) {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    let (element, caretText) = caretContext()
    let target = Target(element: element, pid: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    var before = caretText
    if before == nil, let l = last, l.target.same(target), Date().timeIntervalSince(l.time) < 60 {
      before = String(l.text.suffix(3))
    }
    if let before { text = fitted(text, after: before) }
    if text.utf16.count > 200 { paste(text) } else { type(text) }
    last = (target, text, Date())
  }

  /// Spacing and capitalization against up to 3 characters before the caret ("" = start of field).
  static func fitted(_ text: String, after before: String) -> String {
    let trimmed = before.trimmingCharacters(in: .whitespaces)
    let sentenceStart = (before.isEmpty || trimmed.isEmpty && before.count < 3)
      || trimmed.last.map { $0.isNewline || ".!?".contains($0) } == true
    var out = text
    if sentenceStart, let first = out.first, first.isLowercase {
      out = first.uppercased() + out.dropFirst()
    } else if !sentenceStart, startsWithOrdinaryCapitalizedWord(out) {
      out = out.prefix(1).lowercased() + out.dropFirst()
    }
    if let last = before.last, !last.isWhitespace, !"([{\"'“‘/-".contains(last),
       let first = out.first, !".,;:!?)]}”’".contains(first) {
      out = " " + out
    }
    return out
  }

  /// The transcript capitalizes its first word; mid-sentence that is wrong unless the word is a name,
  /// "I…", or an acronym. True if it is Capitalized, not tagged as a name, and a dictionary word.
  private static func startsWithOrdinaryCapitalizedWord(_ text: String) -> Bool {
    let word = String(text.prefix { $0.isLetter || $0 == "'" || $0 == "’" })
    let chars = Array(word)
    guard chars.count >= 2, chars[0].isUppercase, chars[1].isLowercase,
          !chars.dropFirst().contains(where: \.isUppercase) else { return false }
    let tagger = NLTagger(tagSchemes: [.nameType])
    tagger.string = text
    let names: Set<NLTag> = [.personalName, .placeName, .organizationName]
    if let tag = tagger.tag(at: text.startIndex, unit: .word, scheme: .nameType).0, names.contains(tag) { return false }
    return NSSpellChecker.shared.checkSpelling(of: word.lowercased(), startingAt: 0).location == NSNotFound
  }

  /// Focused element and the text immediately before its insertion point (nil if unknown).
  private static func caretContext() -> (AXUIElement?, String?) {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.25)
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
          let focused = ref, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return (nil, nil) }
    let element = focused as! AXUIElement
    AXUIElementSetMessagingTimeout(element, 0.25)
    return (element, textBeforeCaret(element))
  }

  private static func textBeforeCaret(_ element: AXUIElement) -> String? {

    var rangeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
          let rv = rangeRef, CFGetTypeID(rv) == AXValueGetTypeID() else { return nil }
    var selection = CFRange()
    guard AXValueGetValue(rv as! AXValue, .cfRange, &selection), selection.location >= 0 else { return nil }
    if selection.location == 0 { return "" }

    let length = min(selection.location, 3)
    var range = CFRange(location: selection.location - length, length: length)
    if let param = AXValueCreate(.cfRange, &range) {
      var s: CFTypeRef?
      if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, param, &s) == .success,
         let str = s as? String, !str.isEmpty {
        return str
      }
    }
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
          let str = value as? String else { return nil }
    let ns = str as NSString
    guard selection.location <= ns.length else { return nil }
    return ns.substring(with: NSRange(location: selection.location - length, length: length))
  }

  /// Synthesized key events carrying the text, <= 20 UTF-16 units each.
  private static func type(_ text: String) {
    let source = CGEventSource(stateID: .hidSystemState)
    let units = Array(text.utf16)
    var i = 0
    while i < units.count {
      var end = min(i + 20, units.count)
      if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
      let chunk = Array(units[i..<end])
      for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
        e.flags = []
        chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
        e.post(tap: .cghidEventTap)
      }
      i = end
    }
  }

  /// Cmd-V via the pasteboard, then restores the previous pasteboard contents.
  private static func paste(_ text: String) {
    let pb = NSPasteboard.general
    let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
      item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
    }
    pb.clearContents()
    pb.setString(text, forType: .string)
    pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    let mark = pb.changeCount

    let source = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
      guard let e = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down) else { continue }  // kVK_ANSI_V
      e.flags = .maskCommand
      var v: UniChar = 0x76
      e.keyboardSetUnicodeString(stringLength: 1, unicodeString: &v)
      e.post(tap: .cghidEventTap)
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
      guard pb.changeCount == mark else { return }  // something else was copied meanwhile
      pb.clearContents()
      let items = saved.filter { !$0.isEmpty }.map { pairs -> NSPasteboardItem in
        let item = NSPasteboardItem()
        for (t, d) in pairs { item.setData(d, forType: t) }
        return item
      }
      if !items.isEmpty { pb.writeObjects(items) }
    }
  }
}
