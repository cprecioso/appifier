import Foundation

/// An error written for the person using the app: what happened in one
/// sentence, then what to do about it or the technical reason.
package struct UserFacingError: LocalizedError, Sendable {
    package let message: String
    package let detail: String

    package init(_ message: String, detail: String = "") {
        self.message = message
        self.detail = detail
    }

    /// Wraps an unexpected error, unless it is already written for people.
    package init(_ message: String, cause: any Error) {
        self = cause as? UserFacingError ?? UserFacingError(message, detail: String(describing: cause))
    }

    package var errorDescription: String? { message }
    package var recoverySuggestion: String? { detail.isEmpty ? nil : detail }
    /// AppKit writes this after its own "The document could not be opened."
    package var failureReason: String? { message }
}
