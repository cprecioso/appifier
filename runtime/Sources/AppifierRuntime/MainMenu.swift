import AppKit
import WebKit

@MainActor
enum MainMenu {
    static func make(appName: String, canEncrypt: Bool) -> NSMenu {
        let main = NSMenu()
        add(to: main, title: appName, items: [
            item("About \(appName)", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Hide \(appName)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit \(appName)", #selector(NSApplication.terminate(_:)), "q"),
        ])
        add(to: main, title: "File", items: [
            item("New Library…", #selector(NSDocumentController.newDocument(_:)), "n"),
            item("Open…", #selector(NSDocumentController.openDocument(_:)), "o"),
            .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            item("Show Logs", #selector(LibraryWindowController.showLogs(_:))),
        ] + (canEncrypt ? [item("Change Password…", #selector(LibraryDocument.changePassword(_:)))] : []) + [
            .separator(),
            item("Print…", #selector(BrowserViewController.printPage(_:)), "p"),
        ])
        add(to: main, title: "Edit", items: [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        add(to: main, title: "View", items: [
            item("Back", #selector(WKWebView.goBack(_:)), "["),
            item("Forward", #selector(WKWebView.goForward(_:)), "]"),
            item("Reload Page", #selector(WKWebView.reload(_:)), "r"),
            .separator(),
            item("Actual Size", #selector(BrowserViewController.resetZoom(_:)), "0"),
            item("Zoom In", #selector(BrowserViewController.zoomIn(_:)), "+"),
            item("Zoom Out", #selector(BrowserViewController.zoomOut(_:)), "-"),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        NSApp.windowsMenu = add(to: main, title: "Window", items: [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        return main
    }

    @discardableResult
    private static func add(to main: NSMenu, title: String, items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.items = items
        let holder = NSMenuItem()
        holder.submenu = menu
        main.addItem(holder)
        return menu
    }

    private static func item(
        _ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }
}
