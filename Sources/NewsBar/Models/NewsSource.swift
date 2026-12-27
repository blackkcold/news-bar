import Foundation
import NewsBarCore

// Preserve app-local spelling and UI labels; the kernel owns the Codable identity.
typealias NewsSource = NewsBarCore.NewsSource

extension NewsBarCore.NewsSource {
    var displayName: String {
        switch self {
        case .weibo: return L10n.string("source.weibo")
        case .bilibili: return L10n.string("source.bilibili")
        case let .rss(name, _): return name
        }
    }

    var iconName: String {
        switch self {
        case .weibo: return "safari"
        case .bilibili: return "play.rectangle"
        case .rss: return "antenna.radiowaves.left.and.right"
        }
    }
}
