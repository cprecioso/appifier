import AppifierCore
import SwiftUI

/// Asks for the password of a library.
struct UnlockView: View {
    let name: String
    let unlock: (String) async throws -> Void
    let cancel: () -> Void
    @State private var password = ""
    @State private var problem = ""
    @State private var isBusy = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enter the password for “\(name)”.").font(.headline)
            Text("This Mac will remember it.").foregroundStyle(.secondary)
            SecureField("Password", text: $password).focused($isFocused)
            ProblemText(problem)
            ButtonRow(isBusy: isBusy, title: "Open", cancel: cancel, accept: open)
        }
        .disabled(isBusy)
        .frame(width: NewPasswordFields.width)
        .onAppear { isFocused = true }
    }

    private func open() {
        isBusy = true
        Task {
            do { try await unlock(password) } catch { problem = error.text }
            isBusy = false
            isFocused = true
        }
    }
}

/// Asks for a new password of an open library.
struct NewPasswordSheet: View {
    let library: Library
    let name: String
    let reason: Library.NewPasswordReason
    @State private var password = NewPassword()
    @State private var isBusy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch reason {
            case .wanted:
                Text("Choose a new password for “\(name)”.").font(.headline)
                Text("Copies and backups you made before keep the old password.").foregroundStyle(.secondary)
            case .keyFileIsDamaged:
                Text("The password of “\(name)” no longer works.").font(.headline)
                Text("Its key file is damaged. This Mac can still open the library, so set a password again now.").foregroundStyle(.secondary)
            }
            NewPasswordFields(password: password)
            ButtonRow(isBusy: isBusy, title: "Change Password", cancel: { dismiss() }, accept: change)
        }
        .disabled(isBusy)
        .frame(width: NewPasswordFields.width)
        .padding(20)
    }

    private func change() {
        guard let text = try? password.validated() else { return }
        isBusy = true
        Task {
            do {
                try await library.package?.changePassword(to: text)
                dismiss()
            } catch {
                password.problem = error.text
                isBusy = false
            }
        }
    }
}

/// A new password while the user types it, twice.
@Observable
final class NewPassword {
    static let minimumLength = 12

    var text = ""
    var repeated = ""
    var problem = ""

    func validated() throws -> String {
        do {
            guard text.count >= Self.minimumLength else {
                throw UserFacingError("The password is too short.", detail: "Use at least \(Self.minimumLength) characters.")
            }
            guard text == repeated else {
                throw UserFacingError("The passwords are not the same.", detail: "Type the same password in both fields.")
            }
            problem = ""
            return text
        } catch {
            problem = error.text
            throw error
        }
    }
}

struct NewPasswordFields: View {
    static let width: CGFloat = 380

    @Bindable var password: NewPassword
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .trailingFirstTextBaseline) {
                GridRow {
                    Text("Password:")
                    SecureField("Password", text: $password.text, prompt: Text("At least \(NewPassword.minimumLength) characters")).focused($isFocused)
                }
                GridRow {
                    Text("Repeat:")
                    SecureField("Repeat password", text: $password.repeated, prompt: Text(""))
                }
            }
            .textFieldStyle(.roundedBorder)
            .onChange(of: password.problem) { if !password.problem.isEmpty { isFocused = true } }
            ProblemText(password.problem)
            Text(
                "This Mac opens the library without asking. On another Mac, or if this Mac loses its Keychain, you need this password. "
                    + "If you lose both, nobody can recover the library."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { isFocused = true }
    }
}

/// Always takes its space, so that nothing jumps when it appears.
private struct ProblemText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View { Text(text.isEmpty ? " " : text).font(.subheadline).foregroundStyle(.red) }
}

private struct ButtonRow: View {
    let isBusy: Bool
    let title: String
    let cancel: () -> Void
    let accept: () -> Void

    var body: some View {
        HStack {
            Spacer()
            if isBusy { ProgressView().controlSize(.small) }
            Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            Button(title, action: accept).keyboardShortcut(.defaultAction)
        }
    }
}

extension Error {
    /// For people, in one line.
    var text: String {
        let error = UserFacingError("That did not work.", cause: self)
        return error.detail.isEmpty ? error.message : "\(error.message) \(error.detail)"
    }
}
