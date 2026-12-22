import AppifierCore
import SwiftUI

/// Shown instead of the web page while there is none.
struct StatusView: View {
    let appName: String
    let state: LibrarySession.State
    let retry: () -> Void
    let showLogs: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            content
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .starting(let message, let detail, let fraction):
            Text(message).font(.title2)
            progress(fraction)
            Text(detail).foregroundStyle(.secondary).monospacedDigit()
        case .stopping, .stopped, .running:
            Text("Closing \(appName)…").font(.title2)
            progress(nil)
            Text("Saving everything safely.").foregroundStyle(.secondary)
        case .failed(let error):
            Text(error.message).font(.title2)
            ScrollView {
                Text(error.detail)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: 640, maxHeight: 260)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Show Logs", action: showLogs)
                Button("Try Again", action: retry).keyboardShortcut(.defaultAction)
            }
        }
    }

    @ViewBuilder private func progress(_ fraction: Double?) -> some View {
        if let fraction {
            ProgressView(value: min(max(fraction, 0), 1)).frame(width: 320)
        } else {
            ProgressView().progressViewStyle(.linear).frame(width: 320)
        }
    }
}
