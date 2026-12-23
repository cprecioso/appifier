import AppifierCore
import SwiftUI

/// The window of a library: progress while it starts, then the web page.
struct LibraryView: View {
    let url: URL?
    @State private var library: Library
    @Environment(\.appearsActive) private var isActive
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow

    init(url: URL?) {
        self.url = url
        _library = State(initialValue: Library(url: url))
    }

    var body: some View {
        content
            .frame(minWidth: 480, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
            .task {
                dismissWindow(id: "welcome")
                library.openLogs = { openWindow(id: "logs", value: library.id) }
                await library.open()
            }
            .onChange(of: url) { library.url = url }
            .onChange(of: library.isClosed) { dismiss() }
            .onDisappear { Task { await library.close() } }
            .sheet(item: $library.newPasswordReason) { NewPasswordSheet(library: library, name: url?.deletingPathExtension().lastPathComponent ?? "", reason: $0) }
            .onChange(of: isActive, initial: true) { Libraries.shared.frontLibrary.follow(library, isActive) }
    }

    @ViewBuilder private var content: some View {
        if let browser = library.browser {
            BrowserView(browser: browser)
        } else {
            switch library.phase {
            case .opening: StatusView(state: .starting(message: "Opening…", detail: "", fraction: nil))
            case .started(let state): StatusView(state: state, retry: retry, showLogs: { library.showLogs() })
            case .failed(let error): StatusView(state: .failed(error), retry: retry)
            case .closed: StatusView(state: .stopped)
            case .locked(let lock):
                UnlockView(name: lock.name) { try await library.unlock(lock, password: $0) } cancel: {
                    openWindow(id: "welcome")
                    dismiss()
                }
            }
        }
    }

    private func retry() {
        Task { if let session = library.session { await session.start() } else { await library.open() } }
    }
}

extension Library {
    var isClosed: Bool { if case .closed = phase { true } else { false } }
}

extension Library.NewPasswordReason: Identifiable {
    var id: Self { self }
}

/// The logs of an encrypted library.
struct LogsView: View {
    let library: Library
    @State private var text = ""

    var body: some View {
        ScrollView {
            Text(text).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .defaultScrollAnchor(.bottom)
        .navigationTitle("Logs of \(library.url?.deletingPathExtension().lastPathComponent ?? "")")
        .task {
            text = await library.session?.logText() ?? ""
            library.shownLogs = text
        }
    }
}
