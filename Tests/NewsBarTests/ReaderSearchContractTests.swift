import XCTest
import Foundation
import CoreFoundation
import CryptoKit

// C0 shared search-contract fixtures for the AICoreSearch harness shipped in
// AI Core v1.2.0. These tests read only this repository's checked-in fixtures;
// they do not touch another working tree, start a service, call the network,
// or claim live provider/model or UI integration. The fixture consumer below
// is a contract oracle, not the production runner.

private let contractUsageKeys = [
    "searches", "reads", "successfulPages", "models",
    "tools", "variants", "candidates", "dailyDispatches",
]
private let contractUsageToBudget: [(String, String)] = [
    ("searches", "maxSearches"),
    ("reads", "maxReadDispatches"),
    ("successfulPages", "maxSuccessfulPages"),
    ("models", "maxModelDispatches"),
    ("tools", "maxToolOperations"),
    ("variants", "maxVariants"),
    ("candidates", "maxCandidates"),
    ("dailyDispatches", "dailySearchLimit"),
]
private let contractBudgetCeilings: [String: Double] = [
    "maxVariants": 3,
    "maxProvidersPerVariant": 2,
    "maxSearches": 6,
    "maxCandidates": 24,
    "maxReadDispatches": 5,
    "maxSuccessfulPages": 3,
    "maxConcurrentReads": 2,
    "maxModelDispatches": 2,
    "dailySearchLimit": 20,
    "maxVisibleCharactersPerPage": 3000,
    "maxDistinctVisibleCharacters": 9000,
    "maxReadCharactersPerPage": 6000,
    "maxToolOperations": 3,
    "maxToolBatchBytes": 2048,
    "maxToolJSONDepth": 5,
    "maxModelReplyBytes": 16384,
    "maxVerifiedUnits": 2,
    "maxEvents": 64,
    "timeLimitSeconds": 15,
    "finalReserveSeconds": 6,
]
private let contractFrameLimitBytes = 16384
private let contractRequiredEnvelope = ["version", "runID", "seq", "revision", "kind", "payload"]
private let contractH1Kinds = ["stage", "candidatePatch", "evidenceReplaced", "complete", "ended"]
private let contractH2Kinds = [
    "stage", "candidatePatch", "evidenceReplaced", "evidenceFrozen",
    "verifiedUnit", "complete", "ended",
]
private let contractCapabilityKeys = [
    "listOnly", "answerOnly", "jsonBatch", "nativeBatch",
    "canStreamText", "canResumeTools", "canStreamToolArgs", "canSealUnits",
]
private let contractFixtureFiles = ["request.schema.json", "event.schema.json", "cases.jsonl"]
private let contractPinnedSHA256: [String: String] = [
    "v1/request.schema.json": "8cb43bb18e2fda208a51ce38936d05e20406da1c0b5c51cadcbda517faa68637",
    "v1/event.schema.json": "439ccc54be3dcb775b5c34193aa8bf26a769f21ee86213a77e8c84ce89bf289f",
    "v1/cases.jsonl": "d081739d284ab8596b55349298325bb4bec905b6284f05fc7182a3ec57ad08f1",
    "v2/request.schema.json": "060cfeadf8f2475de60c75c176395f282f63a0b38d9d38be7eb2f142a5e92e0a",
    "v2/event.schema.json": "080dc6afe5a8faaf16f7ce4b3d31beee07343916156ae5bbd893657f53db269d",
    "v2/cases.jsonl": "717bfc715c32ecaead620b01cbd06e3610e0534077fa84acd0fce7f1e32b7817",
]

private enum FixtureError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String {
        switch self {
        case .invalid(let message): return message
        }
    }
}

private enum ContractJSON {
    static func isBool(_ value: Any) -> Bool {
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        }
        return value is Bool
    }

    static func boolValue(_ value: Any?) -> Bool? {
        guard let value = value else { return nil }
        if let number = value as? NSNumber {
            guard isBool(value) else { return nil }
            return number.boolValue
        }
        if value is NSNull { return nil }
        return value as? Bool
    }

    static func numberValue(_ value: Any?) -> Double? {
        guard let value = value, !isBool(value), let number = value as? NSNumber else {
            return nil
        }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    static func intValue(_ value: Any?) -> Int? {
        guard let value = value, !isBool(value), let number = value as? NSNumber else {
            return nil
        }
        let result = number.doubleValue
        guard result.isFinite,
              result.rounded(.towardZero) == result,
              result >= Double(Int.min),
              result <= Double(Int.max) else {
            return nil
        }
        return number.intValue
    }

    static func escape(_ string: String) -> String {
        var output = "\""
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x22: output += "\\\""
            case 0x5C: output += "\\\\"
            case 0x08: output += "\\b"
            case 0x0C: output += "\\f"
            case 0x0A: output += "\\n"
            case 0x0D: output += "\\r"
            case 0x09: output += "\\t"
            case 0..<0x20: output += String(format: "\\u%04x", scalar.value)
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
        return output
    }

    /// Compact, sorted-key, unescaped-UTF-8 JSON used only for deterministic
    /// replay comparison and the 16384-byte frame ceiling.
    static func canonical(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let string = value as? String { return escape(string) }
        if isBool(value) {
            return boolValue(value) == true ? "true" : "false"
        }
        if let number = value as? NSNumber {
            let double = number.doubleValue
            if double.isFinite,
               double.rounded(.towardZero) == double,
               double >= Double(Int.min),
               double <= Double(Int.max) {
                return String(number.intValue)
            }
            return String(double)
        }
        if let array = value as? [Any] {
            return "[" + array.map { canonical($0) }.joined(separator: ",") + "]"
        }
        if let object = value as? [String: Any] {
            let keys = object.keys.sorted()
            let body = keys.map { key in
                escape(key) + ":" + canonical(object[key]!)
            }.joined(separator: ",")
            return "{" + body + "}"
        }
        return "null"
    }

    static func objectArray(_ value: Any?) -> [[String: Any]] {
        (value as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }

    static func stringArray(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }
    }
}

private final class ContractSchemaValidator {
    let root: [String: Any]

    init(_ root: [String: Any]) {
        self.root = root
    }

    func validate(_ instance: Any) -> Bool {
        validate(instance, schema: root)
    }

    private func matchesType(_ instance: Any, _ name: String) -> Bool {
        switch name {
        case "object": return (instance as? [String: Any]) != nil
        case "array": return (instance as? [Any]) != nil
        case "string": return (instance as? String) != nil
        case "boolean": return ContractJSON.boolValue(instance) != nil
        case "integer": return ContractJSON.intValue(instance) != nil
        case "number": return ContractJSON.numberValue(instance) != nil
        case "null": return instance is NSNull
        default: return false
        }
    }

    private func resolveRef(_ reference: String) -> Any? {
        guard reference.hasPrefix("#/") else { return nil }
        var node: Any = root
        for rawPart in reference.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
            let part = String(rawPart).replacingOccurrences(of: "~1", with: "/")
                .replacingOccurrences(of: "~0", with: "~")
            guard let object = node as? [String: Any], let next = object[part] else {
                return nil
            }
            node = next
        }
        return node
    }

    private func validate(_ instance: Any, schema: Any) -> Bool {
        if let booleanSchema = ContractJSON.boolValue(schema) {
            return booleanSchema
        }
        guard let schema = schema as? [String: Any], !schema.isEmpty else {
            return true
        }
        if let reference = schema["$ref"] as? String {
            guard let target = resolveRef(reference) else { return false }
            return validate(instance, schema: target)
        }
        if let typeValue = schema["type"] {
            let names: [String]
            if let name = typeValue as? String {
                names = [name]
            } else {
                names = ContractJSON.stringArray(typeValue)
            }
            guard names.contains(where: { matchesType(instance, $0) }) else {
                return false
            }
        }
        if let constant = schema["const"] {
            if ContractJSON.canonical(instance) != ContractJSON.canonical(constant) {
                return false
            }
        }
        if let enumValues = schema["enum"] as? [Any] {
            let canonicalInstance = ContractJSON.canonical(instance)
            guard enumValues.contains(where: { ContractJSON.canonical($0) == canonicalInstance }) else {
                return false
            }
        }
        if let number = ContractJSON.numberValue(instance) {
            if let minimum = ContractJSON.numberValue(schema["minimum"]), number < minimum {
                return false
            }
            if let maximum = ContractJSON.numberValue(schema["maximum"]), number > maximum {
                return false
            }
        }
        if let string = instance as? String {
            if let minLength = ContractJSON.intValue(schema["minLength"]), string.count < minLength {
                return false
            }
            if let maxLength = ContractJSON.intValue(schema["maxLength"]), string.count > maxLength {
                return false
            }
            if let pattern = schema["pattern"] as? String {
                guard let regex = try? NSRegularExpression(pattern: pattern) else {
                    return false
                }
                let range = NSRange(string.startIndex..<string.endIndex, in: string)
                guard regex.firstMatch(in: string, options: [], range: range) != nil else {
                    return false
                }
            }
        }
        if let array = instance as? [Any] {
            if let minItems = ContractJSON.intValue(schema["minItems"]), array.count < minItems {
                return false
            }
            if let maxItems = ContractJSON.intValue(schema["maxItems"]), array.count > maxItems {
                return false
            }
            if ContractJSON.boolValue(schema["uniqueItems"]) == true {
                let values = Set(array.map { ContractJSON.canonical($0) })
                if values.count != array.count { return false }
            }
            if let itemSchema = schema["items"] {
                for item in array where !validate(item, schema: itemSchema) {
                    return false
                }
            }
        }
        if let object = instance as? [String: Any] {
            if let required = schema["required"] as? [Any] {
                for key in ContractJSON.stringArray(required) where object[key] == nil {
                    return false
                }
            }
            let properties = schema["properties"] as? [String: Any] ?? [:]
            for (key, subSchema) in properties {
                if let value = object[key], !validate(value, schema: subSchema) {
                    return false
                }
            }
            if let additional = schema["additionalProperties"] {
                let extras = object.keys.filter { properties[$0] == nil }
                if ContractJSON.boolValue(additional) == false && !extras.isEmpty {
                    return false
                }
                if let extraSchema = additional as? [String: Any] {
                    for key in extras {
                        if !validate(object[key]!, schema: extraSchema) {
                            return false
                        }
                    }
                }
            }
        }
        if let allOf = schema["allOf"] as? [Any] {
            for subSchema in allOf where !validate(instance, schema: subSchema) {
                return false
            }
        }
        if let anyOf = schema["anyOf"] as? [Any] {
            if !anyOf.contains(where: { validate(instance, schema: $0) }) {
                return false
            }
        }
        if let oneOf = schema["oneOf"] as? [Any] {
            let count = oneOf.filter { validate(instance, schema: $0) }.count
            if count != 1 { return false }
        }
        if let notSchema = schema["not"] {
            if validate(instance, schema: notSchema) { return false }
        }
        if let ifSchema = schema["if"] {
            if validate(instance, schema: ifSchema) {
                if let thenSchema = schema["then"], !validate(instance, schema: thenSchema) {
                    return false
                }
            } else if let elseSchema = schema["else"], !validate(instance, schema: elseSchema) {
                return false
            }
        }
        return true
    }
}

private struct ContractUnit: Equatable {
    let ref: String
    let text: String
}

private struct ContractExpectation {
    let terminal: String
    let error: String?
    let display: [ContractUnit]
    let retryableView: String?
    let tickets: [String: Int]
    let dropped: Int
}

private enum ContractStop: Error {
    case fail(String)
    case budget(String, [String: Int])
}

private func contractZeroTickets() -> [String: Int] {
    var tickets: [String: Int] = [:]
    for key in contractUsageKeys { tickets[key] = 0 }
    return tickets
}

private func contractUsageError(_ usage: [String: Int], budgets: [String: Any]) -> String? {
    for (usageField, budgetField) in contractUsageToBudget {
        let limit = ContractJSON.intValue(budgets[budgetField]) ?? 0
        if (usage[usageField] ?? 0) > limit {
            return "budget." + budgetField
        }
    }
    return nil
}

private func contractValidateRequest(
    _ request: Any,
    version: Int,
    validator: ContractSchemaValidator
) -> String? {
    guard let object = request as? [String: Any] else { return "request.schema" }
    guard let requestVersion = ContractJSON.intValue(object["version"]) else {
        return "request.schema"
    }
    if requestVersion != version { return "request.version.unsupported" }
    if let budgets = object["budgets"] as? [String: Any] {
        for (field, ceiling) in contractBudgetCeilings {
            if let value = ContractJSON.numberValue(budgets[field]), value > ceiling {
                return "request.budget.exceedsCeiling"
            }
        }
    }
    if version == 1 {
        if ContractJSON.boolValue(object["allowsOnlineTools"]) == true {
            return "request.protocolSwitch"
        }
        if let capabilities = object["capabilities"] as? [String: Any],
           ContractJSON.boolValue(capabilities["canSealUnits"]) == true {
            return "request.protocolSwitch"
        }
    }
    if !validator.validate(object) { return "request.schema" }
    if let budgets = object["budgets"] as? [String: Any],
       let reserve = ContractJSON.numberValue(budgets["finalReserveSeconds"]),
       let limit = ContractJSON.numberValue(budgets["timeLimitSeconds"]),
       reserve > limit {
        return "request.schema"
    }
    return nil
}

private func contractFindSpan(_ view: [String: Any], ref: String) -> [String: Any]? {
    ContractJSON.objectArray(view["spans"]).first { ($0["ref"] as? String) == ref }
}

private func contractValidateEvidenceView(
    _ view: [String: Any],
    revision: Int,
    oldView: [String: Any]?,
    budgets: [String: Any]
) -> String? {
    guard let viewRevision = ContractJSON.intValue(view["revision"]), viewRevision == revision else {
        return "event.revision"
    }
    let sources = ContractJSON.objectArray(view["sources"])
    let spans = ContractJSON.objectArray(view["spans"])
    var lastIndex = 0
    var seenSourceIDs = Set<String>()
    var sourceIndexes = Set<Int>()
    for source in sources {
        guard let index = ContractJSON.intValue(source["index"]),
              let sourceID = source["id"] as? String else {
            return "evidence.mutation"
        }
        if index <= lastIndex || seenSourceIDs.contains(sourceID) {
            return "evidence.mutation"
        }
        lastIndex = index
        seenSourceIDs.insert(sourceID)
        sourceIndexes.insert(index)
    }
    var refs = Set<String>()
    var perSource: [Int: Int] = [:]
    for span in spans {
        guard let sourceIndex = ContractJSON.intValue(span["sourceIndex"]),
              let ref = span["ref"] as? String,
              let text = span["text"] as? String else {
            return "evidence.mutation"
        }
        if !sourceIndexes.contains(sourceIndex) { return "evidence.missingSource" }
        if refs.contains(ref) { return "evidence.mutation" }
        refs.insert(ref)
        perSource[sourceIndex, default: 0] += text.count
    }
    if let oldView {
        let oldSources = ContractJSON.objectArray(oldView["sources"])
        let oldSpans = ContractJSON.objectArray(oldView["spans"])
        if sources.count < oldSources.count || spans.count < oldSpans.count {
            return "evidence.mutation"
        }
        for index in 0..<oldSources.count {
            if ContractJSON.canonical(sources[index]) != ContractJSON.canonical(oldSources[index]) {
                return "evidence.mutation"
            }
        }
        for index in 0..<oldSpans.count {
            if ContractJSON.canonical(spans[index]) != ContractJSON.canonical(oldSpans[index]) {
                return "evidence.mutation"
            }
        }
    }
    let maxPerPage = ContractJSON.intValue(budgets["maxVisibleCharactersPerPage"]) ?? 0
    let maxTotal = ContractJSON.intValue(budgets["maxDistinctVisibleCharacters"]) ?? 0
    for (_, count) in perSource where count > maxPerPage {
        return "evidence.budget"
    }
    let texts = spans.compactMap { $0["text"] as? String }
    let totalCharacters = texts.reduce(0) { $0 + $1.count }
    let distinctCharacters = Set(texts).reduce(0) { $0 + $1.count }
    if totalCharacters > maxTotal || distinctCharacters > maxTotal {
        return "evidence.budget"
    }
    return nil
}

private func contractParseUsage(_ raw: Any?) -> [String: Int]? {
    guard let object = raw as? [String: Any] else { return nil }
    var tickets: [String: Int] = [:]
    for key in contractUsageKeys {
        guard let value = ContractJSON.intValue(object[key]) else { return nil }
        tickets[key] = value
    }
    return tickets
}

private func contractEvaluateCase(
    _ caseObject: [String: Any],
    version: Int,
    requestSchema: [String: Any],
    eventSchema: [String: Any]
) throws -> ContractExpectation {
    let requestValidator = ContractSchemaValidator(requestSchema)
    let eventValidator = ContractSchemaValidator(eventSchema)
    guard let request = caseObject["request"] as? [String: Any],
          let events = caseObject["events"] as? [Any] else {
        throw FixtureError.invalid("case is missing request/events")
    }
    if let requestError = contractValidateRequest(request, version: version, validator: requestValidator) {
        return ContractExpectation(
            terminal: "requestRejected", error: requestError, display: [],
            retryableView: nil, tickets: contractZeroTickets(), dropped: 0
        )
    }
    guard let budgets = request["budgets"] as? [String: Any],
          let runID = request["runID"] as? String else {
        throw FixtureError.invalid("valid request is missing budgets/runID")
    }
    var revokeAfter: Int?
    if let raw = caseObject["revokeAfterSeq"] {
        revokeAfter = ContractJSON.intValue(raw)
    }
    let allowedKinds = version == 1 ? contractH1Kinds : contractH2Kinds
    let maxRevision = version == 1 ? 1 : 2
    var currentRevision = 0
    var currentView: [String: Any]?
    var frozen = false
    var verifiedUnits: [ContractUnit] = []
    var completed = false
    var display: [ContractUnit] = []
    var retryView: String?
    var terminal: String?
    var error: String?
    var candidates: [String: [String: Any]] = [:]
    var seen: [Int: String] = [:]
    var nextSeq = 1
    var dropped = 0
    var tickets = contractZeroTickets()

    eventLoop: for eventAny in events {
        if terminal != nil {
            dropped += 1
            continue
        }
        do {
            let frameString = ContractJSON.canonical(eventAny)
            if frameString.utf8.count > contractFrameLimitBytes {
                throw ContractStop.fail("frame.tooLarge")
            }
            guard let event = eventAny as? [String: Any] else {
                throw ContractStop.fail("event.schema")
            }
            guard let eventVersion = ContractJSON.intValue(event["version"]) else {
                throw ContractStop.fail("event.schema")
            }
            if eventVersion != version {
                throw ContractStop.fail("event.version.unsupported")
            }
            if let kindName = event["kind"] as? String, !allowedKinds.contains(kindName) {
                throw ContractStop.fail("event.unknownKind")
            }
            if !eventValidator.validate(event) {
                throw ContractStop.fail("event.schema")
            }
            guard let eventRunID = event["runID"] as? String, eventRunID == runID else {
                throw ContractStop.fail("event.runID")
            }
            guard let seq = ContractJSON.intValue(event["seq"]) else {
                throw ContractStop.fail("event.schema")
            }
            if let previous = seen[seq], previous == frameString {
                dropped += 1
                continue
            }
            if seq != nextSeq {
                if seen[seq] != nil { throw ContractStop.fail("event.seq.conflict") }
                throw ContractStop.fail("event.seq.gap")
            }
            guard let revision = ContractJSON.intValue(event["revision"]),
                  let kind = event["kind"] as? String,
                  let payload = event["payload"] as? [String: Any] else {
                throw ContractStop.fail("event.schema")
            }

            if completed {
                if kind == "complete" { throw ContractStop.fail("complete.duplicate") }
                if kind != "ended" { throw ContractStop.fail("event.afterComplete") }
            }

            switch kind {
            case "stage":
                if revision != currentRevision { throw ContractStop.fail("event.revision") }
            case "candidatePatch":
                if revision != currentRevision { throw ContractStop.fail("event.revision") }
                if version == 2 {
                    if frozen { throw ContractStop.fail("candidate.frozen") }
                } else if currentRevision != 0 {
                    throw ContractStop.fail("candidate.afterEvidence")
                }
                for candidate in ContractJSON.objectArray(payload["candidates"]) {
                    guard let candidateID = candidate["id"] as? String else {
                        throw ContractStop.fail("event.schema")
                    }
                    if let existing = candidates[candidateID] {
                        if ContractJSON.canonical(existing) != ContractJSON.canonical(candidate) {
                            throw ContractStop.fail("candidate.mutation")
                        }
                    } else {
                        candidates[candidateID] = candidate
                        let maxCandidates = ContractJSON.intValue(budgets["maxCandidates"]) ?? 0
                        if candidates.count > maxCandidates {
                            throw ContractStop.fail("budget.maxCandidates")
                        }
                    }
                }
            case "evidenceReplaced":
                if version == 2 && frozen { throw ContractStop.fail("evidence.frozen") }
                if revision != currentRevision + 1 || revision > maxRevision {
                    throw ContractStop.fail("evidence.revision")
                }
                guard let view = payload["view"] as? [String: Any] else {
                    throw ContractStop.fail("event.schema")
                }
                if let viewError = contractValidateEvidenceView(
                    view, revision: revision, oldView: currentView, budgets: budgets
                ) {
                    throw ContractStop.fail(viewError)
                }
                currentRevision = revision
                currentView = view
                if version == 1 { retryView = "V1" }
            case "evidenceFrozen":
                if frozen { throw ContractStop.fail("evidence.frozen") }
                if revision != currentRevision { throw ContractStop.fail("event.revision") }
                if currentRevision == 0 || currentView == nil {
                    throw ContractStop.fail("evidence.empty")
                }
                if let payloadRevision = ContractJSON.intValue(payload["revision"]),
                   payloadRevision != revision {
                    throw ContractStop.fail("event.revision")
                }
                frozen = true
                retryView = "V\(currentRevision)"
            case "verifiedUnit":
                if !frozen { throw ContractStop.fail("publish.beforeFreeze") }
                if revision != currentRevision { throw ContractStop.fail("event.revision") }
                guard let ref = payload["ref"] as? String,
                      let text = payload["text"] as? String,
                      let view = currentView else {
                    throw ContractStop.fail("event.schema")
                }
                guard let span = contractFindSpan(view, ref: ref) else {
                    throw ContractStop.fail("publish.unknownRef")
                }
                if (span["text"] as? String) != text {
                    throw ContractStop.fail("publish.text")
                }
                if verifiedUnits.contains(where: { $0.ref == ref }) {
                    throw ContractStop.fail("publish.units")
                }
                let maxUnits = min(2, ContractJSON.intValue(budgets["maxVerifiedUnits"]) ?? 0)
                if verifiedUnits.count + 1 > maxUnits {
                    throw ContractStop.fail("publish.units")
                }
                verifiedUnits.append(ContractUnit(ref: ref, text: text))
                display = verifiedUnits
            case "complete":
                if version == 1 {
                    if currentRevision == 0 { throw ContractStop.fail("publish.beforeEvidence") }
                    if revision != currentRevision { throw ContractStop.fail("event.revision") }
                } else {
                    if !frozen { throw ContractStop.fail("publish.beforeFreeze") }
                    if revision != currentRevision { throw ContractStop.fail("event.revision") }
                }
                let rawUnits = ContractJSON.objectArray(payload["units"])
                let maxUnits = min(2, ContractJSON.intValue(budgets["maxVerifiedUnits"]) ?? 0)
                if rawUnits.isEmpty || rawUnits.count > maxUnits {
                    throw ContractStop.fail("publish.units")
                }
                guard let view = currentView else {
                    throw ContractStop.fail(version == 1 ? "publish.beforeEvidence" : "publish.beforeFreeze")
                }
                var units: [ContractUnit] = []
                var seenRefs = Set<String>()
                for rawUnit in rawUnits {
                    guard let ref = rawUnit["ref"] as? String,
                          let text = rawUnit["text"] as? String else {
                        throw ContractStop.fail("event.schema")
                    }
                    guard let span = contractFindSpan(view, ref: ref) else {
                        throw ContractStop.fail("publish.unknownRef")
                    }
                    if (span["text"] as? String) != text {
                        throw ContractStop.fail("publish.text")
                    }
                    if seenRefs.contains(ref) { throw ContractStop.fail("publish.units") }
                    seenRefs.insert(ref)
                    units.append(ContractUnit(ref: ref, text: text))
                }
                if version == 2 {
                    if units.count < verifiedUnits.count {
                        throw ContractStop.fail("publish.prefix")
                    }
                    for index in 0..<verifiedUnits.count {
                        if units[index].ref != verifiedUnits[index].ref
                            || units[index].text != verifiedUnits[index].text {
                            throw ContractStop.fail("publish.prefix")
                        }
                    }
                }
                if let displayText = payload["displayText"] as? String {
                    let joined = units.map { $0.text }.joined()
                    if displayText != joined {
                        throw ContractStop.fail("publish.display")
                    }
                }
                display = units
                completed = true
            case "ended":
                if revision != currentRevision { throw ContractStop.fail("event.revision") }
                guard let usage = contractParseUsage(payload["usage"]) else {
                    throw ContractStop.fail("event.schema")
                }
                if let budgetError = contractUsageError(usage, budgets: budgets) {
                    throw ContractStop.budget(budgetError, usage)
                }
                guard let reason = payload["reason"] as? String else {
                    throw ContractStop.fail("event.schema")
                }
                if reason == "success" {
                    if !completed { throw ContractStop.fail("ended.successWithoutComplete") }
                    terminal = "success"
                } else {
                    if completed { throw ContractStop.fail("ended.afterComplete") }
                    terminal = reason
                    display = []
                    verifiedUnits = []
                    retryView = nil
                }
                tickets = usage
            default:
                throw ContractStop.fail("event.unknownKind")
            }

            seen[seq] = frameString
            nextSeq += 1
            if revokeAfter == seq {
                terminal = "revoked"
                error = nil
                display = []
                verifiedUnits = []
                retryView = nil
            }
        } catch let stop as ContractStop {
            switch stop {
            case .fail(let code):
                terminal = "protocolError"
                error = code
                display = []
                retryView = nil
                tickets = contractZeroTickets()
            case .budget(let code, let usage):
                terminal = "budgetRejected"
                error = code
                display = []
                retryView = nil
                tickets = usage
            }
            break eventLoop
        }
    }
    if terminal == nil {
        terminal = "incomplete"
        error = "stream.incomplete"
        display = []
        retryView = nil
        tickets = contractZeroTickets()
    }
    return ContractExpectation(
        terminal: terminal ?? "incomplete",
        error: error,
        display: display,
        retryableView: retryView,
        tickets: tickets,
        dropped: dropped
    )
}

private func contractLoadJSONObject(_ url: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: url)
    let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    guard let object = value as? [String: Any] else {
        throw FixtureError.invalid("expected object: \(url.path)")
    }
    return object
}

private func contractLoadCases(_ url: URL) throws -> [[String: Any]] {
    let text = try String(contentsOf: url, encoding: .utf8)
    var cases: [[String: Any]] = []
    for rawLine in text.split(whereSeparator: { $0.isNewline }) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { continue }
        let data = Data(line.utf8)
        let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard let object = value as? [String: Any] else {
            throw FixtureError.invalid("case line is not an object")
        }
        cases.append(object)
    }
    return cases
}

private func contractExpected(_ raw: Any?, caseID: String) throws -> ContractExpectation {
    guard let expect = raw as? [String: Any],
          let terminal = expect["terminal"] as? String,
          let tickets = contractParseUsage(expect["tickets"]),
          let dropped = ContractJSON.intValue(expect["dropped"]) else {
        throw FixtureError.invalid("malformed expectation in \(caseID)")
    }
    let error = expect["error"] as? String
    let retry = expect["retryableView"] as? String
    var display: [ContractUnit] = []
    for rawUnit in ContractJSON.objectArray(expect["display"]) {
        guard let ref = rawUnit["ref"] as? String, let text = rawUnit["text"] as? String else {
            throw FixtureError.invalid("malformed display unit in \(caseID)")
        }
        display.append(ContractUnit(ref: ref, text: text))
    }
    return ContractExpectation(
        terminal: terminal, error: error, display: display,
        retryableView: retry, tickets: tickets, dropped: dropped
    )
}

final class ReaderSearchContractTests: XCTestCase {
    private let fixtureRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/ReaderSearch", isDirectory: true)

    private func fixtureURL(_ version: Int, _ name: String) -> URL {
        fixtureRoot.appendingPathComponent("v\(version)").appendingPathComponent(name)
    }

    private func loadFixtures(_ version: Int) throws -> (
        requestSchema: [String: Any],
        eventSchema: [String: Any],
        cases: [[String: Any]]
    ) {
        let requestSchema = try contractLoadJSONObject(fixtureURL(version, "request.schema.json"))
        let eventSchema = try contractLoadJSONObject(fixtureURL(version, "event.schema.json"))
        let cases = try contractLoadCases(fixtureURL(version, "cases.jsonl"))
        return (requestSchema, eventSchema, cases)
    }

    func testPinnedSHA256DigestsMatchFixturesAndLocalDigestManifest() throws {
        for version in [1, 2] {
            for name in contractFixtureFiles {
                let key = "v\(version)/\(name)"
                let data = try Data(contentsOf: fixtureURL(version, name))
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                XCTAssertEqual(digest, contractPinnedSHA256[key], "fixture digest drift: \(key)")
            }
        }
        let sums = try String(
            contentsOf: fixtureRoot.appendingPathComponent("SHA256SUMS"), encoding: .utf8
        )
        for (key, digest) in contractPinnedSHA256 {
            XCTAssertTrue(
                sums.contains("\(digest)  \(key)"),
                "local SHA256SUMS is missing pinned digest for \(key)"
            )
        }
    }

    func testSchemasPinEnvelopeVersionsKindsSwitchesAndBudgetCeilings() throws {
        for version in [1, 2] {
            let fixtures = try loadFixtures(version)
            let request = fixtures.requestSchema
            let event = fixtures.eventSchema
            let requestProperties = try XCTUnwrap(request["properties"] as? [String: Any])
            let eventProperties = try XCTUnwrap(event["properties"] as? [String: Any])
            let requestVersion = try XCTUnwrap(requestProperties["version"] as? [String: Any])
            let eventVersion = try XCTUnwrap(eventProperties["version"] as? [String: Any])
            XCTAssertEqual(ContractJSON.intValue(requestVersion["const"]), version)
            XCTAssertEqual(ContractJSON.intValue(eventVersion["const"]), version)

            XCTAssertEqual(ContractJSON.stringArray(event["required"]), contractRequiredEnvelope)
            let revision = try XCTUnwrap(eventProperties["revision"] as? [String: Any])
            let revisionEnum = (revision["enum"] as? [Any] ?? []).compactMap { ContractJSON.intValue($0) }
            XCTAssertEqual(revisionEnum, [0, 1, 2])
            let seq = try XCTUnwrap(eventProperties["seq"] as? [String: Any])
            XCTAssertEqual(ContractJSON.intValue(seq["minimum"]), 1)
            XCTAssertEqual(ContractJSON.intValue(seq["maximum"]), 64)
            let kind = try XCTUnwrap(eventProperties["kind"] as? [String: Any])
            let expectedKinds = version == 1 ? contractH1Kinds : contractH2Kinds
            XCTAssertEqual(ContractJSON.stringArray(kind["enum"]), expectedKinds)

            let allOf = try XCTUnwrap(event["allOf"] as? [Any])
            var payloadRefs: [String: String] = [:]
            for item in allOf {
                let itemObject = try XCTUnwrap(item as? [String: Any])
                let ifObject = try XCTUnwrap(itemObject["if"] as? [String: Any])
                let ifProperties = try XCTUnwrap(ifObject["properties"] as? [String: Any])
                let kindCondition = try XCTUnwrap(ifProperties["kind"] as? [String: Any])
                let kindName = try XCTUnwrap(kindCondition["const"] as? String)
                let thenObject = try XCTUnwrap(itemObject["then"] as? [String: Any])
                let thenProperties = try XCTUnwrap(thenObject["properties"] as? [String: Any])
                let payloadSchema = try XCTUnwrap(thenProperties["payload"] as? [String: Any])
                payloadRefs[kindName] = payloadSchema["$ref"] as? String
            }
            XCTAssertEqual(Array(payloadRefs.keys).sorted(), expectedKinds.sorted())
            XCTAssertEqual(payloadRefs.count, expectedKinds.count)

            let budgetsRef = try XCTUnwrap(requestProperties["budgets"] as? [String: Any])
            XCTAssertEqual(budgetsRef["$ref"] as? String, "#/$defs/budgets")
            let definitions = try XCTUnwrap(request["$defs"] as? [String: Any])
            let budgetSchema = try XCTUnwrap(definitions["budgets"] as? [String: Any])
            let requiredBudgets = ContractJSON.stringArray(budgetSchema["required"]).sorted()
            XCTAssertEqual(requiredBudgets, contractBudgetCeilings.keys.sorted())
            let budgetProperties = try XCTUnwrap(budgetSchema["properties"] as? [String: Any])
            for (field, ceiling) in contractBudgetCeilings {
                let fieldSchema = try XCTUnwrap(budgetProperties[field] as? [String: Any])
                XCTAssertEqual(
                    ContractJSON.numberValue(fieldSchema["maximum"]), ceiling,
                    "budget maximum mismatch: \(field)"
                )
            }
            let capabilities = try XCTUnwrap(requestProperties["capabilities"] as? [String: Any])
            let requiredCapabilities = ContractJSON.stringArray(capabilities["required"]).sorted()
            XCTAssertEqual(requiredCapabilities, contractCapabilityKeys.sorted())
            let capabilityProperties = try XCTUnwrap(capabilities["properties"] as? [String: Any])
            if version == 1 {
                let allowsOnline = try XCTUnwrap(requestProperties["allowsOnlineTools"] as? [String: Any])
                XCTAssertEqual(ContractJSON.boolValue(allowsOnline["const"]), false)
                let canSealUnits = try XCTUnwrap(capabilityProperties["canSealUnits"] as? [String: Any])
                XCTAssertEqual(ContractJSON.boolValue(canSealUnits["const"]), false)
                let eventDefinitions = try XCTUnwrap(event["$defs"] as? [String: Any])
                XCTAssertNil(eventDefinitions["verifiedUnitPayload"])
                XCTAssertNil(eventDefinitions["evidenceFrozenPayload"])
            } else {
                let allowsOnline = try XCTUnwrap(requestProperties["allowsOnlineTools"] as? [String: Any])
                XCTAssertEqual(allowsOnline["type"] as? String, "boolean")
                let canSealUnits = try XCTUnwrap(capabilityProperties["canSealUnits"] as? [String: Any])
                XCTAssertEqual(canSealUnits["type"] as? String, "boolean")
                let eventDefinitions = try XCTUnwrap(event["$defs"] as? [String: Any])
                XCTAssertNotNil(eventDefinitions["verifiedUnitPayload"])
                XCTAssertNotNil(eventDefinitions["evidenceFrozenPayload"])
            }
        }
    }

    func testEveryCaseParsesMatchesSchemasAndSatisfiesContractSemantics() throws {
        for version in [1, 2] {
            let fixtures = try loadFixtures(version)
            var identifiers = Set<String>()
            XCTAssertGreaterThanOrEqual(fixtures.cases.count, 15)
            let requiredExpectKeys: Set<String> = [
                "terminal", "error", "display", "retryableView", "tickets", "dropped",
            ]
            let requestValidator = ContractSchemaValidator(fixtures.requestSchema)
            for caseObject in fixtures.cases {
                let caseID = try XCTUnwrap(caseObject["id"] as? String)
                XCTAssertTrue(identifiers.insert(caseID).inserted, "duplicate case id: \(caseID)")
                XCTAssertEqual(ContractJSON.intValue(caseObject["contractVersion"]), version, caseID)
                XCTAssertEqual(
                    caseObject["protocol"] as? String,
                    version == 1 ? "H1" : "H2", caseID
                )
                XCTAssertFalse((caseObject["description"] as? String ?? "").isEmpty, caseID)
                let expectObject = try XCTUnwrap(caseObject["expect"] as? [String: Any], caseID)
                XCTAssertEqual(Set(expectObject.keys), requiredExpectKeys, caseID)
                XCTAssertEqual(
                    Set((expectObject["tickets"] as? [String: Any] ?? [:]).keys),
                    Set(contractUsageKeys), caseID
                )
                let expected = try contractExpected(expectObject, caseID: caseID)
                let actual = try contractEvaluateCase(
                    caseObject, version: version,
                    requestSchema: fixtures.requestSchema,
                    eventSchema: fixtures.eventSchema
                )
                XCTAssertEqual(actual.terminal, expected.terminal, "\(caseID): terminal")
                XCTAssertEqual(actual.error, expected.error, "\(caseID): error")
                XCTAssertEqual(actual.display, expected.display, "\(caseID): display")
                XCTAssertEqual(actual.retryableView, expected.retryableView, "\(caseID): retryableView")
                XCTAssertEqual(actual.tickets, expected.tickets, "\(caseID): tickets")
                XCTAssertEqual(actual.dropped, expected.dropped, "\(caseID): dropped")
                let requestSchemaValid = requestValidator.validate(
                    try XCTUnwrap(caseObject["request"], caseID)
                )
                XCTAssertEqual(
                    requestSchemaValid,
                    expected.terminal != "requestRejected",
                    "\(caseID): request schema validity"
                )
            }
            if version == 1 {
                XCTAssertTrue(identifiers.contains("v1.h1-final-answer-bridge"))
                XCTAssertTrue(identifiers.contains("v1.h1-reject-h2-freeze-event"))
                XCTAssertTrue(identifiers.contains("v1.h1-reject-verified-unit"))
            } else {
                XCTAssertTrue(identifiers.contains("v2.h2-seven-frame-trajectory"))
                let seven = try XCTUnwrap(fixtures.cases.first {
                    ($0["id"] as? String) == "v2.h2-seven-frame-trajectory"
                })
                let events = try XCTUnwrap(seven["events"] as? [Any])
                let objects = events.compactMap { $0 as? [String: Any] }
                XCTAssertEqual(objects.count, 7)
                XCTAssertEqual(objects.compactMap { ContractJSON.intValue($0["seq"]) }, Array(1...7))
                XCTAssertEqual(objects.compactMap { ContractJSON.intValue($0["revision"]) }, [1, 1, 2, 2, 2, 2, 2])
                XCTAssertEqual(
                    objects.compactMap { $0["kind"] as? String },
                    ["evidenceReplaced", "candidatePatch", "evidenceReplaced",
                     "evidenceFrozen", "verifiedUnit", "complete", "ended"]
                )
                let candidatePayload = try XCTUnwrap(objects[1]["payload"] as? [String: Any])
                let candidateList = ContractJSON.objectArray(candidatePayload["candidates"])
                XCTAssertEqual(candidateList.first?["id"] as? String, "C7")
                let verifiedPayload = try XCTUnwrap(objects[4]["payload"] as? [String: Any])
                XCTAssertEqual(verifiedPayload["ref"] as? String, "S2.1")
                let completePayload = try XCTUnwrap(objects[5]["payload"] as? [String: Any])
                let completeUnits = ContractJSON.objectArray(completePayload["units"])
                XCTAssertEqual(completeUnits.first?["ref"] as? String, "S2.1")
                let endedPayload = try XCTUnwrap(objects[6]["payload"] as? [String: Any])
                XCTAssertEqual(endedPayload["reason"] as? String, "success")
            }
        }
    }

    func testBudgetSwitchAndRejectionFixturesAreEnforced() throws {
        for version in [1, 2] {
            let fixtures = try loadFixtures(version)
            var byID: [String: [String: Any]] = [:]
            for item in fixtures.cases {
                if let id = item["id"] as? String {
                    byID[id] = item
                }
            }
            let prefix = version == 1 ? "v1.h1" : "v2.h2"
            let rejectedID = version == 1
                ? "v1.h1-reject-budget-usage"
                : "v2.h2-reject-budget-usage-model"
            let acceptedCase = try XCTUnwrap(byID["\(prefix)-narrow-budget-accepted"])
            let rejectedCase = try XCTUnwrap(byID[rejectedID])
            let accepted = try contractEvaluateCase(
                acceptedCase, version: version,
                requestSchema: fixtures.requestSchema, eventSchema: fixtures.eventSchema
            )
            let rejected = try contractEvaluateCase(
                rejectedCase, version: version,
                requestSchema: fixtures.requestSchema, eventSchema: fixtures.eventSchema
            )
            XCTAssertEqual(accepted.terminal, "success")
            XCTAssertEqual(accepted.display.map { $0.ref }, ["S1.1"])
            XCTAssertNotNil(accepted.retryableView)
            XCTAssertEqual(rejected.terminal, "budgetRejected")
            XCTAssertEqual(rejected.error, "budget.maxModelDispatches")
            XCTAssertTrue(rejected.display.isEmpty)
            XCTAssertNil(rejected.retryableView)
            XCTAssertEqual(rejected.tickets, accepted.tickets)

            let overCase = try XCTUnwrap(byID["\(prefix)-reject-request-budget-ceiling"])
            let over = try contractEvaluateCase(
                overCase, version: version,
                requestSchema: fixtures.requestSchema, eventSchema: fixtures.eventSchema
            )
            XCTAssertEqual(over.terminal, "requestRejected")
            XCTAssertEqual(over.error, "request.budget.exceedsCeiling")
            if version == 1 {
                let switchCase = try XCTUnwrap(byID["v1.h1-reject-protocol-switch"])
                let actual = try contractEvaluateCase(
                    switchCase, version: version,
                    requestSchema: fixtures.requestSchema, eventSchema: fixtures.eventSchema
                )
                XCTAssertEqual(actual.terminal, "requestRejected")
                XCTAssertEqual(actual.error, "request.protocolSwitch")
            } else {
                let revokeCase = try XCTUnwrap(byID["v2.h2-revoke-after-terminal-clears"])
                let revoked = try contractEvaluateCase(
                    revokeCase, version: version,
                    requestSchema: fixtures.requestSchema, eventSchema: fixtures.eventSchema
                )
                XCTAssertEqual(revoked.terminal, "revoked")
                XCTAssertTrue(revoked.display.isEmpty)
                XCTAssertNil(revoked.retryableView)
                XCTAssertEqual(revoked.dropped, 1)
            }
        }
    }

    func testFixturesStayFictionalPinnedLocallyAndDoNotCrossWorkingTrees() throws {
        for version in [1, 2] {
            for name in contractFixtureFiles {
                let text = try String(contentsOf: fixtureURL(version, name), encoding: .utf8)
                XCTAssertFalse(text.contains("/Users/"), "\(version)/\(name) leaks an absolute user path")
                XCTAssertFalse(text.contains("Opencode project"), "\(version)/\(name) references another working tree")
                XCTAssertFalse(text.contains("NewsBar"), "\(version)/\(name) references NewsBar")
                XCTAssertFalse(text.contains("Bearer "), "\(version)/\(name) contains a bearer credential")
                XCTAssertFalse(text.contains("sk-"), "\(version)/\(name) contains an API-key-like string")
            }
        }
        let v2Cases = try contractLoadCases(fixtureURL(2, "cases.jsonl"))
        let canonicalCases = ContractJSON.canonical(v2Cases)
        for forbidden in ["apiKey", "password", "token"] {
            XCTAssertFalse(canonicalCases.contains(forbidden), "v2 cases contain forbidden field word \(forbidden)")
        }
        let regex = try NSRegularExpression(pattern: "https://[^\"\\s]+")
        let nsString = canonicalCases as NSString
        let matches = regex.matches(in: canonicalCases, range: NSRange(location: 0, length: nsString.length))
        XCTAssertFalse(matches.isEmpty)
        for match in matches {
            let url = nsString.substring(with: match.range)
            XCTAssertTrue(url.hasPrefix("https://news.example/"), "non-fictional URL in fixture: \(url)")
        }
    }
}
