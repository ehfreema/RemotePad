import AppKit

/// First-run permissions window: lists whatever RemotePad still needs (Accessibility,
/// Input Monitoring, the dictation helper/driver) with a button straight into the
/// relevant System Settings pane for each. Shown at launch while anything is missing,
/// and reopenable from the menu ("Permissions & Setup…").
@MainActor final class OnboardingWindowController: NSObject {
  enum HelperRow {
    case hidden        // remote-mic dictation off: nothing to ask for
    case ready
    case needsApproval // approve in Login Items
    case needsInstall  // admin install (ad-hoc builds)
    case driverMissing // helper reachable, virtual mic driver not installed
  }

  struct Status {
    var accessibility: Bool
    var inputMonitoring: Bool
    var helper: HelperRow
    var anythingMissing: Bool {
      !accessibility || !inputMonitoring || helper != .hidden && helper != .ready
    }
  }

  struct Callbacks {
    var status: () -> Status
    var openAccessibility: () -> Void
    var openInputMonitoring: () -> Void
    var allowHelper: () -> Void
    var installAll: (@escaping (Bool) -> Void) -> Void
    var installDriver: (@escaping (Bool) -> Void) -> Void
  }

  private let cb: Callbacks
  private var window: NSWindow?
  private var stack: NSStackView?
  private var contentStack: NSStackView?

  init(_ cb: Callbacks) {
    self.cb = cb
    super.init()
  }

  func show() {
    if window == nil { buildWindow() }
    refresh()
    guard let window else { return }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func refresh() {
    guard let stack, window?.isVisible == true else { return }
    for view in stack.arrangedSubviews {
      stack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    let s = cb.status()
    stack.addArrangedSubview(row(
      title: "Accessibility",
      detail: "Lets RemotePad move the pointer, click, and type.",
      ok: s.accessibility,
      buttonTitle: s.accessibility ? nil : "Open Accessibility Settings",
      action: #selector(openAccessibility)))
    stack.addArrangedSubview(row(
      title: "Input Monitoring",
      detail: "Lets RemotePad read the Siri Remote's buttons and touch surface.",
      ok: s.inputMonitoring,
      buttonTitle: s.inputMonitoring ? nil : "Open Input Monitoring Settings",
      action: #selector(openInputMonitoring)))
    switch s.helper {
    case .hidden:
      break
    case .ready:
      stack.addArrangedSubview(row(
        title: "Dictation Helper",
        detail: "Remote-microphone dictation is ready.",
        ok: true, buttonTitle: nil, action: nil))
    case .needsApproval:
      stack.addArrangedSubview(row(
        title: "Dictation Helper",
        detail: "Approve RemotePad's helper in Login Items so it can capture the remote's voice.",
        ok: false, buttonTitle: "Allow in Login Items…", action: #selector(allowHelper)))
    case .needsInstall:
      stack.addArrangedSubview(row(
        title: "Dictation Helper & Driver",
        detail: "Installs the privileged helper and the “Siri Remote” virtual microphone (brief audio restart).",
        ok: false, buttonTitle: "Install…", action: #selector(installAll)))
    case .driverMissing:
      stack.addArrangedSubview(row(
        title: "Siri Remote Mic Driver",
        detail: "System Dictation listens to the remote through this virtual microphone.",
        ok: false, buttonTitle: "Install Driver…", action: #selector(installDriverAction)))
    }
    // Size the window to its content (title + subtitle + rows + Done button).
    if let window, let contentStack {
      let target = max(contentStack.fittingSize.height + 76, 240)
      var f = window.frame
      if abs(f.height - target) > 1 {
        f.origin.y -= target - f.height
        f.size.height = target
        window.setFrame(f, display: true)
      }
    }
  }

  private func buildWindow() {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 460, height: 360),
      styleMask: [.titled, .closable, .miniaturizable],
      backing: .buffered, defer: false)
    window.title = "Set Up RemotePad"
    window.isReleasedWhenClosed = false
    window.center()

    let title = NSTextField(labelWithString: "RemotePad needs a few permissions")
    title.font = .boldSystemFont(ofSize: 15)
    let subtitle = NSTextField(wrappingLabelWithString:
      "Grant each item below, then hold Siri and speak — or just close this window and use the "
      + "menu-bar icon's “Allow …” shortcuts anytime.")
    subtitle.textColor = .secondaryLabelColor

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 14
    self.stack = stack

    let done = NSButton(title: "Done", target: self, action: #selector(done))
    done.bezelStyle = .rounded
    done.keyEquivalent = "\r"
    done.translatesAutoresizingMaskIntoConstraints = false
    window.contentView?.addSubview(done)

    let content = NSStackView(views: [title, subtitle, stack])
    content.orientation = .vertical
    content.alignment = .leading
    content.spacing = 12
    content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 12, right: 20)
    content.translatesAutoresizingMaskIntoConstraints = false
    window.contentView?.addSubview(content)
    NSLayoutConstraint.activate([
      content.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
      content.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
      content.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
      content.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -12),
      done.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -20),
      done.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor, constant: -16),
    ])
    self.contentStack = content
    self.window = window
  }

  private func row(title: String, detail: String, ok: Bool, buttonTitle: String?, action: Selector?) -> NSView {
    let iconName = ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    let icon = NSImageView(image: NSImage(systemSymbolName: iconName, accessibilityDescription: nil)!)
    icon.contentTintColor = ok ? .systemGreen : .systemOrange
    icon.translatesAutoresizingMaskIntoConstraints = false
    icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
    icon.heightAnchor.constraint(equalToConstant: 20).isActive = true

    let titleField = NSTextField(labelWithString: title)
    titleField.font = .boldSystemFont(ofSize: 13)

    // Header line: icon + title on the left, action button trailing (never clipped:
    // the detail text below is width-capped and the window is sized for this row).
    let header = NSStackView(views: [icon, titleField])
    header.orientation = .horizontal
    header.alignment = .centerY
    header.spacing = 8
    if let buttonTitle, let action {
      let spacer = NSView()
      spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
      spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      let button = NSButton(title: buttonTitle, target: self, action: action)
      button.bezelStyle = .rounded
      button.controlSize = .small
      button.setContentHuggingPriority(.required, for: .horizontal)
      header.addArrangedSubview(spacer)
      header.addArrangedSubview(button)
    }

    let detailField = NSTextField(wrappingLabelWithString: detail)
    detailField.textColor = .secondaryLabelColor
    detailField.font = .systemFont(ofSize: 12)
    detailField.preferredMaxLayoutWidth = 380

    let indent = NSView()
    indent.widthAnchor.constraint(equalToConstant: 28).isActive = true
    let detailRow = NSStackView(views: [indent, detailField])
    detailRow.orientation = .horizontal
    detailRow.alignment = .top
    detailRow.spacing = 0

    let rowStack = NSStackView(views: [header, detailRow])
    rowStack.orientation = .vertical
    rowStack.alignment = .leading
    rowStack.spacing = 3
    // Full content width (window 460 - 20pt insets): header button sits inside it.
    rowStack.widthAnchor.constraint(equalToConstant: 420).isActive = true
    return rowStack
  }

  @objc private func openAccessibility() { cb.openAccessibility() }
  @objc private func openInputMonitoring() { cb.openInputMonitoring() }
  @objc private func allowHelper() { cb.allowHelper() }
  @objc private func installAll() { cb.installAll { [weak self] _ in self?.refresh() } }
  @objc private func installDriverAction() { cb.installDriver { [weak self] _ in self?.refresh() } }
  @objc private func done() { window?.close() }
}
