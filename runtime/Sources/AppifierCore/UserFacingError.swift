import Foundation

/// An error written for the person using the app: what happened in one
/// sentence, then what to do about it or the technical reason.
public struct UserFacingError: LocalizedError, Sendable {
    public let message: String
    public let detail: String

    public init(_ message: String, detail: String = "") {
        self.message = message
        self.detail = detail
    }

    /// Wraps an unexpected error, unless it is already written for people.
    public init(_ message: String, cause: any Error) {
        self = cause as? UserFacingError ?? UserFacingError(message, detail: String(describing: cause))
    }

    public var errorDescription: String? { message }
    public var recoverySuggestion: String? { detail.isEmpty ? nil : detail }
    /// AppKit writes this after its own "The document could not be opened."
    public var failureReason: String? { message }
}
