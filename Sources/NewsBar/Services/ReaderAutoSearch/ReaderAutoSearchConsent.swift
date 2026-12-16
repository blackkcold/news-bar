import Foundation

/// The reader's explicit decision about the side window's automatic web
/// enhancement.
///
/// `notAsked` is the only default: a configured API key, an old AI privacy
/// acknowledgement or the presence of search providers never counts as
/// consent. `off` hides the enhancement entirely, `localOnly` keeps every
/// keystroke on the device, and `granted` allows one submitted query to look
/// up the web and, when AI is available, to summarise the pages it read.
enum ReaderAutoSearchConsent: String, Sendable, Equatable, CaseIterable {
    case notAsked
    case off
    case localOnly
    case granted

    /// Choices offered in Settings. `notAsked` is a state, not an option.
    static let settingsChoices: [ReaderAutoSearchConsent] = [.off, .localOnly, .granted]

    /// True only for a real grant. Everything else keeps the session offline.
    var allowsExternalDispatch: Bool { self == .granted }

    /// `off` removes the automatic path; the other states keep its entry.
    var offersAutomaticSearch: Bool { self != .off }
}
