import AppKit
import ServiceManagement

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let defaults = UserDefaults.standard
  private var connected = false
  private var trusted = AXIsProcessTrusted()
  private let dictation = Dictation.shared
  private lazy var remoteImage = symbol("appletvremote.gen4.fill")
  private lazy var micImage = symbol("mic.fill")
  private lazy var onboarding = OnboardingWindowController(.init(
    status: { [weak self] in self?.onboardingStatus() ?? .init(accessibility: false, inputMonitoring: false, helper: .hidden) },
    openAccessibility: { [weak self] in self?.openAccessibility() },
    openInputMonitoring: {
      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    },
    allowHelper: { [weak self] in self?.openLoginItems() },
    installAll: { [weak self] done in self?.dictation.installAllViaAdmin(done) },
    installDriver: { [weak self] done in self?.dictation.installDriver(done) }))

  private func onboardingStatus() -> OnboardingWindowController.Status {
    let helper: OnboardingWindowController.HelperRow
    if !dictation.enabled { helper = .hidden }
    else if dictation.needsApproval { helper = .needsApproval }
    else if !dictation.helperReachable { helper = dictation.isAdHocSigned ? .needsInstall : .needsApproval }
    else if !dictation.driverInstalled { helper = .driverMissing }
    else { helper = .ready }
    return .init(accessibility: trusted, inputMonitoring: rp_input_monitoring_granted(), helper: helper)
  }

  private var enabled: Bool {
    get { defaults.object(forKey: "enabled") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "enabled"); rp_set_enabled(newValue); updateIcon() }
  }

  private var reverseScroll: Bool {
    get { defaults.object(forKey: "reverseScrolling") as? Bool ?? false }
    set { defaults.set(newValue, forKey: "reverseScrolling"); rp_set_reverse_scroll(newValue) }
  }

  private var verticalScrollOnly: Bool {
    get { defaults.object(forKey: "verticalScrollOnly") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "verticalScrollOnly"); rp_set_vertical_only(newValue) }
  }

  func applicationDidFinishLaunching(_ note: Notification) {
    item.button?.image = remoteImage
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu

    rp_set_enabled(enabled)
    rp_set_reverse_scroll(reverseScroll)
    rp_set_vertical_only(verticalScrollOnly)
    rp_set_connection_handler { connected in
      DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.setConnected(connected) }
    }
    _ = SiriDictation.shared
    // Siri button: remote-microphone dictation when enabled, native Dictation key otherwise.
    rp_set_siri_handler { down in
      MainActor.assumeIsolated { SiriButton.shared.press(down) }
    }
    dictation.onListening = { [weak self] on in
      guard let self else { return }
      self.item.button?.image = on ? self.micImage : self.remoteImage
    }
    dictation.start()
    rp_start()
    // Delay the launch check: the helper version probe is async, and evaluating
    // immediately would report "not reachable" on every healthy launch.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      guard let self else { return }
      if self.onboardingStatus().anythingMissing { self.onboarding.show() }
    }
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let t = AXIsProcessTrusted()
        if t != self.trusted { self.trusted = t; self.updateIcon() }
        self.onboarding.refresh()
      }
    }
  }

  private func symbol(_ name: String) -> NSImage? {
    let image = NSImage(systemSymbolName: name, accessibilityDescription: "RemotePad")
    image?.isTemplate = true
    return image
  }

  func setConnected(_ value: Bool) { connected = value; updateIcon() }

  private func updateIcon() { item.button?.appearsDisabled = !(connected && enabled && trusted) }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()

    if !trusted {
      menu.addItem(NSMenuItem(title: "Allow Accessibility…", action: #selector(openAccessibility), keyEquivalent: ""))
      menu.addItem(.separator())
    }
    if dictation.needsApproval {
      menu.addItem(NSMenuItem(title: "Allow Dictation…", action: #selector(openLoginItems), keyEquivalent: ""))
      menu.addItem(.separator())
    }

    let toggle = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
    toggle.state = enabled ? .on : .off
    menu.addItem(toggle)
    let dictate = NSMenuItem(title: "Remote Microphone", action: #selector(toggleDictation), keyEquivalent: "")
    dictate.state = dictation.enabled ? .on : .off
    menu.addItem(dictate)
    if dictation.enabled && !dictation.needsApproval {
      if dictation.needsInstall {
        menu.addItem(NSMenuItem(title: "Install Dictation Helper & Driver…", action: #selector(installHelperAndDriver), keyEquivalent: ""))
      } else if !dictation.driverInstalled {
        menu.addItem(NSMenuItem(title: "Install Siri Remote Mic Driver…", action: #selector(installDriver), keyEquivalent: ""))
      }
    }
    let reverse = NSMenuItem(title: "Reverse Scrolling", action: #selector(toggleReverseScroll), keyEquivalent: "")
    reverse.state = reverseScroll ? .on : .off
    menu.addItem(reverse)
    let vertical = NSMenuItem(title: "Vertical Scrolling Only", action: #selector(toggleVerticalScrollOnly), keyEquivalent: "")
    vertical.state = verticalScrollOnly ? .on : .off
    menu.addItem(vertical)
    menu.addItem(NSMenuItem(title: "Permissions & Setup…", action: #selector(showOnboarding), keyEquivalent: ""))

    menu.addItem(.separator())
    let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
    login.state = SMAppService.mainApp.status == .enabled ? .on : .off
    menu.addItem(login)
    menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    for i in menu.items where i.action != #selector(NSApplication.terminate(_:)) { i.target = self }
  }

  @objc private func toggleEnabled() { enabled.toggle() }
  @objc private func toggleReverseScroll() { reverseScroll.toggle() }
  @objc private func toggleVerticalScrollOnly() { verticalScrollOnly.toggle() }
  @objc private func showOnboarding() { onboarding.show() }
  @objc private func toggleDictation() {
    if let error = dictation.setEnabled(!dictation.enabled) { NSAlert(error: error).runModal() }
  }
  @objc private func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
  @objc private func installHelperAndDriver() {
    dictation.installAllViaAdmin { ok in
      let alert = NSAlert()
      alert.messageText = ok ? "Dictation helper and driver installed" : "Install failed"
      alert.informativeText = ok
        ? "Your Mac's audio restarted briefly. Hold Siri and speak — system Dictation will use the remote's microphone."
        : "The install was cancelled or failed. See ~/Library/Logs/RemotePad/mic.log for details."
      alert.runModal()
    }
  }
  @objc private func installDriver() {
    dictation.installDriver { ok in
      let alert = NSAlert()
      alert.messageText = ok ? "Siri Remote microphone driver installed" : "Driver install failed"
      alert.informativeText = ok
        ? "Your Mac's audio restarted briefly. Hold Siri and speak — system Dictation will use the remote's microphone."
        : "The helper could not install the driver. See the unified log for local.remotepad.helper."
      alert.runModal()
    }
  }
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

  private let distObs = DistObs()

  private init() {
    // deliverImmediately: the block API's coalesce default defers these posts
    // indefinitely while another app is frontmost (see DistObs in Dictation.swift).
    distObs.onStarted = { [weak self] in self?.listening = true }
    distObs.onStopped = { [weak self] in self?.listening = false }
    let c = DistributedNotificationCenter.default()
    c.addObserver(distObs, selector: #selector(DistObs.started(_:)),
                  name: .init("DictationIMNotificationStartedListening"), object: nil, suspensionBehavior: .deliverImmediately)
    for n in ["DictationIMNotificationStoppedListening", "DictationIMNotificationDidExitDictationMode"] {
      c.addObserver(distObs, selector: #selector(DistObs.stopped(_:)),
                    name: .init(n), object: nil, suspensionBehavior: .deliverImmediately)
    }
  }

  func press(_ down: Bool) {
    if down {
      downAt = Date()
      startedByPress = !listening
      tap()
    } else if downAt != nil {
      downAt = nil
      if startedByPress { stop(until: Date().addingTimeInterval(2)) }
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

/// Siri button: a tap opens Launchpad (Apps on newer macOS), holding it dictates.
@MainActor final class SiriButton {
  static let shared = SiriButton()
  private let holdDelay = 0.2
  private var isDown = false
  private var held = false
  private var pending: DispatchWorkItem?

  func press(_ down: Bool) {
    if down {
      isDown = true; held = false
      // Remote mic: capture from the instant of the press; only Dictation waits.
      if Dictation.shared.enabled { Dictation.shared.preArm() }
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.isDown else { return }
        self.held = true
        if Dictation.shared.enabled { Dictation.shared.confirmHold() } else { SiriDictation.shared.press(true) }
      }
      pending = work
      DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
    } else {
      isDown = false
      pending?.cancel(); pending = nil
      if held { held = false; dictate(false) }
      else {
        if Dictation.shared.enabled { Dictation.shared.cancelTap() }
        openLaunchpad()
      }
    }
  }

  private func dictate(_ down: Bool) {
    if Dictation.shared.enabled { Dictation.shared.siri(down) } else { SiriDictation.shared.press(down) }
  }

  private func openLaunchpad() {
    let name = FileManager.default.fileExists(atPath: "/System/Applications/Launchpad.app") ? "Launchpad" : "Apps"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-a", name]
    try? p.run()
  }
}

MainActor.assumeIsolated {
  let app = NSApplication.shared
  let delegate = AppDelegate()
  app.delegate = delegate
  app.setActivationPolicy(.accessory)
  app.run()
}
