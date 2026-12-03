import Foundation

/// Why a claim's stored status alone cannot say what is wrong with it.
///
/// A report's verdict only tells the reader the final label. It does not say
/// whether the label was blocked by missing evidence, a single supporter, a
/// conflicting quote, or a claim resting on reprints. Without that distinction
/// every later change to the tier catalog or the publisher map is unmeasurable:
/// the next run moves the verdict total and nobody can say what moved it.
///
/// The classes below are diagnosed in the order they are declared. A claim falls
/// into exactly one, and the first match wins, so "conflict" is never reported as
/// a missing tier-1 source and "one tier-3 supporter" is never reported as a
/// content problem. The counts are the map used before touching grading rules.
enum ResearchClaimClass: String, Codable, Sendable, CaseIterable {
    /// No cited evidence ID resolves to a verified quote.
    case noVerifiedEvidence = "A_no_verified_evidence"
    /// Verified evidence on both sides of the claim.
    case conflict = "F_conflict"
    /// Verified evidence only against the claim.
    case refuteOnly = "F_refute_only"
    /// Verified evidence exists, but nothing supports the claim.
    case noSupportStance = "B_no_support_stance"
    /// Two or more supporting publishers, at least one tier 1/2, no refutes.
    case supported = "E_supported"
    /// Exactly one supporting publisher, and it is tier 1/2.
    case singleTier12 = "C_single_tier12"
    /// Exactly one supporting publisher, and it is tier 3/4.
    case singleTier3 = "C_single_tier3"
    /// Two or more supporting publishers, none tier 1/2.
    case multiNoTier12 = "D_multi_no_tier12"
}

/// One claim's replay result.
struct ResearchAuditClaimResult: Codable, Sendable, Equatable {
    let claim: String
    let storedStatus: EvidenceStance?
    let recomputedStatus: EvidenceStance?
    let classification: ResearchClaimClass
}

/// One stored report's replay result. Every number is derived from the record on
/// disk: nothing here reads the network, the settings or the running app.
struct ResearchAuditReportResult: Codable, Sendable, Equatable {
    let id: String
    let topic: String
    let depth: ResearchDepth
    let evidenceCount: Int
    let claimCount: Int
    let supportedCount: Int
    let independentPublishers: Int
    /// Distinct publishers with at least one tier-1/2 item anywhere in the
    /// report's evidence, whatever its stance. This is "evidence", not
    /// "support": a tier-1 page that was `unclear` or `refutes` still counts
    /// here, and so does a page whose quote failed verbatim verification — the
    /// page was read, so the report did have a tier-1/2 source. That is why the
    /// printed line names it `tier12Evidence`.
    let tier12Publishers: Int
    /// Distinct verified tier-1/2 publishers whose stance is `supports` on the
    /// claim that cites them — the same publisher key and `syndicationGroup`
    /// dedup the C class uses. This is "support": a report whose only tier-1/2
    /// page is `unclear` or `refutes` has evidence but no support, so the two
    /// numbers answer different questions and must not be collapsed.
    let tier12SupportPublishers: Int
    /// The most severe obstruction across the claims, or nil when every claim is
    /// supported. A single blocking class is what an editor can act on; a
    /// histogram of eight classes is not.
    let firstBlockingClass: ResearchClaimClass?
    let storedVerdict: VerificationReport.Verdict?
    let recomputedVerdict: VerificationReport.Verdict
    let verdictMatches: Bool
    let claims: [ResearchAuditClaimResult]
}

/// Aggregate over the selected records. `records` counts decoded files and
/// `reports` counts those that carry a report, so the difference is visible
/// instead of being folded into a failure.
struct ResearchAuditAggregate: Codable, Sendable, Equatable {
    let files: Int
    let undecodableFiles: Int
    let records: Int
    let recordsWithoutReport: Int
    let reports: Int
    let noClaimReports: Int
    let verdictCounts: [String: Int]
    let claimClassCounts: [String: Int]
    let reportsWithZeroTier12Evidence: Int
    let reportsFullySupported: Int
    let verdictMismatches: Int
}

/// One report that would change verdict if the publishers found only in
/// D-class claims were re-graded as primary. Printed, never applied: the tool is
/// read-only, and this is the safety rail checked before the tier catalog is
/// edited.
struct ResearchAuditPromotion: Codable, Sendable, Equatable {
    let id: String
    let topic: String
    let promotedPublishers: [String]
    let before: VerificationReport.Verdict
    let after: VerificationReport.Verdict
}

/// One report that would change verdict if every single-supporter claim gained
/// one more independent tier-1/2 supporting publisher.
///
/// This is the optimistic ceiling of the "find a second source" lever: it is
/// computed from the stored claims, not from the tier catalog, so it answers a
/// different question than `ResearchAuditPromotion`. The added supporter
/// repairs only single-supporter claims, so a report blocked by a D, A, B or F
/// claim cannot reach `confirmed` or `mostlyConfirmed` here. It can still move
/// from `unverified` to `mixed` when the report already cites a tier-1/2
/// refuter: that branch of `computeVerification` needs support and refutation
/// on both sides, and the repair supplies the missing support. Printed, never
/// applied.
struct ResearchAuditSecondSource: Codable, Sendable, Equatable {
    let id: String
    let topic: String
    let claimsGainingSupport: Int
    let before: VerificationReport.Verdict
    let after: VerificationReport.Verdict
}

struct ResearchAuditScanResult: Codable, Sendable, Equatable {
    let aggregate: ResearchAuditAggregate
    let reports: [ResearchAuditReportResult]
    let promotions: [ResearchAuditPromotion]
    let secondSourceFlips: [ResearchAuditSecondSource]
}

/// Read-only replay of the stored research verification.
///
/// This type is the whole audit, kept inside the `NewsBar` module so it calls
/// the validator's own counting and verdict functions instead of a second copy
/// of the rules. The executable target is a thin shell over `runNewsBarAudit`.
///
/// **It never writes to the store.** Records are decoded, copied in memory for
/// the what-if pass, and printed. No file under the records directory is opened
/// for writing, created, renamed or removed.
enum ResearchVerificationAudit {

    /// The order in which a class blocks a report. It is the same order the
    /// classification itself uses, so the "first blocking class" is the most
    /// fundamental gap rather than whichever claim happens to be listed first.
    static let blockingOrder: [ResearchClaimClass] = [
        .noVerifiedEvidence,
        .conflict,
        .refuteOnly,
        .noSupportStance,
        .singleTier12,
        .singleTier3,
        .multiNoTier12,
    ]

    // MARK: - Reading

    /// Decodes every `*.json` in `directory`, keeps those with a report, and
    /// replays the rules. A file that cannot be decoded is counted and skipped:
    /// one corrupt record must not hide the other hundred.
    static func scan(
        directory: URL,
        recordFilter: String? = nil,
        whatIfPromoteBlocked: Bool = false,
        whatIfSecondSource: Bool = false
    ) throws -> ResearchAuditScanResult {
        let fileManager = FileManager.default
        let entries = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        let files = entries
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var undecodable = 0
        var decodedRecords: [ResearchRecord] = []
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let record = try? JSONDecoder().decode(ResearchRecord.self, from: data)
            else {
                undecodable += 1
                continue
            }
            decodedRecords.append(record.normalizedForRead())
        }

        if let recordFilter, !recordFilter.isEmpty {
            let needle = recordFilter.lowercased()
            decodedRecords = decodedRecords.filter { $0.id.lowercased().hasPrefix(needle) }
        }

        var reports: [ResearchAuditReportResult] = []
        var promotions: [ResearchAuditPromotion] = []
        var secondSourceFlips: [ResearchAuditSecondSource] = []
        var verdictCounts: [String: Int] = [:]
        var classCounts: [String: Int] = [:]
        var noClaimReports = 0
        var zeroTier12 = 0
        var fullySupported = 0
        var mismatches = 0
        var withoutReport = 0

        for record in decodedRecords {
            guard let report = record.report else {
                withoutReport += 1
                continue
            }
            let result = analyze(record: record, report: report)
            reports.append(result)

            let verdictKey = (result.storedVerdict ?? .unverified).rawValue
            verdictCounts[verdictKey, default: 0] += 1
            for claim in result.claims {
                classCounts[claim.classification.rawValue, default: 0] += 1
            }
            if result.claimCount == 0 { noClaimReports += 1 }
            if !report.evidence.contains(where: { $0.tier.rawValue <= 2 }) { zeroTier12 += 1 }
            if result.claimCount > 0, result.supportedCount == result.claimCount {
                fullySupported += 1
            }
            if !result.verdictMatches { mismatches += 1 }

            if whatIfPromoteBlocked,
               let promotion = promotionFlip(record: record, report: report) {
                promotions.append(promotion)
            }
            if whatIfSecondSource,
               let flip = secondSourceFlip(record: record, report: report) {
                secondSourceFlips.append(flip)
            }
        }

        let aggregate = ResearchAuditAggregate(
            files: files.count,
            undecodableFiles: undecodable,
            records: decodedRecords.count,
            recordsWithoutReport: withoutReport,
            reports: reports.count,
            noClaimReports: noClaimReports,
            verdictCounts: verdictCounts,
            claimClassCounts: classCounts,
            reportsWithZeroTier12Evidence: zeroTier12,
            reportsFullySupported: fullySupported,
            verdictMismatches: mismatches
        )
        return ResearchAuditScanResult(
            aggregate: aggregate,
            reports: reports,
            promotions: promotions,
            secondSourceFlips: secondSourceFlips
        )
    }

    // MARK: - Replay

    static func analyze(record: ResearchRecord, report: BurstResearch) -> ResearchAuditReportResult {
        let claims = report.verification?.claims ?? []
        let recomputedClaims = claims.map { claim in
            ClaimCheck(
                claim: claim.claim,
                status: ReportValidator.auditClaimStatus(evidence: report.evidence, claim: claim),
                evidenceIDs: claim.evidenceIDs,
                note: claim.note
            )
        }
        let verification = ReportValidator.computeVerification(
            evidence: report.evidence,
            claims: recomputedClaims,
            independentPublisherSet: ReportValidator.independentPublisherSet(report.evidence),
            notOnline: notOnline(report)
        )

        let claimResults = zip(claims, recomputedClaims).map { pair in
            let stored = pair.0
            let recomputed = pair.1
            return ResearchAuditClaimResult(
                claim: stored.claim,
                storedStatus: stored.status,
                recomputedStatus: recomputed.status,
                classification: classify(
                    evidenceIDs: stored.evidenceIDs,
                    evidence: report.evidence
                )
            )
        }
        let storedVerdict = report.verification?.verdict
        // A legacy report has no verification object at all. Its effective
        // verdict is `unverified`, which is what the read path shows and what
        // the replay computes, so it is not a mismatch.
        let effectiveStored = storedVerdict ?? .unverified
        return ResearchAuditReportResult(
            id: record.id,
            topic: record.topic,
            depth: report.depth,
            evidenceCount: report.evidence.count,
            claimCount: claims.count,
            supportedCount: recomputedClaims.filter { $0.status == .supports }.count,
            independentPublishers: ReportValidator.independentPublisherSet(report.evidence).count,
            tier12Publishers: independentTier12PublisherCount(report.evidence),
            tier12SupportPublishers: tier12SupportPublisherCount(report),
            firstBlockingClass: blockingOrder.first { candidate in
                claimResults.contains { $0.classification == candidate }
            },
            storedVerdict: storedVerdict,
            recomputedVerdict: verification.verdict,
            verdictMatches: effectiveStored == verification.verdict,
            claims: claimResults
        )
    }
    /// Classifies one claim. The order is the diagnostic order documented on
    /// `ResearchClaimClass`; changing it changes what the numbers mean.
    static func classify(
        evidenceIDs: [String],
        evidence: [EvidenceItem]
    ) -> ResearchClaimClass {
        let ids = Set(evidenceIDs)
        let cited = evidence.filter { ids.contains($0.id) && $0.quoteVerified }
        guard !cited.isEmpty else { return .noVerifiedEvidence }

        let supports = ReportValidator.independentPublishers(for: cited, stance: .supports)
        let refutes = ReportValidator.independentPublishers(for: cited, stance: .refutes)
        if !supports.isEmpty, !refutes.isEmpty { return .conflict }
        if supports.isEmpty, !refutes.isEmpty { return .refuteOnly }
        if supports.isEmpty { return .noSupportStance }

        let tier12 = ReportValidator.tier12Publishers(cited, stance: .supports)
        if supports.count >= 2, !tier12.isEmpty { return .supported }
        if supports.count == 1 {
            return tier12.isEmpty ? .singleTier3 : .singleTier12
        }
        return .multiNoTier12
    }

    /// The same "offline" test the validator uses: no successful search, no
    /// evidence, or no page actually read. Recomputation must not let a report
    /// that never went online claim a stronger verdict than the original run.
    static func notOnline(_ report: BurstResearch) -> Bool {
        report.searchStatus != .succeeded
            || report.evidence.isEmpty
            || (report.method?.pagesRead ?? 0) == 0
    }

    /// Independent publishers that have at least one tier-1/2 item, in the same
    /// publisher key space `computeVerification` uses for strength.
    ///
    /// The tier filter runs before the syndication grouping. Filtering after it
    /// would use the group's first member as the representative and would let
    /// order decide the answer: a portal tier-3 item listed before the wire
    /// tier-1 item would make the whole group count as zero, and a claim's
    /// support count could then exceed its evidence count.
    static func independentTier12PublisherCount(_ evidence: [EvidenceItem]) -> Int {
        ReportValidator.independentPublisherSet(
            evidence.filter { $0.tier.rawValue <= 2 }
        ).count
    }

    /// Verified tier-1/2 publishers that actually support a claim, counted the
    /// way the C class counts them: only quotes a claim cites, only
    /// `.supports`, and one per `syndicationGroup`. Evidence and support are
    /// deliberately different numbers — a report may hold a tier-1 page whose
    /// stance is `unclear` (evidence 1, support 0), and reading the evidence
    /// count as "a tier-1/2 supporter" would overstate what the report has.
    static func tier12SupportPublisherCount(_ report: BurstResearch) -> Int {
        let citedIDs = Set((report.verification?.claims ?? []).flatMap(\.evidenceIDs))
        let cited = report.evidence.filter {
            citedIDs.contains($0.id) && $0.quoteVerified
        }
        return ReportValidator.tier12Publishers(cited, stance: .supports).count
    }

    // MARK: - What-if

    /// Publishers cited only by D-class claims — the ones a tier-catalog edit
    /// would promote first. A publisher that also supports any other claim is
    /// excluded: promoting it would change a report whose problem is not the
    /// D-class gap, which is exactly the kind of movement this check exists to
    /// rule out.
    static func DClassOnlyPublishers(
        report: BurstResearch,
        claims: [ClaimCheck]
    ) -> [String] {
        var dIDs: Set<String> = []
        var otherIDs: Set<String> = []
        for claim in claims {
            let classification = classify(evidenceIDs: claim.evidenceIDs, evidence: report.evidence)
            if classification == .multiNoTier12 {
                dIDs.formUnion(claim.evidenceIDs)
            } else {
                otherIDs.formUnion(claim.evidenceIDs)
            }
        }
        let dPublishers = publishers(of: dIDs, in: report.evidence)
        let otherPublishers = publishers(of: otherIDs, in: report.evidence)
        return dPublishers.subtracting(otherPublishers).sorted()
    }

    /// Recomputes the report with those publishers graded as primary and returns
    /// the change only when the verdict actually moves. Returns nil when the
    /// report has no D-class-only publisher or the verdict stays put.
    static func promotionFlip(
        record: ResearchRecord,
        report: BurstResearch
    ) -> ResearchAuditPromotion? {
        let claims = report.verification?.claims ?? []
        let promoted = DClassOnlyPublishers(report: report, claims: claims)
        guard !promoted.isEmpty else { return nil }

        let before = ReportValidator.computeVerification(
            evidence: report.evidence,
            claims: replayedClaims(claims, evidence: report.evidence),
            independentPublisherSet: ReportValidator.independentPublisherSet(report.evidence),
            notOnline: notOnline(report)
        ).verdict

        let promotedEvidence = promote(promoted, in: report.evidence)
        let after = ReportValidator.computeVerification(
            evidence: promotedEvidence,
            claims: replayedClaims(claims, evidence: promotedEvidence),
            independentPublisherSet: ReportValidator.independentPublisherSet(promotedEvidence),
            notOnline: notOnline(report)
        ).verdict

        guard before != after else { return nil }
        return ResearchAuditPromotion(
            id: record.id,
            topic: record.topic,
            promotedPublishers: promoted,
            before: before,
            after: after
        )
    }

    // MARK: - What-if: a second supporting source

    /// Recomputes every report as if each single-supporter claim gained one
    /// more independent tier-1/2 publisher, and returns only the verdicts that
    /// move.
    ///
    /// The synthetic supporter is a copy that lives and dies inside this
    /// function: nothing is written back to the decoded record. One publisher
    /// per repaired claim, rather than one shared publisher for the report, is
    /// deliberately generous — the ceiling is a "how much could this lever ever
    /// buy" question, not a prediction of the next search.
    ///
    /// This simulates the evidence move only. A claim whose stored quote was not
    /// verified (A), whose evidence never supported it (B), whose evidence
    /// conflicts (F) or whose supporters are all low-tier with no tier-1/2
    /// publisher (D) is left untouched, so it keeps blocking `confirmed` and
    /// `mostlyConfirmed`. A report that already cites a tier-1/2 refuter can
    /// still move to `mixed`, because that branch needs support and refutation
    /// on both sides. That is the point: an added second source cannot repair a
    /// missing or wrong quote.
    static func secondSourceFlip(
        record: ResearchRecord,
        report: BurstResearch
    ) -> ResearchAuditSecondSource? {
        let claims = report.verification?.claims ?? []
        guard !claims.isEmpty else { return nil }

        var augmentedEvidence = report.evidence
        var augmentedClaims: [ClaimCheck] = []
        var added = 0
        for claim in claims {
            let classification = classify(
                evidenceIDs: claim.evidenceIDs,
                evidence: report.evidence
            )
            guard classification == .singleTier12 || classification == .singleTier3 else {
                augmentedClaims.append(claim)
                continue
            }
            added += 1
            let id = syntheticEvidenceID(added: added, in: augmentedEvidence)
            let domain = "whatif-second-source-\(added).invalid"
            augmentedEvidence.append(
                EvidenceItem(
                    id: id,
                    url: "https://\(domain)/support",
                    canonicalURL: "https://\(domain)/support",
                    domain: domain,
                    title: "what-if second source",
                    publishedAt: nil,
                    quote: "what-if second source",
                    quoteVerified: true,
                    stance: .supports,
                    tier: .primary,
                    syndicationGroup: nil,
                    fetchedAt: Date(timeIntervalSince1970: 0),
                    angle: nil
                )
            )
            augmentedClaims.append(
                ClaimCheck(
                    claim: claim.claim,
                    status: claim.status,
                    evidenceIDs: claim.evidenceIDs + [id],
                    note: claim.note
                )
            )
        }
        guard added > 0 else { return nil }

        let before = ReportValidator.computeVerification(
            evidence: report.evidence,
            claims: replayedClaims(claims, evidence: report.evidence),
            independentPublisherSet: ReportValidator.independentPublisherSet(report.evidence),
            notOnline: notOnline(report)
        ).verdict
        let after = ReportValidator.computeVerification(
            evidence: augmentedEvidence,
            claims: replayedClaims(augmentedClaims, evidence: augmentedEvidence),
            independentPublisherSet: ReportValidator.independentPublisherSet(augmentedEvidence),
            notOnline: notOnline(report)
        ).verdict

        guard before != after else { return nil }
        return ResearchAuditSecondSource(
            id: record.id,
            topic: record.topic,
            claimsGainingSupport: added,
            before: before,
            after: after
        )
    }

    /// The synthetic id only has to be unique inside one report; stored ids are
    /// `E1…En`, so the prefix is already safe. The loop keeps the tool correct
    /// if a hand-edited record ever contains the same prefix.
    private static func syntheticEvidenceID(
        added: Int,
        in evidence: [EvidenceItem]
    ) -> String {
        var id = "whatif-second-source-\(added)"
        while evidence.contains(where: { $0.id == id }) {
            id += "-x"
        }
        return id
    }

    private static func publishers(of ids: Set<String>, in evidence: [EvidenceItem]) -> Set<String> {
        Set(
            evidence
                .filter { ids.contains($0.id) }
                .map { ReportValidator.publisherKey(for: $0) }
        )
    }

    private static func replayedClaims(
        _ claims: [ClaimCheck],
        evidence: [EvidenceItem]
    ) -> [ClaimCheck] {
        claims.map { claim in
            ClaimCheck(
                claim: claim.claim,
                status: ReportValidator.auditClaimStatus(evidence: evidence, claim: claim),
                evidenceIDs: claim.evidenceIDs,
                note: claim.note
            )
        }
    }

    /// Copies the evidence, never mutates the decoded record. `EvidenceItem.tier`
    /// is a `let`, so the only way to re-grade is a new value; keeping the copy
    /// local is also what makes "this tool never writes" checkable by eye.
    private static func promote(
        _ publishers: [String],
        in evidence: [EvidenceItem]
    ) -> [EvidenceItem] {
        let promoted = Set(publishers)
        return evidence.map { item in
            guard promoted.contains(ReportValidator.publisherKey(for: item)) else { return item }
            return EvidenceItem(
                id: item.id,
                url: item.url,
                canonicalURL: item.canonicalURL,
                domain: item.domain,
                title: item.title,
                publishedAt: item.publishedAt,
                quote: item.quote,
                quoteVerified: item.quoteVerified,
                stance: item.stance,
                tier: .primary,
                syndicationGroup: item.syndicationGroup,
                fetchedAt: item.fetchedAt,
                angle: item.angle
            )
        }
    }
}

// MARK: - CLI

/// Output is injected so the tool can be exercised without capturing stdout.
struct ResearchAuditArguments: Equatable {
    var recordsDirectory: URL
    var json = false
    var recordFilter: String?
    var whatIfPromoteBlocked = false
    var whatIfSecondSource = false
}

enum ResearchAuditCLI {
    static let defaultRecordsDirectory = ResearchPaths.researchDirectory
        .appendingPathComponent("records", isDirectory: true)

    /// Parses the whole command line or returns nil. Nothing is guessed: an
    /// unknown flag or a missing value exits 2 instead of silently auditing a
    /// different directory than the caller named.
    static func parse(
        _ arguments: [String],
        defaultDirectory: URL = defaultRecordsDirectory
    ) -> ResearchAuditArguments? {
        var parsed = ResearchAuditArguments(recordsDirectory: defaultDirectory)
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--json":
                parsed.json = true
            case "--what-if-promote-blocked":
                parsed.whatIfPromoteBlocked = true
            case "--what-if-second-source":
                parsed.whatIfSecondSource = true
            case "--records":
                index += 1
                guard index < arguments.count, !arguments[index].isEmpty else { return nil }
                parsed.recordsDirectory = URL(fileURLWithPath: arguments[index], isDirectory: true)
            case "--record":
                index += 1
                guard index < arguments.count, !arguments[index].isEmpty else { return nil }
                parsed.recordFilter = arguments[index]
            default:
                return nil
            }
            index += 1
        }
        return parsed
    }

    static func run(
        arguments: [String],
        output: (String) -> Void = { print($0) },
        errorOutput: (String) -> Void = { message in
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
    ) -> Int32 {
        // `arguments` is the whole `CommandLine.arguments`, program path
        // included, matching `AgentHeadless.run`. The path is never a flag.
        guard let parsed = parse(Array(arguments.dropFirst())) else {
            errorOutput("usage: NewsBarAudit [--records <dir>] [--json] [--record <id8>] [--what-if-promote-blocked] [--what-if-second-source]")
            return 2
        }

        let result: ResearchAuditScanResult
        do {
            result = try ResearchVerificationAudit.scan(
                directory: parsed.recordsDirectory,
                recordFilter: parsed.recordFilter,
                whatIfPromoteBlocked: parsed.whatIfPromoteBlocked,
                whatIfSecondSource: parsed.whatIfSecondSource
            )
        } catch {
            errorOutput("cannot read records directory: \(parsed.recordsDirectory.path)")
            return 1
        }

        if parsed.json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(result),
               let text = String(data: data, encoding: .utf8) {
                output(text)
            } else {
                errorOutput("cannot encode audit result")
                return 1
            }
        } else {
            for line in lines(for: result, detailed: parsed.recordFilter != nil) {
                output(line)
            }
        }
        return 0
    }

    static func lines(for result: ResearchAuditScanResult, detailed: Bool) -> [String] {
        var lines: [String] = []
        for report in result.reports {
            let stored = report.storedVerdict?.rawValue ?? "none"
            let blocker = report.firstBlockingClass?.rawValue ?? "none"
            var line = "\(String(report.id.prefix(8)))"
                + " depth=\(report.depth.rawValue)"
                + " evidence=\(report.evidenceCount)"
                + " claims=\(report.claimCount)"
                + " supported=\(report.supportedCount)"
                + " publishers=\(report.independentPublishers)"
                + " tier12Evidence=\(report.tier12Publishers)"
                + " tier12Support=\(report.tier12SupportPublishers)"
                + " blocker=\(blocker)"
                + " stored=\(stored)"
                + " recomputed=\(report.recomputedVerdict.rawValue)"
                + (report.verdictMatches ? "" : " MISMATCH")
                + " topic=\(report.topic)"
            lines.append(line)
            if detailed {
                for claim in report.claims {
                    let storedStatus = claim.storedStatus?.rawValue ?? "none"
                    let recomputedStatus = claim.recomputedStatus?.rawValue ?? "none"
                    line = "    \(claim.classification.rawValue)"
                        + " stored=\(storedStatus)"
                        + " recomputed=\(recomputedStatus)"
                        + " \(claim.claim)"
                    lines.append(line)
                }
            }
        }

        let aggregate = result.aggregate
        lines.append("")
        lines.append(
            "records=\(aggregate.records)"
                + " files=\(aggregate.files)"
                + " undecodable=\(aggregate.undecodableFiles)"
                + " withoutReport=\(aggregate.recordsWithoutReport)"
                + " reports=\(aggregate.reports)"
                + " noClaimReports=\(aggregate.noClaimReports)"
        )
        lines.append("verdicts: " + dictionaryLine(aggregate.verdictCounts))
        lines.append("claimClasses: " + dictionaryLine(aggregate.claimClassCounts))
        lines.append("reportsWithZeroTier12Evidence=\(aggregate.reportsWithZeroTier12Evidence)")
        lines.append("reportsFullySupported=\(aggregate.reportsFullySupported)")
        lines.append("verdictMismatches=\(aggregate.verdictMismatches)")

        if !result.promotions.isEmpty {
            lines.append("")
            lines.append("what-if promote D-class-only publishers to primary:")
            for promotion in result.promotions {
                lines.append(
                    "  \(String(promotion.id.prefix(8)))"
                        + " \(promotion.before.rawValue) -> \(promotion.after.rawValue)"
                        + " publishers=\(promotion.promotedPublishers.joined(separator: ","))"
                        + " topic=\(promotion.topic)"
                )
            }
        }
        if !result.secondSourceFlips.isEmpty {
            lines.append("")
            lines.append("what-if add one tier-1/2 supporter to every single-supporter claim:")
            for flip in result.secondSourceFlips {
                lines.append(
                    "  \(String(flip.id.prefix(8)))"
                        + " \(flip.before.rawValue) -> \(flip.after.rawValue)"
                        + " repairedClaims=\(flip.claimsGainingSupport)"
                        + " topic=\(flip.topic)"
                )
            }
        }
        return lines
    }

    private static func dictionaryLine(_ counts: [String: Int]) -> String {
        counts.keys.sorted().map { "\($0)=\(counts[$0] ?? 0)" }.joined(separator: " ")
    }
}

/// Public entry used by the `NewsBarAudit` executable, mirroring
/// `runNewsBarAgent`: the module owns the rules, the executable only owns its
/// name on the command line.
public func runNewsBarAudit(arguments: [String]) -> Int32 {
    ResearchAuditCLI.run(arguments: arguments)
}
