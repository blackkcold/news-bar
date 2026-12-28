import Foundation

/// Stable v1 reading-event names and local learning weights.
/// Consent and persistence are host responsibilities, not implied by this type.
package enum InterestEventKind: String, Codable, Sendable {
    case impression, opened, browsed, qualifiedRead, deepRead, externalHandoff, failed, blocked
    package var strength: Double {
        switch self {
        case .opened: return 0.15
        case .browsed: return 0.25
        case .qualifiedRead: return 1
        case .deepRead: return 1.5
        default: return 0
        }
    }
}
