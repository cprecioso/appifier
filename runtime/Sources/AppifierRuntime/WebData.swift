import AppifierCore
import WebKit

/// Keeps the web data of an encrypted document in memory, and what matters of it
/// in the document: cookies, for logins, and local storage, for preferences.
/// WebKit would keep everything in files that anyone can read.
@MainActor
struct EncryptedWebData {
    let store = WKWebsiteDataStore.nonPersistent()
    private let library: LibraryPackage

    init(library: LibraryPackage) { self.library = library }

    private struct Saved: Codable {
        /// Property lists.
        var cookies: [Data]
        var localStorage: Data?
    }

    /// Without the data, pages work as on the first visit, so errors do not matter.
    func restore() async {
        guard let data = library.webData, let saved = try? PropertyListDecoder().decode(Saved.self, from: data) else { return }
        for cookie in saved.cookies.compactMap(Self.cookie) { await store.httpCookieStore.setCookie(cookie) }
        if let storage = saved.localStorage { try? await store.restoreData(storage) }
    }

    func save() async throws {
        // Cookies without a date end with the session, as in any browser.
        let cookies = await store.httpCookieStore.allCookies().filter { !$0.isSessionOnly }.compactMap(Self.data)
        let storage = try await store.fetchData(of: [WKWebsiteDataTypeLocalStorage])
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try library.save(webData: encoder.encode(Saved(cookies: cookies, localStorage: storage)))
    }

    private static func data(_ cookie: HTTPCookie) -> Data? {
        let properties = (cookie.properties ?? [:]).filter { PropertyListSerialization.propertyList($0.value, isValidFor: .binary) }
        return try? PropertyListSerialization.data(
            fromPropertyList: Dictionary(uniqueKeysWithValues: properties.map { ($0.key.rawValue, $0.value) }), format: .binary, options: 0)
    }

    private static func cookie(_ data: Data) -> HTTPCookie? {
        guard let properties = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return HTTPCookie(properties: Dictionary(uniqueKeysWithValues: properties.map { (HTTPCookiePropertyKey($0.key), $0.value) }))
    }
}
