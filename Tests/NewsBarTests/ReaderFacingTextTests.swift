import XCTest
@testable import NewsBar

final class ReaderFacingTextTests: XCTestCase {

    func testDetectsInternalVocabularyInReaderFields() {
        XCTAssertTrue(ReaderFacingText.containsInternalTerm("现有证据卡支持的时间线"))
        XCTAssertTrue(ReaderFacingText.containsInternalTerm("种子文章试图回看这次发布"))
        XCTAssertTrue(ReaderFacingText.containsInternalTerm("来源档案仅作背景"))
        XCTAssertTrue(ReaderFacingText.containsInternalTerm("evidence cards were not returned"))
        XCTAssertTrue(ReaderFacingText.containsInternalTerm("the model returned no timeline"))
    }

    /// A news report may legitimately be about seeds, models or clients. Only
    /// this app's machinery phrases may trip the guard.
    func testDoesNotFlagLegitimateNewsSubjects() {
        XCTAssertFalse(ReaderFacingText.containsInternalTerm("该模型将于明年发布"))
        XCTAssertFalse(ReaderFacingText.containsInternalTerm("公司完成种子轮融资"))
        XCTAssertFalse(ReaderFacingText.containsInternalTerm("客户端下载量突破一亿"))
        XCTAssertFalse(ReaderFacingText.containsInternalTerm("研究人员记录了种子发芽率"))
    }

    func testFindingsNameTheOffendingField() {
        var draft = ResearchDraft()
        draft.summary = "正常概要"
        draft.overview = "本次种子来自热搜。"
        draft.timeline = [
            TimelineNode(date: "2026-01-01", title: "发布会", detail: "证据卡显示销量回升"),
        ]
        draft.limitations = "公开来源有限"

        let findings = ReaderFacingText.findings(in: draft)
        XCTAssertEqual(findings.map(\.field), ["overview", "timeline[0].detail"])
    }

    func testEnforceHidesDirtyProseAndKeepsCleanContent() {
        var report = BurstResearch()
        report.summary = "正常概要"
        report.overview = "现有证据卡支持的时间线集中在 2018 年。"
        report.timeline = [
            TimelineNode(date: "2026-01-01", title: "发布会", detail: "干净的事实细节"),
            TimelineNode(date: "2026-02-01", title: "证据卡显示", detail: "干净的细节"),
            TimelineNode(date: "2026-03-01", title: "收购完成", detail: "模型没有返回更多信息"),
        ]
        report.limitations = "公开来源有限\n证据卡覆盖不足"

        let cleaned = ReaderFacingText.enforce(report)

        XCTAssertEqual(cleaned.summary, "正常概要")
        XCTAssertEqual(cleaned.overview, "")
        XCTAssertEqual(cleaned.limitations, "公开来源有限")
        XCTAssertEqual(cleaned.timeline.count, 2)
        XCTAssertEqual(cleaned.timeline.first?.title, "发布会")
        XCTAssertEqual(cleaned.timeline.first?.detail, "干净的事实细节")
        XCTAssertEqual(cleaned.timeline.last?.title, "收购完成")
        XCTAssertEqual(cleaned.timeline.last?.detail, "")
    }

    /// Key points are the first thing the popup draws, so pipeline vocabulary
    /// there is the worst leak in the report. A card is dropped, not blanked: an
    /// empty row above the prose is worse than one card fewer, and the surviving
    /// cards are still true independent points.
    ///
    /// This card carries a figure, so the substance gate lets it through — the
    /// safety net is the only thing that stops it.
    func testEnforceDropsDirtyKeyPoints() {
        var report = BurstResearch()
        report.summary = "正常概要"
        report.brief = [
            BriefItem(label: "施行时间", text: "据证据卡 E3，条款自 2027 年起施行。", evidenceIDs: ["E3"]),
            BriefItem(label: "新规内容", text: "取消贷款罚息利率上下限。"),
            BriefItem(label: "证据编号", text: "2027 年 3 月 21 日起施行。"),
        ]

        let cleaned = ReaderFacingText.enforce(report)

        XCTAssertEqual(
            cleaned.brief.map(\.label), ["新规内容"],
            "a card that names internal machinery must not reach the first screen"
        )
        XCTAssertEqual(cleaned.brief.first?.text, "取消贷款罚息利率上下限。")
    }

    /// The check also has to exist in the draft path, which is what runs on a
    /// fresh synthesis before the report is built.
    func testDraftFindingsIncludeKeyPoints() {
        var draft = ResearchDraft()
        draft.summary = "正常概要"
        draft.brief = [BriefItem(label: "A", text: "证据卡显示条款自 2027 年起施行。")]

        let findings = ReaderFacingText.findings(in: draft)

        XCTAssertTrue(
            findings.contains { $0.field.hasPrefix("brief") },
            "the draft path must see key points too, or a fresh run leaks what a stored one does not"
        )
    }

    func testEnforceClearsDirtyClaimNotes() {
        var report = BurstResearch()
        report.verification = VerificationReport(
            verdict: .confirmed,
            strength: 2,
            independentSources: 2,
            claims: [
                ClaimCheck(
                    claim: "销量回升",
                    status: .supports,
                    evidenceIDs: ["E1"],
                    note: "证据卡支持"
                ),
            ],
            conflicts: ["来源档案存在分歧"],
            missing: ["公开资料有限"]
        )

        let cleaned = ReaderFacingText.enforce(report)

        XCTAssertEqual(cleaned.verification?.claims.first?.note, "")
        XCTAssertEqual(cleaned.verification?.conflicts, [])
        XCTAssertEqual(cleaned.verification?.missing, ["公开资料有限"])
        XCTAssertEqual(cleaned.verification?.claims.first?.evidenceIDs, ["E1"])
    }

    func testSynthesisPromptsRequireReaderLanguage() {
        let zh = ResearchPrompts.synthesisSystemPrompt(language: .zh, hasEvidence: true)
        XCTAssertTrue(zh.contains("普通读者"))
        XCTAssertTrue(zh.contains("证据卡"))
        XCTAssertTrue(zh.contains("任何正文都不得出现 E 编号"))

        let en = ResearchPrompts.synthesisSystemPrompt(language: .en, hasEvidence: true)
        XCTAssertTrue(en.contains("ordinary readers"))
        XCTAssertTrue(en.contains("evidence card"))
        XCTAssertTrue(en.contains("no prose may contain E-numbers"))

        let zhEmpty = ResearchPrompts.synthesisSystemPrompt(language: .zh, hasEvidence: false)
        XCTAssertFalse(zhEmpty.contains("不要描绘"))
        XCTAssertTrue(zhEmpty.contains("不要描述研究过程"))
    }

    /// A stored report's claim added "2025年" to a figure its cited quote gave as
    /// a 2026 forecast. Both synthesis blocks must forbid that addition.
    func testSynthesisClaimsStayInsideCitedQuotes() {
        let zh = ResearchPrompts.synthesisSystemPrompt(language: .zh, hasEvidence: true)
        XCTAssertTrue(zh.contains("不得补写"))
        XCTAssertTrue(zh.contains("需要引文之外来源的细节写进 overview"))
        XCTAssertTrue(zh.contains("话题本身已经确定的年份可以用"))

        let en = ResearchPrompts.synthesisSystemPrompt(language: .en, hasEvidence: true)
        XCTAssertTrue(en.contains("Never add a year"))
        XCTAssertTrue(en.contains("belongs in the overview, not in claims"))
        XCTAssertTrue(en.contains("a year fixed by the topic itself is allowed"))
    }

    func testUserPromptSchemaDescribesReaderFacingOverview() {
        let seed = ResearchPrompts.SeedContext(
            title: "测试事件",
            summary: "摘要",
            sourceName: "微博",
            url: nil,
            publishedAt: nil
        )
        let zh = ResearchPrompts.synthesisUserPrompt(
            seed: seed,
            claims: [],
            evidence: [],
            dossier: [],
            trendContext: "",
            language: .zh
        )
        XCTAssertTrue(zh.contains("面向读者的 2–4 段事件脉络"))
        XCTAssertTrue(zh.contains("已核实引文"))
        XCTAssertFalse(zh.contains("证据卡（可引用"))

        let en = ResearchPrompts.synthesisUserPrompt(
            seed: seed,
            claims: [],
            evidence: [],
            dossier: [],
            trendContext: "",
            language: .en
        )
        XCTAssertTrue(en.contains("Verified quotes"))
        XCTAssertTrue(en.contains("2–4 reader-facing paragraphs"))
    }

    /// The synthesis prompt has to ask for the cards and say how to write when
    /// the quotes do not answer the headline.
    ///
    /// Without the first, the field never appears in the model's output and the
    /// popup falls back to prose forever. Without the second, the model is left
    /// with only prohibitions and does the safest compliant thing: it writes
    /// "the reports do not mention it" for three paragraphs. That is measured
    /// behaviour — 14% of this machine's reports had an overview about source
    /// provenance rather than about the event.
    func testSynthesisPromptAsksForKeyPointsAndSubstance() {
        let zh = ResearchPrompts.synthesisSystemPrompt(language: .zh, hasEvidence: true)
        XCTAssertTrue(zh.contains("要点（brief）"), "the prompt must ask for the cards")
        XCTAssertTrue(zh.contains("3–5 条"), "the count must be stated")
        XCTAssertTrue(
            zh.contains("必须含一个具体数字、日期或具名主体"),
            "a card with no substance is noise, and the prompt must say so"
        )
        XCTAssertTrue(
            zh.contains("绝不把「我没有搜到」写成「这件事无法确认」"),
            "the model must be told what to write instead of meta-commentary"
        )
        XCTAssertTrue(
            zh.contains("留空 evidenceIDs"),
            "background points must be distinguishable from verified ones"
        )

        let en = ResearchPrompts.synthesisSystemPrompt(language: .en, hasEvidence: true)
        XCTAssertTrue(en.contains("Key points (brief)"))
        XCTAssertTrue(en.contains("figure, a date, or a named party"))
        XCTAssertTrue(en.contains("A failed search is a search result, not a finding"))
    }

    /// The no-evidence branch also has to ask for cards, and has to forbid
    /// presenting them as verified.
    func testNoEvidencePromptAsksForBackgroundCards() {
        let zh = ResearchPrompts.synthesisSystemPrompt(language: .zh, hasEvidence: false)
        XCTAssertTrue(zh.contains("要点（brief）"))
        XCTAssertTrue(zh.contains("这里写的是背景，不得声称已核实"))

        let en = ResearchPrompts.synthesisSystemPrompt(language: .en, hasEvidence: false)
        XCTAssertTrue(en.contains("Key points (brief)"))
        XCTAssertTrue(en.contains("never present one as verified"))
    }

    /// The user prompt's schema is what the model copies. A field missing here
    /// is a field the model does not emit, even when the system prompt asks.
    func testUserPromptSchemaIncludesBrief() {
        let seed = ResearchPrompts.SeedContext(
            title: "测试事件",
            summary: "摘要",
            sourceName: "微博",
            url: nil,
            publishedAt: nil
        )
        let zh = ResearchPrompts.synthesisUserPrompt(
            seed: seed, claims: [], evidence: [], dossier: [], trendContext: "", language: .zh
        )
        XCTAssertTrue(zh.contains("\"brief\":["), "the schema must declare the field")
        XCTAssertTrue(zh.contains("\"label\""))
        XCTAssertTrue(zh.contains("\"text\""))

        let en = ResearchPrompts.synthesisUserPrompt(
            seed: seed, claims: [], evidence: [], dossier: [], trendContext: "", language: .en
        )
        XCTAssertTrue(en.contains("\"brief\":["))
    }

    /// A model that follows the schema exactly must produce cards that survive
    /// validation. This is the join between the prompt and the gate: if the
    /// schema asked for something the gate always rejects, every report would
    /// quietly have no cards and no test would notice.
    func testSchemaShapedOutputSurvivesValidation() throws {
        let json = """
        {"summary":"一句话。","overview":"一段背景。",
         "brief":[
           {"label":"施行时间","text":"2027 年 3 月 21 日起施行。","angle":"next","evidenceIDs":["E1"]},
           {"label":"新规内容","text":"取消贷款罚息利率上下限。","angle":"structure","evidenceIDs":[]}
         ],
         "timeline":[],"claims":[],"conflicts":[],"missing":[],"limitations":""}
        """
        let draft = try XCTUnwrap(ResearchReportParser.synthesis(from: json))
        let kept = ReportValidator.validatedBrief(
            draft.brief,
            evidence: [
                EvidenceItem(
                    id: "E1",
                    url: "https://example.org/a",
                    canonicalURL: "https://example.org/a",
                    domain: "example.org",
                    title: "T",
                    publishedAt: nil,
                    quote: "Q",
                    quoteVerified: true,
                    stance: .supports,
                    tier: .major,
                    syndicationGroup: nil,
                    fetchedAt: Date()
                ),
            ]
        )

        XCTAssertEqual(kept.count, 2, "both schema-shaped cards must survive")
        XCTAssertEqual(kept.first?.evidenceIDs, ["E1"])
        XCTAssertTrue(kept.last?.evidenceIDs.isEmpty == true)
        XCTAssertEqual(kept.first?.angle, .next)
    }

    func testRewritePromptProtectsStructure() {
        let zh = ResearchPrompts.readerRewriteUserPrompt(rawOutput: "{}", language: .zh)
        XCTAssertTrue(zh.contains("不得改变事实、日期、evidenceIDs"))
        XCTAssertTrue(zh.contains("不得增删事件"))

        let en = ResearchPrompts.readerRewriteUserPrompt(rawOutput: "{}", language: .en)
        XCTAssertTrue(en.contains("Do not change facts, dates, evidenceIDs"))
    }
}
