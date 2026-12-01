import AppKit

// The two small windows of the menu's OAuth items: Settings' Public Address…, and the code of Connect an Assistant….

private let windowWidth: CGFloat = 360

@MainActor
private func label(_ text: String, size: CGFloat = NSFont.systemFontSize, secondary: Bool = false) -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: size)
    label.textColor = secondary ? .secondaryLabelColor : .labelColor
    label.preferredMaxLayoutWidth = windowWidth
    return label
}

@MainActor
private func smallPanel(_ title: String, _ content: NSView) -> NSPanel {
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
    panel.title = title
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    content.translatesAutoresizingMaskIntoConstraints = false
    let view = NSView()
    view.addSubview(content)
    NSLayoutConstraint.activate([
        content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
        content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
        content.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
        content.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
        content.widthAnchor.constraint(equalToConstant: windowWidth),
    ])
    panel.contentView = view
    return panel
}

/// The panel as tall as its content is now, with a line shown or hidden since, and centred the first time it shows.
@MainActor
private func present(_ panel: NSPanel) {
    if let view = panel.contentView {
        view.layoutSubtreeIfNeeded()
        panel.setContentSize(view.fittingSize)
    }
    NSApp.activate()
    if !panel.isVisible { panel.center() }
    panel.makeKeyAndOrderFront(nil)
}

@MainActor
private func stack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    return stack
}

@MainActor
private func buttons(_ buttons: [NSButton]) -> NSStackView {
    let row = NSStackView()
    row.orientation = .horizontal
    row.spacing = 12
    row.setViews(buttons, in: .trailing)
    return row
}

/// Settings' Public Address…: the field, what it is for, and a problem with what was typed, shown under it. Save
/// writes nothing while there is one.
@MainActor
final class AddressWindow: NSObject {
    private let field = NSTextField()
    private let problem = label("", size: NSFont.smallSystemFontSize)
    private var window: NSPanel!
    private let save: (String?) -> Void

    /// `save` gets the origin, or nil for none, once it is one the server takes.
    init(save: @escaping (String?) -> Void) {
        self.save = save
        super.init()
        field.placeholderString = "https://your-mac.tailnet.ts.net"
        problem.textColor = .systemRed
        problem.isHidden = true
        let explanation = label("Assistants like Claude and ChatGPT connect to Iris through this address. It must be an "
            + "https address that reaches this Mac, such as one Tailscale Funnel gives it; Iris does not set that up. "
            + "Leave it empty to turn this off.", size: NSFont.smallSystemFontSize, secondary: true)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelled))
        cancel.keyEquivalent = "\u{1b}"
        let saveButton = NSButton(title: "Save", target: self, action: #selector(saved))
        saveButton.keyEquivalent = "\r"
        let row = buttons([cancel, saveButton])
        let content = stack([label("Public Address"), field, problem, explanation, row])
        content.setCustomSpacing(16, after: explanation)
        NSLayoutConstraint.activate([
            field.widthAnchor.constraint(equalTo: content.widthAnchor),
            row.widthAnchor.constraint(equalTo: content.widthAnchor),
        ])
        window = smallPanel("Public Address", content)
    }

    /// `problem`: what is wrong with the address set now, shown under the field.
    func show(current: String?, problem shown: String? = nil) {
        field.stringValue = current ?? ""
        problem.stringValue = shown ?? ""
        problem.isHidden = shown == nil
        present(window)
        window.makeFirstResponder(field)
    }

    @objc private func saved() {
        do {
            let address = try publicAddress(field.stringValue)
            window.close()
            save(address)
        } catch {
            problem.stringValue = "\(error)"
            problem.isHidden = false
            present(window)
        }
    }

    @objc private func cancelled() { window.close() }
}

/// Connect an Assistant…'s code: what to do, the code, and when it stops working. Closing it leaves the pairing window
/// open; Stop closes both, the pairing window only while it is still this code's. The code is held here only while
/// it is shown.
@MainActor
final class ConnectWindow: NSObject, NSWindowDelegate {
    private let address = label("")
    private let code = NSTextField(labelWithString: "")
    private let state = label("", size: NSFont.smallSystemFontSize, secondary: true)
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private var window: NSPanel!
    private var digest: String?
    private var timer: Timer?
    // The assistants signed in when the code was shown, and whether one has been added since.
    private var known: Set<String>?
    private var grew = false
    private let stop: (String) -> Void
    private let ended: () -> Void
    // The pairing file, read off the main thread, to see when the code stops working; one check per code, so an answer
    // read before a new code was made is never taken for it.
    private var check: BackgroundCheck<Result<PairingWindow?, Error>>?

    /// `stop` closes the pairing window of the code with this digest; `ended` is told once the code no longer works.
    init(stop: @escaping (String) -> Void, ended: @escaping () -> Void) {
        self.stop = stop
        self.ended = ended
        super.init()
        address.isSelectable = true
        code.font = .monospacedSystemFont(ofSize: 28, weight: .medium)
        code.isSelectable = true
        let copy = NSButton(title: "Copy Code", target: self, action: #selector(copied))
        stopButton.target = self
        stopButton.action = #selector(stopped)
        let row = buttons([copy, stopButton])
        let content = stack([
            label("1. In the assistant, add a connector with this address:"), address,
            label("2. Sign in when it opens Iris's page in your browser."),
            label("3. Type this code there:"), code, state, row,
        ])
        content.setCustomSpacing(16, after: state)
        row.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        window = smallPanel("Connect an Assistant", content)
        window.delegate = self
    }

    var isShown: Bool { window.isVisible }

    /// A new window's code, replacing any shown. `known`: the keys of the assistants signed in now.
    func show(code shown: String, closesAt: Int, origin: String, known: Set<String>) {
        address.stringValue = protectedResource(origin)
        code.stringValue = shownPairingCode(shown)
        let expected = tokenDigest(shown)
        digest = expected
        self.known = known
        grew = false
        let time = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(closesAt)), dateStyle: .none,
                                                 timeStyle: .short)
        state.stringValue = "It works once, until \(time)."
        stopButton.title = "Stop"
        check = BackgroundCheck(compute: { Result { try readPairingWindow(pairingPath(defaultStateDir)) } }) {
            [weak self] in self?.show(window: $0, for: expected)
        }
        timer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check?.start() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        present(window)
    }

    /// The assistants as just read: one not signed in when the code was shown is taken as signed in with it.
    func assistantsRead(_ keys: Set<String>) {
        guard let known, !keys.isSubset(of: known) else { return }
        grew = true
        if digest == nil { showEnded() }
    }

    // Signed in, expired, closed or replaced: this code is done. A file that could not be read says nothing.
    private func show(window read: Result<PairingWindow?, Error>, for expected: String) {
        guard let digest, digest == expected, case .success(let open) = read else { return }
        if let open, open.sha256 == digest, open.isOpen(at: Int(Date().timeIntervalSince1970)) { return }
        self.digest = nil
        timer?.invalidate()
        timer = nil
        stopButton.title = "Done"
        showEnded()
        ended()
    }

    private func showEnded() {
        state.stringValue = "This code no longer works." + (grew ? " An assistant that signed in with it is in the menu." : "")
    }

    // Marked for clipboard managers as concealed and transient, so none keeps it.
    @objc private func copied() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(code.stringValue, forType: .string)
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
        }
    }

    /// Stop: the pairing window, while it is still this code's, and this window.
    @objc func stopped() {
        if let digest { stop(digest) }
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        check = nil
        digest = nil
        known = nil
        code.stringValue = ""
    }
}

/// Cut, Copy, Paste and Select All, which a text field gets only through the main menu; a menu bar app shows none.
@MainActor
func editMainMenu() -> NSMenu {
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let item = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
    item.submenu = edit
    let main = NSMenu()
    main.addItem(item)
    return main
}
