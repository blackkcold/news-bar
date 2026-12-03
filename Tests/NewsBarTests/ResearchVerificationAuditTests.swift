import Foundation
import XCTest
@testable import NewsBar

/// The audit exists so a change to tier grading or to the verdict rule can be
/// measured against stored reports without launching the app. These tests pin
/// the two things that would silently invalidate that measurement: the class a
/// claim falls into, and the replay of the stored verdict.
final class ResearchVerificationAuditTests: XCTestCase {

    // MARK: - Replay of hand-built reports

    func testFixtureReportsClassifyAndReplayTheirStoredVerdict() {
        let fullySupported = makeRecord(
            id: "11111111-1111-1111-1111-111111111111",
            topic: "fully supported",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .supports),
                item("E2", domain: "beta.example", tier: .major, stance: .supports),
            ],
            claims: [claim("two tier-1/2 supporters", ["E1", "E2"])],
            verdict: .confirmed
        )
        let singleSupporter = makeRecord(
            id: "22222222-2222-2222-2222-222222222222",
            topic: "single supporter",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .supports),
            ],
            claims: [claim("one primary supporter", ["E1"])],
            verdict: .unverified
        )
        let dClass = makeRecord(
            id: "33333333-3333-3333-3333-333333333333",
            topic: "two tier-3 supporters",
            evidence: [
                item("E1", domain: "alpha.example", tier: .industry, stance: .supports),
                item("E2", domain: "beta.example", tier: .social, stance: .supports),
            ],
            claims: [claim("two low-tier supporters", ["E1", "E2"])],
            verdict: .unverified
        )
        let aClass = makeRecord(
            id: "44444444-4444-4444-4444-444444444444",
            topic: "no verified evidence",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .supports, verified: false),
            ],
            claims: [claim("quote was not found in the page", ["E1"])],
            verdict: .unverified
        )

        let cases: [(ResearchRecord, [ResearchClaimClass])] = [
            (fullySupported, [.supported]),
            (singleSupporter, [.singleTier12]),
            (dClass, [.multiNoTier12]),
            (aClass, [.noVerifiedEvidence]),
        ]
        for (record, expected) in cases {
            let report = analyze(record)
            XCTAssertEqual(report.claims.map(\.classification), expected, record.topic)
            XCTAssertTrue(report.verdictMatches, "\(record.topic) stored \(String(describing: report.storedVerdict))")
            XCTAssertEqual(report.recomputedVerdict, report.storedVerdict ?? .unverified)
            XCTAssertEqual(report.supportedCount, expected == [.supported] ? 1 : 0)
        }
    }

    // MARK: - What-if promotion

    func testWhatIfPromotesOnlyDClassPublishersAndFlipsOneReport() throws {
        let fullySupported = makeRecord(
            id: "11111111-1111-1111-1111-111111111111",
            topic: "fully supported",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .supports),
                item("E2", domain: "beta.example", tier: .major, stance: .supports),
            ],
            claims: [claim("two tier-1/2 supporters", ["E1", "E2"])],
            verdict: .confirmed
        )
        let singleSupporter = makeRecord(
            id: "22222222-2222-2222-2222-222222222222",
            topic: "single supporter",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .supports),
            ],
            claims: [claim("one primary supporter", ["E1"])],
            verdict: .unverified
        )
        let dClass = makeRecord(
            id: "33333333-3333-3333-3333-333333333333",
            topic: "two tier-3 supporters",
            evidence: [
                item("E1", domain: "alpha.example", tier: .industry, stance: .supports),
                item("E2", domain: "beta.example", tier: .social, stance: .supports),
            ],
            claims: [claim("two low-tier supporters", ["E1", "E2"])],
            verdict: .unverified
        )
        let aClass = makeRecord(
            id: "44444444-4444-4444-4444-444444444444",
            topic: "no verified evidence",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .supports, verified: false),
            ],
            claims: [claim("quote was not found in the page", ["E1"])],
            verdict: .unverified
        )

        let directory = try makeRecordsDirectory([fullySupported, singleSupporter, dClass, aClass])
        defer { try? FileManager.default.removeItem(at: directory) }

        let replayed = try ResearchVerificationAudit.scan(directory: directory)
        XCTAssertEqual(replayed.aggregate.reports, 4)
        XCTAssertEqual(replayed.aggregate.verdictMismatches, 0)
        XCTAssertEqual(replayed.aggregate.claimClassCounts[ResearchClaimClass.supported.rawValue], 1)
        XCTAssertEqual(replayed.aggregate.claimClassCounts[ResearchClaimClass.singleTier12.rawValue], 1)
        XCTAssertEqual(replayed.aggregate.claimClassCounts[ResearchClaimClass.multiNoTier12.rawValue], 1)
        XCTAssertEqual(replayed.aggregate.claimClassCounts[ResearchClaimClass.noVerifiedEvidence.rawValue], 1)
        XCTAssertTrue(replayed.promotions.isEmpty, "promotion must be opt-in")

        let promoted = try ResearchVerificationAudit.scan(
            directory: directory,
            whatIfPromoteBlocked: true
        )
        XCTAssertEqual(promoted.promotions.count, 1)
        let flip = try XCTUnwrap(promoted.promotions.first)
        XCTAssertEqual(String(flip.id.prefix(8)), "33333333")
        XCTAssertEqual(flip.before, .unverified)
        XCTAssertEqual(flip.after, .confirmed)
        XCTAssertEqual(flip.promotedPublishers, ["alpha.example", "beta.example"])
    }

    // MARK: - Diagnostics compatibility

    func testLegacyDiagnosticsLineWithoutTargetDomainStillDecodes() throws {
        // Exactly the shape written before `targetedTargetDomain` existed. A new
        // optional field must not make yesterday's measurement unreadable.
        let json = """
        {"version":1,"at":1800000000,"depth":"deep","origin":"manual","searchCalls":3,\
        "aiCalls":6,"pagesRead":5,"queriesPlanned":5,"queriesCompleted":5,"candidates":12,\
        "foldedRows":4,"capDropped":0,"gapAllowance":2,"gapQueries":2,"gapPages":4,\
        "targetedSearchHit":true,"targetedGatedPages":2,"targetedSelectedPages":1,\
        "angleCounts":{"time":3},"timelineNodes":5,"nonSeedTimelineNodes":4,\
        "contract":{"verifiedQuotes":8,"nonSeedQuotes":4,"factBearingQuotes":3,\
        "nonSeedDomains":2,"coveredAngles":2,"mandatoryAnglesCovered":2,\
        "unmet":["coveredAngles"]}}
        """
        let decoded = try JSONDecoder().decode(
            ResearchRunDiagnostics.self,
            from: Data(json.utf8)
        )
        XCTAssertNil(decoded.targetedTargetDomain)
        XCTAssertEqual(decoded.searchCalls, 3)
        XCTAssertEqual(decoded.contract.unmet, ["coveredAngles"])
    }

    // MARK: - Status rule matrix

    func testStatusRuleMatrix() {
        let tier12 = item("E1", domain: "alpha.example", tier: .primary, stance: .supports)
        let tier3 = item("E1", domain: "beta.example", tier: .industry, stance: .supports)
        let secondTier3 = item("E2", domain: "gamma.example", tier: .social, stance: .supports)
        let refute12 = item("E2", domain: "delta.example", tier: .primary, stance: .refutes)
        let secondRefute12 = item("E3", domain: "epsilon.example", tier: .major, stance: .refutes)

        XCTAssertNil(ReportValidator.auditClaimStatus(evidence: [tier12], claim: claim("no ids", [])))
        XCTAssertNil(ReportValidator.auditClaimStatus(
            evidence: [item("E1", domain: "alpha.example", tier: .primary, stance: .supports, verified: false)],
            claim: claim("unverified quote only", ["E1"])
        ))
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(evidence: [tier3], claim: claim("one tier-3", ["E1"])),
            .unclear
        )
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(evidence: [tier12], claim: claim("one tier-1/2", ["E1"])),
            .unclear
        )
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(evidence: [tier3, secondTier3], claim: claim("two tier-3", ["E1", "E2"])),
            .unclear
        )
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(
                evidence: [tier12, secondTier3],
                claim: claim("one tier-1/2 + one tier-3", ["E1", "E2"])
            ),
            .supports
        )
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(
                evidence: [refute12, secondRefute12],
                claim: claim("two tier-1/2 refuters", ["E2", "E3"])
            ),
            .refutes
        )
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(
                evidence: [tier12, refute12],
                claim: claim("one support + one refute", ["E1", "E2"])
            ),
            .unclear
        )

        // Two tier-1/2 refuters plus one tier-3 supporter. The first branch
        // needs the support publisher set to be empty, and a tier-3 supporter is
        // still a supporter; the second needs a tier-1/2 supporter, which a
        // tier-3 item is not. Both sides are present, so the answer is unclear.
        let tier3supporter = item("E4", domain: "zeta.example", tier: .industry, stance: .supports)
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(
                evidence: [refute12, secondRefute12, tier3supporter],
                claim: claim("two tier-1/2 refuters + one tier-3 supporter", ["E2", "E3", "E4"])
            ),
            .unclear
        )

        // The same two refuters with a tier-1/2 supporter. The refute branch
        // requires no tier-1/2 support, and the support branch requires no
        // tier-1/2 refute; a real supporter and two real refuters is a conflict
        // of evidence, which this rule reports as unclear.
        let tier12supporter = item("E5", domain: "eta.example", tier: .primary, stance: .supports)
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(
                evidence: [refute12, secondRefute12, tier12supporter],
                claim: claim("two tier-1/2 refuters + one tier-1/2 supporter", ["E2", "E3", "E5"])
            ),
            .unclear
        )

        // One tier-1/2 supporter plus one tier-3 supporter plus one tier-1/2
        // refuter. The support branch has two supporters but must still fail on
        // the non-empty tier-1/2 refute set; without that conjunct this becomes
        // `.supports` and a contested claim is reported as settled.
        let secondTier3supporter = item("E6", domain: "theta.example", tier: .social, stance: .supports)
        XCTAssertEqual(
            ReportValidator.auditClaimStatus(
                evidence: [tier12supporter, secondTier3supporter, refute12],
                claim: claim("one tier-1/2 + one tier-3 support, one tier-1/2 refute", ["E5", "E6", "E2"])
            ),
            .unclear
        )
    }

    // MARK: - Tier must come from a supporting source

    /// A tier-1/2 page that is not a verified supporter must never turn a
    /// single tier-3 supporter into `C_single_tier12`: the class answers "how
    /// many publishers actually back this claim, and at what grade", and the
    /// validator counts only verified `.supports` items.
    func testNonSupportingTier12ItemDoesNotMakeASingleSupporterTier12() {
        let supporter = item("E1", domain: "alpha.example", tier: .industry, stance: .supports)

        let unclear = item("E2", domain: "beta.example", tier: .primary, stance: .unclear)
        XCTAssertEqual(
            ResearchVerificationAudit.classify(evidenceIDs: ["E1", "E2"], evidence: [supporter, unclear]),
            .singleTier3
        )

        let unverified = item("E2", domain: "beta.example", tier: .primary, stance: .supports, verified: false)
        XCTAssertEqual(
            ResearchVerificationAudit.classify(evidenceIDs: ["E1", "E2"], evidence: [supporter, unverified]),
            .singleTier3
        )

        // A verified refuter is not a supporter either, but the mandated class
        // order puts a real conflict ahead of a single-supporter gap, so this is
        // F_conflict — never C_single_tier12.
        let refuting = item("E2", domain: "beta.example", tier: .primary, stance: .refutes)
        let refuteClass = ResearchVerificationAudit.classify(
            evidenceIDs: ["E1", "E2"],
            evidence: [supporter, refuting]
        )
        XCTAssertNotEqual(refuteClass, .singleTier12)
        XCTAssertEqual(refuteClass, .conflict)
    }

    // MARK: - Untested branches

    /// Verified evidence with no stance at all is B, not A: the page was read and
    /// the quote was found, but it neither backs nor contradicts the claim. A
    /// report in this state has evidence to fix, not a missing-page problem.
    func testVerifiedNeutralEvidenceIsClassifiedAsNoSupport() {
        let record = makeRecord(
            id: "55555555-5555-5555-5555-555555555555",
            topic: "neutral evidence",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .unclear),
            ],
            claims: [claim("the page says something else", ["E1"])],
            verdict: .unverified
        )

        let report = analyze(record)
        XCTAssertEqual(report.claims.map(\.classification), [.noSupportStance])
        XCTAssertEqual(report.tier12Publishers, 1)
        XCTAssertEqual(report.tier12SupportPublishers, 0)
        XCTAssertTrue(report.verdictMatches)
    }

    /// Verified evidence that only contradicts the claim is F_refute_only. It is
    /// checked ahead of "no support" because the fix is different: the claim is
    /// wrong, not merely unbacked.
    func testVerifiedRefutationWithoutSupportIsClassifiedAsRefuteOnly() {
        let record = makeRecord(
            id: "66666666-6666-6666-6666-666666666666",
            topic: "refuted only",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .refutes),
            ],
            claims: [claim("the page contradicts this", ["E1"])],
            verdict: .unverified
        )

        let report = analyze(record)
        XCTAssertEqual(report.claims.map(\.classification), [.refuteOnly])
        XCTAssertTrue(report.verdictMatches)
    }

    /// The mismatch counter must reflect the file, not a hard-coded zero. This
    /// record stores `confirmed` on a replay that produces `unverified`, so the
    /// aggregate must report exactly one.
    func testStoredVerdictThatContradictsReplayCountsAsOneMismatch() throws {
        let record = makeRecord(
            id: "77777777-7777-7777-7777-777777777777",
            topic: "stored verdict is too strong",
            evidence: [
                item("E1", domain: "alpha.example", tier: .industry, stance: .supports),
            ],
            claims: [claim("one tier-3 supporter", ["E1"])],
            verdict: .confirmed
        )
        let directory = try makeRecordsDirectory([record])
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try ResearchVerificationAudit.scan(directory: directory)
        XCTAssertEqual(result.aggregate.reports, 1)
        XCTAssertEqual(result.aggregate.verdictMismatches, 1)
        XCTAssertEqual(result.reports.first?.recomputedVerdict, .unverified)
        XCTAssertEqual(result.reports.first?.storedVerdict, .confirmed)
    }

    /// A publisher found in a D-class claim is not promoted when a non-D claim
    /// also cites it. Both D publishers in this fixture are also cited by the
    /// supported claim, so the subtraction leaves nothing: without it both
    /// would be promoted and the report would move from `unverified` to
    /// `confirmed`, which is the exact false flip the subtraction prevents.
    func testPublisherSharedWithANonDClaimIsNotPromoted() throws {
        let record = makeRecord(
            id: "88888888-8888-8888-8888-888888888888",
            topic: "shared D-class publishers",
            evidence: [
                item("E1", domain: "alpha.example", tier: .industry, stance: .supports),
                item("E2", domain: "beta.example", tier: .social, stance: .supports),
                item("E3", domain: "gamma.example", tier: .primary, stance: .supports),
            ],
            claims: [
                claim("two low-tier supporters", ["E1", "E2"]),
                claim("the same two plus a primary supporter", ["E1", "E2", "E3"]),
            ],
            verdict: .unverified
        )
        let report = try XCTUnwrap(record.report)
        XCTAssertTrue(
            ResearchVerificationAudit.DClassOnlyPublishers(
                report: report,
                claims: report.verification?.claims ?? []
            ).isEmpty
        )

        let directory = try makeRecordsDirectory([record])
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try ResearchVerificationAudit.scan(
            directory: directory,
            whatIfPromoteBlocked: true
        )
        XCTAssertTrue(result.promotions.isEmpty)
        XCTAssertEqual(result.reports.first?.recomputedVerdict, .unverified)
        XCTAssertEqual(result.reports.first?.storedVerdict, .unverified)
    }

    // MARK: - Evidence versus support

    /// `tier12Evidence` counts tier-1/2 pages; `tier12Support` counts tier-1/2
    /// publishers that actually support a cited claim. One tier-1 `unclear` page
    /// is evidence 1, support 0, and the printed line must say both.
    func testPrintedLineSeparatesEvidenceFromSupport() throws {
        let record = makeRecord(
            id: "99999999-9999-9999-9999-999999999999",
            topic: "tier-1 page that does not support",
            evidence: [
                item("E1", domain: "alpha.example", tier: .primary, stance: .unclear),
            ],
            claims: [claim("the page is about something else", ["E1"])],
            verdict: .unverified
        )
        let directory = try makeRecordsDirectory([record])
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try ResearchVerificationAudit.scan(directory: directory)
        let lines = ResearchAuditCLI.lines(for: result, detailed: false)
        let reportLine = try XCTUnwrap(lines.first)
        XCTAssertTrue(reportLine.contains("tier12Evidence=1"))
        XCTAssertTrue(reportLine.contains("tier12Support=0"))
        XCTAssertFalse(reportLine.contains(" tier12="))
    }

    // MARK: - What-if: a second supporting source

    /// The optimistic ceiling of "find a second source" must repair only claims
    /// that already have exactly one supporter. A report whose other claim is D
    /// (two low-tier supporters, no tier-1/2) stays blocked after the repair,
    /// which is why this is a different number from the D-class promotion.
    func testWhatIfSecondSourceRepairsOnlySingleSupporterClaims() throws {
        let twoSingleSupporterClaims = makeRecord(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            topic: "two single-supporter claims",
            evidence: [
                item("E1", domain: "alpha.example", tier: .industry, stance: .supports),
                item("E2", domain: "beta.example", tier: .social, stance: .supports),
            ],
            claims: [
                claim("first one tier-3 supporter", ["E1"]),
                claim("second one tier-3 supporter", ["E2"]),
            ],
            verdict: .unverified
        )
        let oneSingleSupporterClaim = makeRecord(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            topic: "one single-supporter claim",
            evidence: [
                item("E1", domain: "alpha.example", tier: .industry, stance: .supports),
            ],
            claims: [claim("one tier-3 supporter", ["E1"])],
            verdict: .unverified
        )
        let blockedByDClaim = makeRecord(
            id: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
            topic: "one single-supporter and one D claim",
            evidence: [
                item("E1", domain: "alpha.example", tier: .industry, stance: .supports),
                item("E2", domain: "beta.example", tier: .industry, stance: .supports),
                item("E3", domain: "gamma.example", tier: .social, stance: .supports),
            ],
            claims: [
                claim("one tier-3 supporter", ["E1"]),
                claim("two low-tier supporters", ["E2", "E3"]),
            ],
            verdict: .unverified
        )
        // A claim whose only supporter is already tier-1/2 (C_single_tier12).
        // The 12 measured flips include five reports of this kind, so the guard
        // must accept both C classes; a fixture set made only of tier-3
        // supporters would stay green if the tier-1/2 branch were deleted.
        let singleTier12Claim = makeRecord(
            id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD",
            topic: "one tier-1/2 supporter",
            evidence: [
                item("E1", domain: "delta.example", tier: .primary, stance: .supports),
            ],
            claims: [claim("one tier-1/2 supporter", ["E1"])],
            verdict: .unverified
        )

        let directory = try makeRecordsDirectory([
            twoSingleSupporterClaims,
            oneSingleSupporterClaim,
            blockedByDClaim,
            singleTier12Claim,
        ])
        defer { try? FileManager.default.removeItem(at: directory) }

        let plain = try ResearchVerificationAudit.scan(directory: directory)
        XCTAssertTrue(plain.secondSourceFlips.isEmpty, "second-source simulation must be opt-in")

        let simulated = try ResearchVerificationAudit.scan(
            directory: directory,
            whatIfSecondSource: true
        )
        XCTAssertEqual(simulated.secondSourceFlips.count, 3)
        let byID = Dictionary(
            uniqueKeysWithValues: simulated.secondSourceFlips.map {
                (String($0.id.prefix(8)), $0)
            }
        )

        let twoFlips = try XCTUnwrap(byID["AAAAAAAA"])
        XCTAssertEqual(twoFlips.before, .unverified)
        XCTAssertEqual(twoFlips.after, .confirmed)
        XCTAssertEqual(twoFlips.claimsGainingSupport, 2)

        let oneFlip = try XCTUnwrap(byID["BBBBBBBB"])
        XCTAssertEqual(oneFlip.before, .unverified)
        XCTAssertEqual(oneFlip.after, .mostlyConfirmed)
        XCTAssertEqual(oneFlip.claimsGainingSupport, 1)

        let tier12Flip = try XCTUnwrap(byID["DDDDDDDD"])
        XCTAssertEqual(tier12Flip.before, .unverified)
        XCTAssertEqual(tier12Flip.after, .confirmed)
        XCTAssertEqual(tier12Flip.claimsGainingSupport, 1)

        XCTAssertNil(byID["CCCCCCCC"], "a D claim still blocks the report after the repair")
        XCTAssertEqual(
            simulated.reports.first { $0.id.hasPrefix("CCCCCCCC") }?.recomputedVerdict,
            .unverified
        )
        // The repair is local to the simulation: decoding the records again
        // still shows the stored evidence and no synthetic item on disk.
        XCTAssertEqual(
            simulated.reports.first { $0.id.hasPrefix("AAAAAAAA") }?.evidenceCount,
            2
        )
        let reloaded = try ResearchVerificationAudit.scan(directory: directory)
        XCTAssertEqual(
            reloaded.reports.first { $0.id.hasPrefix("AAAAAAAA") }?.evidenceCount,
            2
        )
        let storedJSON = try String(
            contentsOf: directory.appendingPathComponent("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA.json"),
            encoding: .utf8
        )
        XCTAssertFalse(storedJSON.contains("whatif-second-source"))
    }

    /// The tier-1/2 evidence count must not depend on which syndicated copy was
    /// decoded first. Counting the group by its first member made a portal
    /// tier-3 copy hide the wire tier-1 copy behind it.
    func testTier12EvidenceUsesTheTier12MemberOfASyndicationGroup() {
        let portal = item(
            "E1", domain: "portal.example", tier: .social, stance: .supports, group: "wire-story"
        )
        let wire = item(
            "E2", domain: "wire.example", tier: .primary, stance: .supports, group: "wire-story"
        )
        XCTAssertEqual(ResearchVerificationAudit.independentTier12PublisherCount([portal, wire]), 1)
        XCTAssertEqual(ResearchVerificationAudit.independentTier12PublisherCount([wire, portal]), 1)
    }

    // MARK: - Fixtures

    private func analyze(_ record: ResearchRecord) -> ResearchAuditReportResult {
        guard let report = record.report else {
            XCTFail("fixture has no report")
            return ResearchVerificationAudit.analyze(record: record, report: BurstResearch())
        }
        return ResearchVerificationAudit.analyze(record: record, report: report)
    }

    private func item(
        _ id: String,
        domain: String,
        tier: SourceTier,
        stance: EvidenceStance,
        verified: Bool = true,
        group: String? = nil
    ) -> EvidenceItem {
        EvidenceItem(
            id: id,
            url: "https://\(domain)/\(id)",
            canonicalURL: "https://\(domain)/\(id)",
            domain: domain,
            title: "title \(id)",
            publishedAt: nil,
            quote: "quote \(id)",
            quoteVerified: verified,
            stance: stance,
            tier: tier,
            syndicationGroup: group,
            fetchedAt: Date(timeIntervalSince1970: 0),
            angle: nil
        )
    }

    private func claim(_ text: String, _ ids: [String]) -> ClaimCheck {
        ClaimCheck(claim: text, status: nil, evidenceIDs: ids, note: "")
    }

    private func makeRecord(
        id: String,
        topic: String,
        evidence: [EvidenceItem],
        claims: [ClaimCheck],
        verdict: VerificationReport.Verdict
    ) -> ResearchRecord {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var verification = VerificationReport()
        verification.verdict = verdict
        verification.claims = claims
        let report = BurstResearch(
            summary: "summary",
            overview: "overview",
            searchStatus: .succeeded,
            evidence: evidence,
            verification: verification,
            generatedAt: date,
            promptVersion: 3,
            depth: .standard,
            method: ResearchMethod(
                providers: ["test"],
                queries: ["query"],
                pagesRead: 3,
                recency: "90d",
                generatedAt: date,
                promptVersion: 3,
                failovers: 0
            )
        )
        return ResearchRecord(
            id: id,
            topicKey: "key-\(id)",
            origin: .manual,
            topic: topic,
            aliases: [],
            seed: ResearchSeed(
                itemID: nil,
                title: topic,
                url: nil,
                source: .weibo,
                publishedAt: nil,
                initialSummary: ""
            ),
            createdAt: date,
            lastSeenAt: date,
            updatedAt: date,
            lastAccessedAt: date,
            isPinned: false,
            isRead: true,
            status: .ready,
            report: report,
            run: ResearchRun(),
            reportVersion: 2
        )
    }

    private func makeRecordsDirectory(_ records: [ResearchRecord]) throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("newsbar-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for record in records {
            let data = try JSONEncoder().encode(record)
            try data.write(to: directory.appendingPathComponent("\(record.id).json"))
        }
        return directory
    }
}
