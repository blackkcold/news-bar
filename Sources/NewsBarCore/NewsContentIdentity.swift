import Foundation

/// Preserves the v1 URL canonicalization contract (not the SHA-256 digest).
/// Kept separate from app storage and platform hashing.
package enum NewsContentIdentity {
    package static func canonicalURL(_ raw: String) -> String {
        guard var c = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return raw }
        c.fragment = nil
        c.host = c.host?.lowercased()
        c.scheme = c.scheme?.lowercased()
        // Preserve percent encoding and business-parameter order exactly.
        let tracking: Set<String> = ["fbclid", "gclid", "dclid", "mc_cid", "mc_eid"]
        if let query = c.percentEncodedQuery {
            let parts = query.split(separator: "&", omittingEmptySubsequences: false).filter { part in
                let name = String(part.split(separator: "=", maxSplits: 1).first ?? "").removingPercentEncoding?.lowercased() ?? ""
                return !name.hasPrefix("utm_") && !tracking.contains(name)
            }
            c.percentEncodedQuery = parts.isEmpty ? nil : parts.joined(separator: "&")
        }
        return c.string ?? raw
    }
}
