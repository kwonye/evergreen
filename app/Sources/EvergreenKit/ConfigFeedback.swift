import Foundation

/// User-facing recovery text and the full diagnostic for an explicitly opened troubleshooting view.
public struct ConfigFeedback: Sendable {
    public let message: String
    public let diagnostic: String

    public static func loadFailure(_ error: Error) -> Self {
        let message: String
        if error is ConfigError {
            message = "Evergreen couldn’t read your saved settings. Evergreen hasn’t changed them. If you recently edited them outside the app, undo that edit and reload."
        } else {
            message = "Evergreen couldn’t open your saved settings. Check that it can access them, then reload."
        }
        return Self(message: message, diagnostic: error.localizedDescription)
    }

    public static func saveFailure(_ error: Error) -> Self {
        let message: String
        if let error = error as? ConfigError {
            switch error {
            case .invalidJSON, .notAnObject, .unexpectedType:
                message = "Your changes weren’t saved because Evergreen couldn’t read your saved settings. Reload before trying again."
            case .invalidSettings:
                message = "Your changes weren’t saved. Review your update and schedule settings, then try again."
            }
        } else if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            message = "Your changes weren’t saved. Free up some space on your Mac and try again."
        } else {
            message = "Your changes weren’t saved. Check that Evergreen can access your settings and try again."
        }
        return Self(message: message, diagnostic: error.localizedDescription)
    }
}
