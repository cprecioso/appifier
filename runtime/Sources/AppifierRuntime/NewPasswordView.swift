import AppifierCore
import AppKit

/// Two fields for a new password, and what the user has to know about it.
@MainActor
final class NewPasswordView: NSStackView {
    static let minimumLength = 12
    static let width: CGFloat = 360

    let password = NSSecureTextField()
    let repeated = NSSecureTextField()
    let problem = NSTextField.note("", color: .systemRed)

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Password:"), password],
            [NSTextField(labelWithString: "Repeat:"), repeated],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 8
        for field in [password, repeated] { field.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        password.placeholderString = "At least \(Self.minimumLength) characters"
        password.setAccessibilityLabel("Password")
        repeated.setAccessibilityLabel("Repeat password")
        let warning = NSTextField.note(
            "This Mac opens the library without asking. On another Mac, or if this Mac loses its Keychain, you need this password. "
                + "If you lose both, nobody can recover the library.")
        for view in [grid, problem, warning] { addArrangedSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The new password, or an error that says what is wrong with it.
    func validated() throws -> String {
        do {
            guard password.stringValue.count >= Self.minimumLength else {
                throw UserFacingError("The password is too short.", detail: "Use at least \(Self.minimumLength) characters.")
            }
            guard password.stringValue == repeated.stringValue else {
                throw UserFacingError("The passwords are not the same.", detail: "Type the same password in both fields.")
            }
            show(nil)
            return password.stringValue
        } catch let error as UserFacingError {
            show("\(error.message) \(error.detail)")
            throw error
        }
    }

    /// The text always has its space, because the save dialog does not grow for it.
    private func show(_ text: String?) { problem.stringValue = text ?? "" }
}

/// What the save dialog of a new document adds: whether to encrypt it.
@MainActor
final class EncryptionOptionsView: NSStackView, NSOpenSavePanelDelegate {
    let checkbox = NSButton(checkboxWithTitle: "Encrypt this library with a password", target: nil, action: nil)
    let fields = NewPasswordView()

    init(isRequired: Bool) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 10
        edgeInsets = NSEdgeInsets(top: 14, left: 20, bottom: 14, right: 20)
        widthAnchor.constraint(equalToConstant: NewPasswordView.width + 40).isActive = true
        checkbox.state = isRequired ? .on : .off
        checkbox.target = self
        checkbox.action = #selector(toggle)
        if !isRequired { addArrangedSubview(checkbox) }
        addArrangedSubview(fields)
        fields.isHidden = !isRequired
        resize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func toggle() {
        fields.isHidden = checkbox.state == .off
        resize()
        if !fields.isHidden { window?.makeFirstResponder(fields.password) }
    }

    /// The dialog goes by the frame, not by constraints.
    private func resize() {
        layoutSubtreeIfNeeded()
        setFrameSize(fittingSize)
    }

    /// Nil when the library should not be encrypted.
    func password() throws -> String? { checkbox.state == .on ? try fields.validated() : nil }

    /// Keeps the dialog open, with everything in it, until the password is fine.
    func panel(_ sender: Any, validate url: URL) throws { _ = try password() }
}

extension NSTextField {
    /// Small text that wraps.
    static func note(_ text: String, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = color
        field.isSelectable = false
        field.preferredMaxLayoutWidth = NewPasswordView.width
        field.widthAnchor.constraint(lessThanOrEqualToConstant: NewPasswordView.width).isActive = true
        return field
    }
}
