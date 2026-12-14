import Foundation

extension String {
    /// This English text in the listener's language, from `Localizable.xcstrings`; the text itself when it has no
    /// translation. For text the app holds as a `String` (computed labels, toasts, helper views' titles), which
    /// SwiftUI doesn't look up the way it looks up a literal.
    var localized: String { NSLocalizedString(self, comment: "") }

    /// A translated format ("Playing on %@") filled in with `arguments`.
    static func localized(_ format: String, _ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(format, comment: ""), locale: .current, arguments: arguments)
    }
}
