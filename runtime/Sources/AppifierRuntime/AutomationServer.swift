import AppifierCore
import SwiftUI
import WebKit

/// Lets the end-to-end test drive the real app.
///
/// Only apps built with `--automation` start it, because it can read everything
/// the page shows. It listens on the unix socket named in the environment; each
/// line is a JSON request and gets one line of JSON back.
final class AutomationServer {
    /// Notes an error that the app is about to show. It goes in a file next to the
    /// socket, because the app does not answer requests while an alert is open.
    static func record(alert: UserFacingError) {
        guard Libraries.shared.environment.manifest.configuration.automation, let path = ProcessInfo.processInfo.environment["APPIFIER_AUTOMATION_SOCKET"] else { return }
        try? Data("\(alert.message)\n\(alert.detail)".utf8).write(to: URL(filePath: path + ".alert"), options: .atomic)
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
        // Requests are about the library that was opened first, unless they say which.
        let libraries = Libraries.shared, index = request["document"] as? Int ?? 0
        let library = libraries.open.indices.contains(index) ? libraries.open[index] : nil
        func argument(_ name: String) throws -> String {
            guard let value = request[name] as? String else { throw UserFacingError("missing \(name)") }
            return value
        }
        switch request["command"] as? String {
        case "create":
            try await libraries.create(at: URL(filePath: argument("path")), password: request["password"] as? String)
        case "open":
            try await NSDocumentController.shared.openDocument(withContentsOf: URL(filePath: argument("path")), display: true)
        case "new-panel":
            libraries.askForNewLibrary()
        case "show-logs":
            library?.showLogs()
        case "change-password":
            library?.newPasswordReason = .wanted
        case "windows":
            return NSApp.windows.filter(\.isVisible).map { ["number": $0.windowNumber, "title": $0.title] as [String: Any] }
        case "click":
            try click(request)
        case "type":
            type(try argument("text"), in: library)
        case "panel-open":
            return libraries.panel?.panel.isVisible == true ? libraries.panel?.panel.windowNumber ?? 0 : 0
        case "cancel-panel":
            libraries.panel?.panel.cancel(nil)
            while libraries.panel != nil { try await Task.sleep(for: .milliseconds(50)) }
        case "fill-panel":
            return try fillPanel(request, to: URL(filePath: argument("path")))
        case "recent":
            return NSDocumentController.shared.recentDocumentURLs.map { $0.path(percentEncoded: false) }
        case "dismiss-alert":
            guard let button = NSApp.modalWindow?.defaultButtonCell?.controlView as? NSButton else { throw UserFacingError("no alert") }
            button.performClick(nil)
        case "restart":
            await library?.session?.restart()
        case "shown-logs":
            return library?.shownLogs ?? ""
        case "state":
            return await state(of: library)
        case "javascript":
            guard let webView = library?.browser?.webView else { throw UserFacingError("no page") }
            return try await webView.callAsyncJavaScript(argument("code"), contentWorld: .page) ?? NSNull()
        case "screenshot":
            try await screenshot(of: library, to: URL(filePath: argument("path")))
        case "crash":
            try await library?.session?.crash(service: argument("service"))
        case "run":
            guard let command = request["arguments"] as? [String], let session = library?.session else { throw UserFacingError("missing arguments") }
            let result = try await session.run(command, in: argument("service"), timeout: 60)
            return ["status": Int(result.status), "output": result.output] as [String: Any]
        case "neighbour":
            // Starts it on first use, then tries every address it is given.
            guard let session = library?.session, let addresses = request["addresses"] as? [String] else { throw UserFacingError("missing addresses") }
            let neighbour = if let existing = self.neighbour { existing } else { try await session.neighbour() }
            self.neighbour = neighbour
            var results: [String: String] = [:]
            for address in addresses { results[address] = try await neighbour.connect(to: address) }
            return results
        case "close":
            window(of: library)?.performClose(nil)
        default:
            throw UserFacingError("unknown command")
        }
        return true
    }

    private func window(of library: Library?) -> NSWindow? {
        guard let library else { return nil }
        return library.browser?.webView.window ?? library.document?.windowControllers.first?.window
    }

    // Events go right to the window, because checks run in the background, where
    // nobody's typing is disturbed. From there they take the way of real ones.

    /// Clicks somewhere in a window, with x and y from 0 to 1 from the top left.
    private func click(_ request: [String: Any]) throws {
        guard let window = NSApp.window(withWindowNumber: request["window"] as? Int ?? 0), let x = request["x"] as? Double, let y = request["y"] as? Double
        else { throw UserFacingError("no window") }
        let point = NSPoint(x: x * window.frame.width, y: (1 - y) * window.frame.height)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            // A button waits for the second one while it handles the first.
            if let event { type == .leftMouseDown ? NSApp.postEvent(event, atStart: false) : window.postEvent(event, atStart: false) }
        }
    }

    /// Types into whatever has the focus in the library's window. Return, Tab and
    /// Escape work too.
    private func type(_ text: String, in library: Library?) {
        guard let window = window(of: library), case let target = window.attachedSheet ?? window else { return }
        for character in text {
            let code: UInt16 = ["\r": 36, "\t": 48, "\u{3}": 76, "\u{1b}": 53][character] ?? 0
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                    context: nil, characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: code)
                if let event, type == .keyUp || !target.performKeyEquivalent(with: event) { target.sendEvent(event) }
            }
        }
    }

    /// Fills in the dialog for a new library and does what its button does. The
    /// button itself belongs to macOS, in another process, so tests cannot press it.
    private func fillPanel(_ request: [String: Any], to url: URL) throws -> Any {
        guard let panel = Libraries.shared.panel, panel.panel.isVisible else { throw UserFacingError("no dialog") }
        if let isEncrypted = request["encrypt"] as? Bool { panel.options?.isEncrypted = isEncrypted }
        panel.options?.fields.text = request["password"] as? String ?? ""
        panel.options?.fields.repeated = request["repeated"] as? String ?? request["password"] as? String ?? ""
        do {
            try panel.panel(panel.panel, validate: url)
        } catch {
            return ["problem": error.text]
        }
        panel.automatedURL = url
        panel.finish(.OK)
        panel.panel.cancel(nil)
        return ["problem": ""]
    }

    private func state(of library: Library?) async -> [String: Any] {
        var result: [String: Any] = ["pid": getpid(), "active": NSApp.isActive, "key": NSApp.keyWindow?.title ?? "", "windows": NSApp.windows.filter(\.isVisible).map(\.title)]
        guard let library else {
            result["state"] = "none"
            return result
        }
        result["path"] = library.url?.path(percentEncoded: false) ?? ""
        result["proxy"] = window(of: library)?.representedURL?.path(percentEncoded: false) ?? ""
        result["edited"] = library.document?.isDocumentEdited ?? false
        result["dialog"] = library.newPasswordReason != nil || library.browser?.question != nil
        switch library.phase {
        case .opening, .started: result["state"] = "opening"
        case .locked:
            result["state"] = "locked"
            result["dialog"] = true
        case .closed: result["state"] = "stopped"
        case .failed(let error):
            result["state"] = "failed"
            result["message"] = "\(error.message)\n\(error.detail)"
        }
        guard let session = library.session else { return result }
        switch session.state {
        case .starting(let message, let detail, let fraction):
            result["state"] = "starting"
            result["message"] = "\(message) \(detail)"
            result["fraction"] = fraction ?? NSNull()
        case .running(let transport):
            result["state"] = "running"
            result["port"] = (transport as? LoopbackProxy)?.port ?? 0
            let frontend = Libraries.shared.environment.manifest.configuration.frontend
            result["frontend"] = [frontend.service, frontend.port] as [Any]
        case .failed(let error):
            result["state"] = "failed"
            result["message"] = "\(error.message)\n\(error.detail)"
        case .stopping: result["state"] = "stopping"
        case .stopped: result["state"] = "stopped"
        }
        result["logs"] = session.logDirectory?.path(percentEncoded: false) ?? NSNull()
        result["encrypted"] = library.package?.isEncrypted ?? false
        result["services"] = await session.serviceStatuses.mapValues { status in
            ["phase": "\(status.phase)", "health": status.health.rawValue, "restarts": status.restarts] as [String: Any]
        }
        result["downloads"] = library.browser?.finishedDownloads.map { $0.path(percentEncoded: false) } ?? []
        return result
    }

    /// Makes pages work normally although nobody can see them, for example because
    /// the screen is locked. WebKit would pause their animations and drawing.
    static func keepActive(_ webView: WKWebView) {
        let key = "windowOcclusionDetectionEnabled"  // Not public, so only for tests.
        if webView.responds(to: Selector(("_setWindowOcclusionDetectionEnabled:"))) { webView.setValue(false, forKey: key) }
    }

    /// Draws the window, title bar included, without screen recording rights.
    private func screenshot(of library: Library?, to file: URL) async throws {
        let dialog = Libraries.shared.panel?.panel.accessoryView?.window ?? window(of: library)?.attachedSheet
        let window = dialog ?? window(of: library) ?? NSApp.windows.first { $0.isVisible }
        guard let frame = window?.contentView?.superview,
            let image = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
        else { throw UserFacingError("no window") }
        frame.cacheDisplay(in: frame.bounds, to: image)
        if dialog == nil, let webView = library?.browser?.webView {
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
