import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let defaults = UserDefaults.standard
  private var connected = false
  private var trusted = AXIsProcessTrusted()

  private var enabled: Bool {
    get { defaults.object(forKey: "enabled") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "enabled"); rp_set_enabled(newValue); updateIcon() }
  }

  func applicationDidFinishLaunching(_ note: Notification) {
    let image = NSImage(systemSymbolName: "appletvremote.gen4.fill", accessibilityDescription: "RemotePad")
    image?.isTemplate = true
    item.button?.image = image
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu

    rp_set_enabled(enabled)
    rp_set_connection_handler { connected in
      DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.setConnected(connected) }
    }
    _ = SiriDictation.shared
    rp_set_siri_handler { down in SiriDictation.shared.press(down) }
    rp_start()
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      guard let self else { return }
      let t = AXIsProcessTrusted()
      if t != self.trusted { self.trusted = t; self.updateIcon() }
    }
  }

  func setConnected(_ value: Bool) { connected = value; updateIcon() }

  private func updateIcon() { item.button?.appearsDisabled = !(connected && enabled && trusted) }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()

    if !trusted {
      menu.addItem(NSMenuItem(title: "Allow Accessibility…", action: #selector(openAccessibility), keyEquivalent: ""))
      menu.addItem(.separator())
    }

    let toggle = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
    toggle.state = enabled ? .on : .off
    menu.addItem(toggle)

    menu.addItem(.separator())
    let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
    login.state = SMAppService.mainApp.status == .enabled ? .on : .off
    menu.addItem(login)
    menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    for i in menu.items where i.action != #selector(NSApplication.terminate(_:)) { i.target = self }
  }

  @objc private func toggleEnabled() { enabled.toggle() }
  @objc private func openAccessibility() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
  }
  @objc private func toggleLogin() {
    do {
      if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
      else { try SMAppService.mainApp.register() }
    } catch {
      NSAlert(error: error).runModal()
    }
  }
}

/// Siri button = the Mac's Dictation key: tap toggles native Dictation, hold talks until release.
/// Sends short taps of the Dictation key (a real hold of that key opens Siri instead).
final class SiriDictation {
  static let shared = SiriDictation()
  private var listening = false
  private var downAt: Date?
  private var startedByPress = false

  private init() {
    let c = DistributedNotificationCenter.default()
    c.addObserver(forName: .init("DictationIMNotificationStartedListening"), object: nil, queue: .main) { [weak self] _ in
      self?.listening = true
    }
    for n in ["DictationIMNotificationStoppedListening", "DictationIMNotificationDidExitDictationMode"] {
      c.addObserver(forName: .init(n), object: nil, queue: .main) { [weak self] _ in self?.listening = false }
    }
  }

  func press(_ down: Bool) {
    if down {
      downAt = Date()
      startedByPress = !listening
      tap()
    } else if let d = downAt {
      downAt = nil
      if startedByPress && Date().timeIntervalSince(d) >= 0.5 { stop(until: Date().addingTimeInterval(2)) }
    }
  }

  /// Push-to-talk release: stop once Dictation is actually listening (a tap before that would be lost).
  private func stop(until deadline: Date) {
    if listening { tap() }
    else if Date() < deadline {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.stop(until: deadline) }
    }
  }

  private func tap() {
    func key(_ down: Bool) {
      let e = CGEvent(keyboardEventSource: nil, virtualKey: 176, keyDown: down)
      e?.flags = .maskSecondaryFn
      e?.post(tap: .cghidEventTap)
    }
    key(true)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { key(false) }
  }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
