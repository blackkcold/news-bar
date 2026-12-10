import Foundation

/// Durable record of an in-progress "clear research history" operation.
///
/// It is written before anything is deleted, so a crash or relaunch cannot make
/// the app re-import the legacy artifacts it was in the middle of discarding.
struct ResearchClearIntent: Codable, Sendable, Equatable {
    static let currentVersion = 1

    enum Stage: String, Codable, Sendable {
        case prepared
        case cacheCleared
        case recordsDeleted
        case artifactsCleared
        case verified
    }

    var version = ResearchClearIntent.currentVersion
    var operationID: String
    var generation: Int
    var stage: Stage
    var createdAt: Date
    var updatedAt: Date

    static func make(
        operationID: String = UUID().uuidString,
        generation: Int,
        at date: Date
    ) -> ResearchClearIntent {
        ResearchClearIntent(
            operationID: operationID,
            generation: generation,
            stage: .prepared,
            createdAt: date,
            updatedAt: date
        )
    }
}

enum ResearchClearIntentLoad {
    case none
    case pending(ResearchClearIntent)
    /// A newer build wrote this intent. Do not guess what its stages mean.
    case unsupportedVersion
}

/// How a durable intent relates to the generation already published by the
/// workspace layer. `.stale` is never allowed to become a new destructive
/// operation; only a freshly explicit user request may start a new one.
enum ResearchClearIntentDecision: Equatable, Sendable {
    case new
    case replay(ResearchClearIntent)
    case stale(ResearchClearIntent)
}

extension ResearchClearIntent {
    static func decision(
        existing: ResearchClearIntent?,
        durableGeneration: Int
    ) -> ResearchClearIntentDecision {
        guard let existing, existing.generation > 0 else { return .new }
        if existing.generation < durableGeneration {
            // The workspace already published a newer clear. Replaying this
            // older operation would delete history created after that clear.
            return .stale(existing)
        }
        return .replay(existing)
    }
}

struct ResearchClearResult: Sendable, Equatable {
    var recordsRemoved = 0
    var cacheCleared = false
    var artifactsCleared = false
    var isComplete = false
    var error: String?
}

/// Owner-only file under the research directory. The intent outlives the data
/// it is clearing, so it may not live inside `records/`.
final class ResearchClearIntentStore: Sendable {
    private let fileURL: URL

    init(fileURL: URL = ResearchPaths.clearIntentFile) {
        self.fileURL = fileURL
    }

    var url: URL { fileURL }

    func load() -> ResearchClearIntentLoad {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .none }
        _ = PrivateFile.tightenExistingFile(fileURL)
        guard let data = try? Data(contentsOf: fileURL) else {
            // The file exists but cannot be read. Treat it as a damaged intent
            // so automation pauses instead of re-importing what the user asked
            // to discard. The retry write fails closed if the file is still
            // unreadable.
            return .pending(
                ResearchClearIntent.make(generation: 0, at: Date())
            )
        }
        guard
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let version = object["version"] as? Int
        else {
            // A damaged intent is still an intent: replay the idempotent
            // stages instead of re-enabling legacy imports.
            return .pending(
                ResearchClearIntent.make(generation: 0, at: Date())
            )
        }
        guard version <= ResearchClearIntent.currentVersion else {
            return .unsupportedVersion
        }
        // A stage this build does not know is a newer operation, not damage.
        // Guessing would delete data with the wrong semantics.
        if let rawStage = object["stage"] as? String,
           ResearchClearIntent.Stage(rawValue: rawStage) == nil {
            return .unsupportedVersion
        }
        guard let intent = try? JSONDecoder().decode(ResearchClearIntent.self, from: data) else {
            return .pending(
                ResearchClearIntent.make(generation: 0, at: Date())
            )
        }
        return .pending(intent)
    }

    func save(_ intent: ResearchClearIntent) throws {
        var copy = intent
        copy.updatedAt = Date()
        let data = try JSONEncoder().encode(copy)
        try PrivateFile.write(data, to: fileURL, durable: true)
    }

    func clear() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    /// Moves a proven-stale intent out of the active path without deleting it
    /// or touching research history. The original bytes stay available for
    /// diagnosis; automation can resume because `.load()` now sees `.none`.
    @discardableResult
    func archiveStale() throws -> URL? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let directory = fileURL.deletingLastPathComponent()
        let stamp = Int(Date().timeIntervalSince1970)
        let target = directory.appendingPathComponent(
            "clear-intent.stale-\(stamp)-\(UUID().uuidString).json"
        )
        try FileManager.default.moveItem(at: fileURL, to: target)
        return target
    }
}
