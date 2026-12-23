import AppKit
import AppifierCore
import WebKit

/// Lets the end-to-end test drive the real app.
///
/// Only apps built with `--automation` start it, because it can read everything
/// the page shows. It listens on the unix socket named in the environment; each
/// line is a JSON request and gets one line of JSON back.
@MainActor
final class AutomationServer {
    /// Notes an error that the app is about to show. It goes in a file next to the
    /// socket, because the app does not answer requests while an alert is open.
    func record(alert: NSError) {
        guard let path = ProcessInfo.processInfo.environment["APPIFIER_AUTOMATION_SOCKET"] else { return }
        let text = [alert.localizedDescription, alert.localizedRecoverySuggestion].compactMap(\.self).joined(separator: "\n")
        try? Data(text.utf8).write(to: URL(filePath: path + ".alert"), options: .atomic)
    }

    /// Nobody is there to allow access to the real one.
    static var downloadsDirectory: URL {
        ProcessInfo.processInfo.environment["APPIFIER_DOWNLOADS"].map { URL(filePath: $0) } ?? .downloadsDirectory
    }

    private var neighbour: NetworkNeighbour?
    private var source: (any DispatchSourceRead)?

    init?() {
        guard let path = ProcessInfo.processInfo.environment["APPIFIER_AUTOMATION_SOCKET"] else { return nil }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard listener >= 0, path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        unlink(path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(listener, 8) == 0 else { return nil }

        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        source.setEventHandler { [weak self] in
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            let handle = FileHandle(fileDescriptor: connection, closeOnDealloc: true)
            Task { await self?.serve(handle) }
        }
        source.resume()
        self.source = source
    }

    private func serve(_ connection: FileHandle) async {
        do {
            for try await line in connection.bytes.lines {
                let answer: [String: Any]
                do {
                    let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] ?? [:]
                    answer = ["result": try await perform(request)]
                } catch {
                    let details = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                    answer = ["error": details ?? "\(error)"]
                }
                var data = try JSONSerialization.data(withJSONObject: answer)
                data.append(UInt8(ascii: "\n"))
                try connection.write(contentsOf: data)
            }
        } catch {}  // The script went away.
    }

    private func perform(_ request: [String: Any]) async throws -> Any {
        // Requests are about the document that was opened first, unless they say which.
        let documents = NSDocumentController.shared.documents, index = request["document"] as? Int ?? 0
        let document = documents.indices.contains(index) ? documents[index] as? LibraryDocument : nil
        func argument(_ name: String) throws -> String {
            guard let value = request[name] as? String else { throw UserFacingError("missing \(name)") }
            return value
        }
        switch request["command"] as? String {
        case "create":
            try await controller?.createLibrary(at: URL(filePath: argument("path")), password: request["password"] as? String)
        case "open":
            _ = try await controller?.openDocument(withContentsOf: URL(filePath: argument("path")), display: true)
        case "new-panel":
            controller?.newDocument(nil)
        case "windows":
            return NSApp.windows.filter(\.isVisible).map { ["number": $0.windowNumber, "title": $0.title] as [String: Any] }
        case "click":
            try click(request)
        case "panel-open":
            return controller?.panel?.isVisible == true ? controller?.panel?.windowNumber ?? 0 : 0
        case "cancel-panel":
            controller?.panel?.cancel(nil)
            while controller?.panel != nil { try await Task.sleep(for: .milliseconds(50)) }
        case "fill-panel":
            return try fillPanel(request, to: URL(filePath: argument("path")))
        case "dialog":
            guard let dialog = PasswordDialog.current, dialog.window?.isVisible == true else { return NSNull() }
            let problems = [dialog.problem, dialog.new.problem].filter { !$0.isHidden }.map(\.stringValue)
            return ["message": dialog.message, "problem": problems.joined(), "busy": !dialog.accept.isEnabled] as [String: Any]
        case "answer-dialog":
            guard let dialog = PasswordDialog.current else { throw UserFacingError("no dialog") }
            guard let password = request["password"] as? String else {
                dialog.cancel.performClick(nil)
                break
            }
            dialog.existing.stringValue = password
            dialog.new.password.stringValue = password
            dialog.new.repeated.stringValue = request["repeated"] as? String ?? password
            dialog.accept.performClick(nil)
        case "recent":
            return NSDocumentController.shared.recentDocumentURLs.map { $0.path(percentEncoded: false) }
        case "dismiss-sheet":
            // Presses the first button.
            guard let sheet = document?.windowController?.window?.attachedSheet else { throw UserFacingError("no sheet") }
            sheet.sheetParent?.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        case "restart":
            await document?.session?.restart()
        case "change-password":
            document?.changePassword(nil)
        case "show-logs":
            document?.windowController?.showLogs(nil)
        case "shown-logs":
            return document?.windowController?.shownLogs ?? ""
        case "state":
            return await state(of: document)
        case "javascript":
            guard let webView = document?.windowController?.browser?.webView else { throw UserFacingError("no page") }
            return try await webView.callAsyncJavaScript(argument("code"), contentWorld: .page) ?? NSNull()
        case "screenshot":
            try await screenshot(of: document, to: URL(filePath: argument("path")))
        case "crash":
            try await document?.session?.crash(service: argument("service"))
        case "run":
            guard let command = request["arguments"] as? [String], let session = document?.session else { throw UserFacingError("missing arguments") }
            let result = try await session.run(command, in: argument("service"), timeout: 60)
            return ["status": Int(result.status), "output": result.output] as [String: Any]
        case "neighbour":
            // Starts it on first use, then tries every address it is given.
            guard let session = document?.session, let addresses = request["addresses"] as? [String] else { throw UserFacingError("missing addresses") }
            let neighbour = if let existing = self.neighbour { existing } else { try await session.neighbour() }
            self.neighbour = neighbour
            var results: [String: String] = [:]
            for address in addresses { results[address] = try await neighbour.connect(to: address) }
            return results
        case "close":
            document?.windowController?.window?.performClose(nil)
        default:
            throw UserFacingError("unknown command")
        }
        return true
    }

    private var controller: LibraryDocumentController? { NSDocumentController.shared as? LibraryDocumentController }

    /// Fills in the dialog for a new document and does what its button does. The
    /// button itself belongs to macOS, in another process, so tests cannot press it.
    /// Clicks somewhere in a window, with x and y from 0 to 1 from the top left. The
    /// events take the same way through the app as real ones.
    private func click(_ request: [String: Any]) throws {
        guard let window = NSApp.window(withWindowNumber: request["window"] as? Int ?? 0), let x = request["x"] as? Double, let y = request["y"] as? Double
        else { throw UserFacingError("no window") }
        let point = NSPoint(x: x * window.frame.width, y: (1 - y) * window.frame.height)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            if let event { NSApp.postEvent(event, atStart: false) }
        }
    }

    private func fillPanel(_ request: [String: Any], to url: URL) throws -> Any {
        guard let panel = controller?.panel, panel.isVisible else { throw UserFacingError("no dialog") }
        let options = panel.accessoryView as? EncryptionOptionsView
        if let options, let isEncrypted = request["encrypt"] as? Bool, isEncrypted != (options.checkbox.state == .on) { options.checkbox.performClick(nil) }
        options?.fields.password.stringValue = request["password"] as? String ?? ""
        options?.fields.repeated.stringValue = request["repeated"] as? String ?? request["password"] as? String ?? ""
        do {
            try options?.panel(panel, validate: url)
        } catch {
            return ["problem": "\(error)", "open": panel.isVisible] as [String: Any]
        }
        controller?.automatedURL = url
        NSApp.stopModal(withCode: .OK)
        return ["problem": ""]
    }

    private func state(of document: LibraryDocument?) async -> [String: Any] {
        var result: [String: Any] = ["pid": getpid(), "windows": NSApp.windows.filter(\.isVisible).map(\.title)]
        guard let document, let session = document.session else {
            result["state"] = "none"
            return result
        }
        switch session.state {
        case .starting(let message, let detail, let fraction):
            result["state"] = "starting"
            result["message"] = "\(message) \(detail)"
            result["fraction"] = fraction ?? NSNull()
        case .running(let transport):
            result["state"] = "running"
            result["port"] = (transport as? LoopbackProxy)?.port ?? 0
        case .failed(let error):
            result["state"] = "failed"
            result["message"] = "\(error.message)\n\(error.detail)"
        case .stopping: result["state"] = "stopping"
        case .stopped: result["state"] = "stopped"
        }
        result["path"] = document.fileURL?.path(percentEncoded: false) ?? ""
        result["proxy"] = document.windowController?.window?.representedURL?.path(percentEncoded: false) ?? ""
        result["logs"] = session.logDirectory?.path(percentEncoded: false) ?? NSNull()
        result["encrypted"] = document.library?.isEncrypted ?? false
        result["services"] = await session.serviceStatuses.mapValues { status in
            ["phase": "\(status.phase)", "health": status.health.rawValue, "restarts": status.restarts] as [String: Any]
        }
        result["downloads"] = document.windowController?.browser?.finishedDownloads.map { $0.path(percentEncoded: false) } ?? []
        return result
    }

    /// Makes pages work normally although nobody can see them, for example because
    /// the screen is locked. WebKit would pause their animations and drawing.
    static func keepActive(_ webView: WKWebView) {
        let key = "windowOcclusionDetectionEnabled"  // Not public, so only for tests.
        if webView.responds(to: Selector(("_setWindowOcclusionDetectionEnabled:"))) { webView.setValue(false, forKey: key) }
    }

    /// Draws the window, title bar included, without screen recording rights.
    private func screenshot(of document: LibraryDocument?, to file: URL) async throws {
        let controller = document?.windowController
        let dialog = [self.controller?.panel?.accessoryView?.window, PasswordDialog.current?.window].compactMap(\.self).first { $0.isVisible }
        let window = dialog ?? controller?.window ?? NSApp.windows.first { $0.isVisible }
        guard let frame = window?.contentView?.superview,
            let image = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
        else { throw UserFacingError("no window") }
        frame.cacheDisplay(in: frame.bounds, to: image)
        if dialog == nil, let webView = controller?.browser?.webView {
            // Web content is drawn by another process and has to be added.
            let page = try await webView.takeSnapshot(configuration: nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            page.draw(in: webView.convert(webView.bounds, to: frame))
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let data = image.representation(using: .png, properties: [:]) else { throw UserFacingError("no image") }
        try data.write(to: file)
    }
}
