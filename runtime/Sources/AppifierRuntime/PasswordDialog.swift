import AppifierCore
import AppKit

/// Asks for the password of a document, or for a new one. It stays open until the
/// password works or the user cancels.
@MainActor
final class PasswordDialog: NSWindowController {
    enum Kind { case existing, new }

    /// For automated tests only.
    private(set) static weak var current: PasswordDialog?

    let existing = NSSecureTextField()
    let new = NewPasswordView()
    let accept: NSButton
    let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    let message: String
    let problem = NSTextField.note("", color: .systemRed)
    private let kind: Kind
    private let spinner = NSProgressIndicator()
    private var submit: ((String) async throws -> Void)?
    private var finish: CheckedContinuation<Bool, Never>?

    init(_ kind: Kind, title: String, message: String, button: String) {
        self.kind = kind
        self.message = message
        accept = NSButton(title: button, target: nil, action: nil)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = NSApp.mainMenu?.items.first?.submenu?.title ?? ""
        super.init(window: window)

        let heading = NSTextField(wrappingLabelWithString: title)
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        heading.isSelectable = false
        heading.preferredMaxLayoutWidth = NewPasswordView.width
        existing.placeholderString = "Password"
        existing.setAccessibilityLabel("Password")
        existing.widthAnchor.constraint(equalToConstant: 300).isActive = true
        problem.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        accept.keyEquivalent = "\r"
        cancel.keyEquivalent = "\u{1b}"
        for (button, action) in [(accept, #selector(acceptPressed)), (cancel, #selector(cancelPressed))] {
            button.target = self
            button.action = action
        }
        let buttons = NSStackView()
        for view in [spinner, cancel, accept] { buttons.addView(view, in: .trailing) }
        let content = NSStackView(views: [heading, NSTextField.note(message), kind == .existing ? existing : new, problem, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20).isActive = true
        content.widthAnchor.constraint(equalToConstant: NewPasswordView.width + 40).isActive = true
        window.contentView = content
        window.initialFirstResponder = kind == .existing ? existing : new.password
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows the dialog, on top of a window if there is one. An error from `submit`
    /// is shown in it. Returns false if the user cancels.
    func run(over parent: NSWindow? = nil, submit: @escaping (String) async throws -> Void) async -> Bool {
        guard let window else { return false }
        self.submit = submit
        Self.current = self
        show(window, over: parent)
        let isAccepted = await withCheckedContinuation { finish = $0 }
        if let parent { parent.endSheet(window) }
        close()
        return isAccepted
    }

    private func show(_ window: NSWindow, over parent: NSWindow?) {
        if let parent { return parent.beginSheet(window) }
        window.center()
        showWindow(nil)
        NSApp.activate()
    }

    @objc private func acceptPressed() {
        guard let submit else { return }
        let password: String
        switch kind {
        case .existing: password = existing.stringValue
        case .new:
            guard let valid = try? new.validated() else { return }
            password = valid
        }
        setBusy(true)
        problem.isHidden = true
        Task {
            do {
                try await submit(password)
                end(true)
            } catch {
                let error = UserFacingError("That did not work.", cause: error)
                problem.stringValue = "\(error.message) \(error.detail)"
                problem.isHidden = false
                setBusy(false)
                window?.makeFirstResponder(kind == .existing ? existing : new.password)
            }
        }
    }

    @objc private func cancelPressed() { end(false) }

    private func end(_ isAccepted: Bool) {
        finish?.resume(returning: isAccepted)
        finish = nil
    }

    private func setBusy(_ isBusy: Bool) {
        for control in [existing, new.password, new.repeated, accept, cancel] as [NSControl] { control.isEnabled = !isBusy }
        if isBusy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }
}
