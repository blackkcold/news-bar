import Foundation

/// Stored source identity. Presentation and localization stay in the frontend.
package enum NewsSource: Identifiable, Hashable, Codable, Sendable {
    case weibo
    case bilibili
    case rss(name: String, url: String)

    package var id: String {
        switch self {
        case .weibo: return "weibo"
        case .bilibili: return "bilibili"
        case let .rss(_, url): return url
        }
    }

    package var isBuiltIn: Bool {
        switch self {
        case .weibo, .bilibili: return true
        case .rss: return false
        }
    }
}

extension NewsSource {
    enum CodingKeys: String, CodingKey {
        case type, name, url
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "weibo":
            self = .weibo
        case "bilibili":
            self = .bilibili
        case "rss":
            let name = try container.decode(String.self, forKey: .name)
            let url = try container.decode(String.self, forKey: .url)
            self = .rss(name: name, url: url)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: container,
                debugDescription: "Unknown source type: \(type)"
            )
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .weibo:
            try container.encode("weibo", forKey: .type)
        case .bilibili:
            try container.encode("bilibili", forKey: .type)
        case let .rss(name, url):
            try container.encode("rss", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(url, forKey: .url)
        }
    }
}
