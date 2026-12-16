import XCTest
@testable import NewsBar

final class ReaderSearchFeedbackTests: XCTestCase {
    private func copy(
        _ feedback: ReaderSearchFeedback,
        input: ReaderSearchFeedback.Input = .init(),
        _ language: AppLanguage
    ) -> String {
        ReaderSearchFeedbackCopy.text(for: feedback, input: input, language: language)
    }

    func testCandidatesCannotHideReadOrRetry() {
        var input = ReaderSearchFeedback.Input()
        input.phase = .running
        input.stage = .read
        input.hasWebRows = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.read))
        input.stage = .summary
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.summary))
        input.phase = .completed
        input.outcome = .timeout
        input.canRetry = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.summaryTimeout, .retrySummary))
        input.isRetrying = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.retry))
        input.restriction = .privateContent
        input.isPrivateContext = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.privateReading, nil))
    }

    func testEmptyComposingInactiveAndStaleInput() {
        var input = ReaderSearchFeedback.Input()
        input.isEmpty = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .none)

        var composing = ReaderSearchFeedback.Input()
        composing.isComposing = true
        composing.hasAnswer = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(composing), .none)

        var inactive = ReaderSearchFeedback.Input()
        inactive.isActive = false
        XCTAssertEqual(ReaderSearchFeedback.resolve(inactive), .none)

        var stale = ReaderSearchFeedback.Input()
        stale.isCurrent = false
        stale.phase = .completed
        stale.hasAnswer = true
        stale.outcome = .noInsight
        stale.notes = [.conflictingSources]
        XCTAssertEqual(ReaderSearchFeedback.resolve(stale), .hint(.webAndSummary))

        XCTAssertEqual(ReaderSearchFeedbackCopy.placeholder(.zh), "搜索或提问")
        XCTAssertEqual(ReaderSearchFeedbackCopy.placeholder(.en), "Search or ask")
    }

    func testRow2PrivacySensitiveLocalIntentAndOffline() {
        var privateInput = ReaderSearchFeedback.Input()
        privateInput.restriction = .privateContent
        privateInput.isPrivateContext = true
        privateInput.consent = .notAsked
        XCTAssertEqual(ReaderSearchFeedback.resolve(privateInput), .notice(.privateReading, nil))
        XCTAssertEqual(copy(.notice(.privateReading, nil), input: privateInput, .zh), "私密阅读中，仅搜索本机。")
        XCTAssertEqual(copy(.notice(.privateReading, nil), input: privateInput, .en), "Private reading. Local results only.")

        var sensitive = ReaderSearchFeedback.Input()
        sensitive.restriction = .privateContent
        sensitive.isPrivateContext = false
        sensitive.consent = .notAsked
        XCTAssertEqual(ReaderSearchFeedback.resolve(sensitive), .notice(.localOnlySearch, nil))
        XCTAssertEqual(copy(.notice(.localOnlySearch, nil), input: sensitive, .zh), "该搜索仅在本机进行。")
        XCTAssertEqual(copy(.notice(.localOnlySearch, nil), input: sensitive, .en), "This search stays on this Mac.")

        var localIntent = ReaderSearchFeedback.Input()
        localIntent.restriction = .obviouslyLocal
        XCTAssertEqual(ReaderSearchFeedback.resolve(localIntent), .notice(.localOnlySearch, nil))

        var offline = ReaderSearchFeedback.Input()
        offline.restriction = .offline
        offline.consent = .notAsked
        XCTAssertEqual(ReaderSearchFeedback.resolve(offline), .notice(.offline, nil))
        XCTAssertEqual(copy(.notice(.offline, nil), input: offline, .zh), "当前离线，仅搜索本机。")
        XCTAssertEqual(copy(.notice(.offline, nil), input: offline, .en), "Offline. Local results only.")
    }

    func testRow3ConsentOffLocalOnlyAndLocalOnlyReason() {
        var off = ReaderSearchFeedback.Input()
        off.consent = .off
        XCTAssertEqual(ReaderSearchFeedback.resolve(off), .notice(.localSearchOnly, nil))
        XCTAssertEqual(copy(.notice(.localSearchOnly, nil), input: off, .zh), "已设置为仅搜索本机。")
        XCTAssertEqual(copy(.notice(.localSearchOnly, nil), input: off, .en), "Local search only.")

        var localOnly = ReaderSearchFeedback.Input()
        localOnly.consent = .localOnly
        XCTAssertEqual(ReaderSearchFeedback.resolve(localOnly), .notice(.localSearchOnly, .settings))

        var budget = ReaderSearchFeedback.Input()
        budget.phase = .localOnly
        budget.localOnlyReason = .automaticBudgetUnavailable
        XCTAssertEqual(ReaderSearchFeedback.resolve(budget), .notice(.dailySearchQuota, nil))

        var unverifiedQuota = ReaderSearchFeedback.Input()
        unverifiedQuota.phase = .localOnly
        unverifiedQuota.localOnlyReason = .automaticQuotaUnavailable
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(unverifiedQuota),
            .notice(.searchQuotaUnavailable, nil)
        )
        XCTAssertEqual(
            copy(.notice(.searchQuotaUnavailable, nil), input: unverifiedQuota, .zh),
            "暂时无法核对搜索额度。"
        )
        XCTAssertEqual(
            copy(.notice(.searchQuotaUnavailable, nil), input: unverifiedQuota, .en),
            "Couldn’t verify the search quota right now."
        )

        var noProviders = ReaderSearchFeedback.Input()
        noProviders.phase = .localOnly
        noProviders.localOnlyReason = .noProviders
        XCTAssertEqual(ReaderSearchFeedback.resolve(noProviders), .notice(.noProvider, .settings))
        XCTAssertEqual(copy(.notice(.noProvider, .settings), input: noProviders, .zh), "没有可用的网页搜索服务。")
        XCTAssertEqual(copy(.notice(.noProvider, .settings), input: noProviders, .en), "No web search provider is available.")

        var localUnauthorized = ReaderSearchFeedback.Input()
        localUnauthorized.phase = .localOnly
        localUnauthorized.localOnlyReason = .notAuthorized
        XCTAssertEqual(ReaderSearchFeedback.resolve(localUnauthorized), .notice(.localSearchOnly, nil))

        var localPrivate = ReaderSearchFeedback.Input()
        localPrivate.phase = .localOnly
        localPrivate.localOnlyReason = .privateContent
        localPrivate.isPrivateContext = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(localPrivate), .notice(.privateReading, nil))

        localPrivate.localOnlyReason = .offline
        XCTAssertEqual(ReaderSearchFeedback.resolve(localPrivate), .notice(.offline, nil))

        localPrivate.localOnlyReason = .obviouslyLocal
        XCTAssertEqual(ReaderSearchFeedback.resolve(localPrivate), .notice(.localOnlySearch, nil))
    }

    func testRow4HintsAndSubmitHelp() {
        var ask = ReaderSearchFeedback.Input()
        ask.consent = .notAsked
        XCTAssertEqual(ReaderSearchFeedback.resolve(ask), .hint(.askPermission))
        XCTAssertEqual(copy(.hint(.askPermission), input: ask, .zh), "按回车选择是否联网搜索")
        XCTAssertEqual(copy(.hint(.askPermission), input: ask, .en), "Press Return to choose whether to search the web.")
        XCTAssertEqual(ReaderSearchFeedbackCopy.submitHelp(input: ask, language: .zh), "选择是否联网")
        XCTAssertEqual(ReaderSearchFeedbackCopy.submitHelp(input: ask, language: .en), "Choose whether to search the web")

        var web = ReaderSearchFeedback.Input()
        web.canSummarize = false
        XCTAssertEqual(ReaderSearchFeedback.resolve(web), .hint(.web))
        XCTAssertEqual(copy(.hint(.web), input: web, .zh), "按回车搜索网页")
        XCTAssertEqual(copy(.hint(.web), input: web, .en), "Press Return to search the web.")

        let both = ReaderSearchFeedback.Input()
        XCTAssertEqual(ReaderSearchFeedback.resolve(both), .hint(.webAndSummary))
        XCTAssertEqual(copy(.hint(.webAndSummary), input: both, .zh), "按回车搜索网页并尝试生成 AI 摘要")
        XCTAssertEqual(copy(.hint(.webAndSummary), input: both, .en), "Press Return to search the web and request an AI summary.")

        var selected = ReaderSearchFeedback.Input()
        selected.hasSelection = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(selected), .hint(.openSelection))
        XCTAssertEqual(copy(.hint(.openSelection), input: selected, .zh), "回车打开 · ⌘↩ 搜索网页")
        XCTAssertEqual(copy(.hint(.openSelection), input: selected, .en), "Return opens · ⌘↩ searches the web")

        var selectedAsk = selected
        selectedAsk.consent = .notAsked
        XCTAssertEqual(copy(.hint(.openSelection), input: selectedAsk, .zh), "回车打开 · ⌘↩ 选择是否联网")
        XCTAssertEqual(copy(.hint(.openSelection), input: selectedAsk, .en), "Return opens · ⌘↩ chooses whether to search the web")
    }

    func testRow5ConsentCopyIsCompleteAndExact() {
        var input = ReaderSearchFeedback.Input()
        input.consent = .notAsked
        input.needsConsent = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .consent)
        XCTAssertEqual(ReaderSearchFeedbackCopy.consentTitle(.zh), "允许联网搜索？")
        XCTAssertEqual(ReaderSearchFeedbackCopy.consentTitle(.en), "Allow web search?")
        XCTAssertEqual(
            ReaderSearchFeedbackCopy.consentBody(.zh),
            "提交的搜索词会发给搜索服务。问题、网页标题和来源信息、最多 3 篇正文节选可能发给 AI。摘要不归档，私密或离线时不外发。可在设置中更改。"
        )
        XCTAssertEqual(
            ReaderSearchFeedbackCopy.consentBody(.en),
            "Submitted queries go to search providers. AI may receive the question, page titles, source details and excerpts from up to 3 pages. Summaries aren’t archived. Nothing is sent while private or offline. Change this in Settings."
        )
        XCTAssertEqual(ReaderSearchFeedbackCopy.consentAllowTitle(.zh), "允许联网")
        XCTAssertEqual(ReaderSearchFeedbackCopy.consentAllowTitle(.en), "Allow web")
        XCTAssertEqual(ReaderSearchFeedbackCopy.consentLocalOnlyTitle(.zh), "仅本机")
        XCTAssertEqual(ReaderSearchFeedbackCopy.consentLocalOnlyTitle(.en), "Local only")

        var restricted = input
        restricted.restriction = .offline
        XCTAssertEqual(ReaderSearchFeedback.resolve(restricted), .notice(.offline, nil))
    }

    func testRow6ProgressAndRetryStages() {
        var input = ReaderSearchFeedback.Input()
        input.phase = .running
        input.stage = .authorization
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.search))
        XCTAssertEqual(copy(.progress(.search), input: input, .zh), "正在搜索网页…")
        XCTAssertEqual(copy(.progress(.search), input: input, .en), "Searching the web…")

        input.stage = .read
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.read))
        XCTAssertEqual(copy(.progress(.read), input: input, .zh), "正在核对网页原文…")
        XCTAssertEqual(copy(.progress(.read), input: input, .en), "Checking articles…")

        input.stage = .summary
        input.deliveryStage = .checking
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.supplement))
        XCTAssertEqual(copy(.progress(.supplement), input: input, .zh), "正在对照原句…")
        XCTAssertEqual(copy(.progress(.supplement), input: input, .en), "Comparing passages…")

        input.deliveryStage = .supplementing
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.supplement))
        XCTAssertEqual(copy(.progress(.supplement), input: input, .zh), "正在补查原文…")
        XCTAssertEqual(copy(.progress(.supplement), input: input, .en), "Checking more evidence…")

        input.deliveryStage = .generating
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.summary))
        XCTAssertEqual(copy(.progress(.summary), input: input, .zh), "正在提炼要点…")
        XCTAssertEqual(copy(.progress(.summary), input: input, .en), "Summarizing…")

        input.deliveryStage = .verifying
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.verify))
        XCTAssertEqual(copy(.progress(.verify), input: input, .zh), "正在核对引文…")
        XCTAssertEqual(copy(.progress(.verify), input: input, .en), "Verifying quotes…")

        input.phase = .completed
        input.isRetrying = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .progress(.retry))
        XCTAssertEqual(copy(.progress(.retry), input: input, .zh), "正在用已有原文重试…")
        XCTAssertEqual(copy(.progress(.retry), input: input, .en), "Retrying with the same articles…")
    }

    func testRow7StoppedAndInvalidated() {
        var stopped = ReaderSearchFeedback.Input()
        stopped.phase = .cancelled
        stopped.hasResults = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(stopped), .notice(.stoppedKept, nil))
        XCTAssertEqual(copy(.notice(.stoppedKept, nil), input: stopped, .zh), "已停止，保留已找到的结果。")
        XCTAssertEqual(copy(.notice(.stoppedKept, nil), input: stopped, .en), "Stopped. Results kept.")

        stopped.hasResults = false
        XCTAssertEqual(ReaderSearchFeedback.resolve(stopped), .notice(.webStopped, nil))
        XCTAssertEqual(copy(.notice(.webStopped, nil), input: stopped, .zh), "联网搜索已停止。")
        XCTAssertEqual(copy(.notice(.webStopped, nil), input: stopped, .en), "Web search stopped.")

        var changed = ReaderSearchFeedback.Input()
        changed.phase = .invalidated
        changed.reason = .configurationChanged
        XCTAssertEqual(ReaderSearchFeedback.resolve(changed), .notice(.settingsChanged, .searchAgain))
        XCTAssertEqual(copy(.notice(.settingsChanged, .settings), input: changed, .zh), "设置已变更，请重新搜索。")
        XCTAssertEqual(copy(.notice(.settingsChanged, .settings), input: changed, .en), "Settings changed. Search again.")

        changed.reason = nil
        XCTAssertEqual(ReaderSearchFeedback.resolve(changed), .notice(.accessChanged, nil))
    }

    func testRow8ConflictsAndMetricMismatchNeverOfferRetry() {
        var conflict = ReaderSearchFeedback.Input()
        conflict.phase = .completed
        conflict.hasWebRows = true
        conflict.outcome = .noInsight
        conflict.notes = [.conflictingSources, .metricMismatch]
        conflict.canRetry = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(conflict), .notice(.conflictSources, nil))
        XCTAssertEqual(copy(.notice(.conflictSources, nil), input: conflict, .zh), "来源说法不一致，暂不下结论。")
        XCTAssertEqual(copy(.notice(.conflictSources, nil), input: conflict, .en), "Sources disagree.")

        conflict.notes = [.metricMismatch]
        XCTAssertEqual(ReaderSearchFeedback.resolve(conflict), .notice(.metricMismatch, nil))
        XCTAssertEqual(copy(.notice(.metricMismatch, nil), input: conflict, .zh), "网页的数字或口径与问题不符。")
        XCTAssertEqual(copy(.notice(.metricMismatch, nil), input: conflict, .en), "The figures or their basis don’t match the question.")

        // Specific content reasons win over generic body reasons and noEvidence,
        // including `.unsupportedDetail`, and never become retryable.
        var generic = conflict
        generic.outcome = .validation
        generic.reason = .unsupportedDetail
        generic.isQuestion = true
        generic.canRetry = true
        generic.notes = [.conflictingSources]
        XCTAssertEqual(ReaderSearchFeedback.resolve(generic), .notice(.conflictSources, nil))
        generic.notes = [.metricMismatch]
        XCTAssertEqual(ReaderSearchFeedback.resolve(generic), .notice(.metricMismatch, nil))

        var noEvidence = generic
        noEvidence.outcome = .noEvidence
        noEvidence.reason = .unsupportedDetail
        noEvidence.notes = [.metricMismatch]
        XCTAssertEqual(ReaderSearchFeedback.resolve(noEvidence), .notice(.metricMismatch, nil))
        noEvidence.notes = [.conflictingSources]
        XCTAssertEqual(ReaderSearchFeedback.resolve(noEvidence), .notice(.conflictSources, nil))
    }

    func testRow9VerifiedAnswerReplacesProgress() {
        var input = ReaderSearchFeedback.Input()
        input.phase = .completed
        input.hasAnswer = true
        input.hasWebRows = true
        input.outcome = .success
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .answer)
        XCTAssertEqual(copy(.answer, input: input, .zh), "")
        XCTAssertEqual(copy(.answer, input: input, .en), "")
    }

    func testRow10NoCandidatesFailureAndSearchQuota() {
        var noHits = ReaderSearchFeedback.Input()
        noHits.phase = .completed
        noHits.outcome = .success
        noHits.reason = .noHits
        XCTAssertEqual(ReaderSearchFeedback.resolve(noHits), .notice(.noHits, nil))
        XCTAssertEqual(copy(.notice(.noHits, nil), input: noHits, .zh), "未找到网页。")
        XCTAssertEqual(copy(.notice(.noHits, nil), input: noHits, .en), "No web pages found.")

        noHits.reason = .noRelevantHits
        XCTAssertEqual(ReaderSearchFeedback.resolve(noHits), .notice(.noRelevantHits, nil))
        XCTAssertEqual(copy(.notice(.noRelevantHits, nil), input: noHits, .zh), "没有找到相关网页。")
        XCTAssertEqual(copy(.notice(.noRelevantHits, nil), input: noHits, .en), "No matching web pages.")

        noHits.reason = .searchTimeout
        XCTAssertEqual(ReaderSearchFeedback.resolve(noHits), .notice(.searchTimeout, .searchAgain))
        XCTAssertEqual(copy(.notice(.searchTimeout, nil), input: noHits, .zh), "网页搜索超时。")
        XCTAssertEqual(copy(.notice(.searchTimeout, nil), input: noHits, .en), "Web search timed out.")

        noHits.reason = nil
        noHits.outcome = .notAttempted
        noHits.notes = [.searchUnavailable]
        XCTAssertEqual(ReaderSearchFeedback.resolve(noHits), .notice(.searchUnavailable, .searchAgain))
        XCTAssertEqual(copy(.notice(.searchUnavailable, nil), input: noHits, .zh), "暂时无法搜索网页。")
        XCTAssertEqual(copy(.notice(.searchUnavailable, nil), input: noHits, .en), "Web search is unavailable.")

        noHits.notes = [.budgetExhausted]
        XCTAssertEqual(ReaderSearchFeedback.resolve(noHits), .notice(.searchLimit, nil))

        noHits.notes = [.automaticBudgetUnavailable]
        XCTAssertEqual(ReaderSearchFeedback.resolve(noHits), .notice(.dailySearchQuota, nil))
        XCTAssertEqual(copy(.notice(.dailySearchQuota, nil), input: noHits, .zh), "今日联网搜索额度已用完。")
        XCTAssertEqual(copy(.notice(.dailySearchQuota, nil), input: noHits, .en), "Daily web search limit reached.")

        noHits.notes = [.automaticQuotaUnavailable]
        XCTAssertEqual(ReaderSearchFeedback.resolve(noHits), .notice(.searchQuotaUnavailable, nil))

        var failed = ReaderSearchFeedback.Input()
        failed.phase = .failed
        failed.failureCode = .searchUnavailable
        XCTAssertEqual(ReaderSearchFeedback.resolve(failed), .notice(.searchUnavailable, .searchAgain))
        failed.providerFailures = [.init(provider: .tavily, reason: .quotaExhausted)]
        XCTAssertEqual(ReaderSearchFeedback.resolve(failed), .notice(.providerQuota, nil))
        failed.providerFailures = [.init(provider: .tavily, reason: .rateLimited)]
        XCTAssertEqual(ReaderSearchFeedback.resolve(failed), .notice(.searchRateLimited, nil))
        failed.providerFailures = []
        failed.notes = [.automaticQuotaUnavailable]
        XCTAssertEqual(ReaderSearchFeedback.resolve(failed), .notice(.searchQuotaUnavailable, nil))
        failed.failureCode = .unexpected
        XCTAssertEqual(ReaderSearchFeedback.resolve(failed), .notice(.searchInterrupted, nil))
    }

    func testGlobalPhaseTimeoutIsNotHiddenByHistoricalProviderFailure() {
        var input = ReaderSearchFeedback.Input()
        input.phase = .completed
        input.reason = .searchTimeout
        input.notes = [.deadlineReached]
        input.providerFailures = [.init(provider: .tavily, reason: .rateLimited)]
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.searchTimeout, .searchAgain))
        input.reason = nil
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.searchTimeout, .searchAgain))
    }

    func testProviderFailureCategoriesKeepSanitizedReasonAndOnlyRetryTemporaryFailures() {
        func input(_ failures: [SearchProviderFailure]) -> ReaderSearchFeedback.Input {
            var value = ReaderSearchFeedback.Input()
            value.phase = .completed
            value.providerFailures = failures
            return value
        }
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .server(503))])),
            .notice(.searchUnavailable, .searchAgain)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .transport)])),
            .notice(.searchUnavailable, .searchAgain)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .timeout)])),
            .notice(.searchTimeout, .searchAgain)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .rateLimited)])),
            .notice(.searchRateLimited, nil)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .firecrawl, reason: .coolingDown(until: Date()))])),
            .notice(.searchRateLimited, nil)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .quotaExhausted)])),
            .notice(.providerQuota, nil)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .server(422))])),
            .notice(.searchRejected, nil)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .authRejected)])),
            .notice(.searchRejected, nil)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .automaticDailyCap)])),
            .notice(.dailySearchQuota, nil)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .automaticQuotaUnavailable)])),
            .notice(.searchQuotaUnavailable, nil)
        )
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(input([.init(provider: .tavily, reason: .disabled)])),
            .notice(.noProvider, .settings)
        )
        XCTAssertEqual(
            ReaderSearchFeedbackCopy.text(for: .notice(.searchRateLimited, nil), language: .zh),
            "搜索服务繁忙，请稍后再试。"
        )
        XCTAssertEqual(
            ReaderSearchFeedbackCopy.text(for: .notice(.searchRateLimited, nil), language: .en),
            "Search service is busy. Try again later."
        )
    }

    func testPartialSourceAndProtocolSummaryNeverBecomeWebUnavailable() {
        var partial = ReaderSearchFeedback.Input()
        partial.phase = .completed
        partial.hasWebRows = true
        partial.providerFailures = [
            .init(provider: .tavily, reason: .rateLimited),
        ]
        XCTAssertEqual(ReaderSearchFeedback.resolve(partial), .notice(.partialSources, nil))

        var protocolFailure = ReaderSearchFeedback.Input()
        protocolFailure.phase = .completed
        protocolFailure.hasWebRows = true
        protocolFailure.outcome = .validation
        protocolFailure.summaryIssue = .protocolViolation
        protocolFailure.canRetry = true
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(protocolFailure),
            .notice(.summaryProtocolError, nil),
            "protocol delivery failure stops the summary and never offers a retry"
        )
        XCTAssertEqual(
            ReaderSearchFeedbackCopy.text(
                for: .notice(.summaryProtocolError, nil),
                input: protocolFailure,
                language: .zh
            ),
            "未能生成 AI 摘要，已保留网页结果。"
        )
        XCTAssertEqual(
            ReaderSearchFeedbackCopy.text(
                for: .notice(.summaryProtocolError, nil),
                input: protocolFailure,
                language: .en
            ),
            "Couldn’t generate the AI summary. Web results are kept."
        )
        var protocolWithoutRows = protocolFailure
        protocolWithoutRows.hasWebRows = false
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(protocolWithoutRows),
            .notice(.summaryProtocolError, nil)
        )
        XCTAssertEqual(
            ReaderSearchFeedbackCopy.text(
                for: .notice(.summaryProtocolError, nil),
                input: protocolWithoutRows,
                language: .zh
            ),
            "未能生成 AI 摘要。"
        )
        XCTAssertEqual(
            ReaderSearchFeedbackCopy.text(
                for: .notice(.summaryProtocolError, nil),
                input: protocolWithoutRows,
                language: .en
            ),
            "Couldn’t generate the AI summary."
        )

        var rejected = protocolFailure
        rejected.summaryIssue = .requestRejected
        rejected.outcome = .validation
        rejected.canRetry = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(rejected), .notice(.summaryRequestRejected, nil))

        var failedProtocol = protocolFailure
        failedProtocol.phase = .failed
        failedProtocol.failureCode = .unexpected
        XCTAssertEqual(
            ReaderSearchFeedback.resolve(failedProtocol),
            .notice(.summaryProtocolError, nil),
            "H2 protocol failure must not report web search as unavailable"
        )
    }

    func testRow11NoUsableBodyIsSpecificAndNeverRetrySummary() {
        let cases: [(ReaderAutoSearchReason, ReaderSearchFeedback.Message, String, String)] = [
            (.tooShort, .insufficientText, "未能读到足够正文，暂不总结。", "Not enough article text to summarize."),
            (.insufficientText, .insufficientText, "未能读到足够正文，暂不总结。", "Not enough article text to summarize."),
            (.subjectMismatch, .textMismatch, "正文与问题不符，暂不总结。", "The text does not match the question."),
            (.readTimeout, .readTimeout, "读取网页超时。", "Article reading timed out."),
            (.outsideWindow, .outsideWindow, "网页正文不在所选时间范围内，暂不总结。", "The article text is outside the selected time range."),
        ]
        for (reason, message, zh, en) in cases {
            var input = ReaderSearchFeedback.Input()
            input.phase = .completed
            input.hasWebRows = true
            input.outcome = .noEvidence
            input.reason = reason
            input.canRetry = true
            XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(message, nil), "\(reason)")
            XCTAssertEqual(copy(.notice(message, nil), input: input, .zh), zh, "\(reason)")
            XCTAssertEqual(copy(.notice(message, nil), input: input, .en), en, "\(reason)")
        }

        var neutral = ReaderSearchFeedback.Input()
        neutral.phase = .completed
        neutral.hasWebRows = true
        neutral.outcome = .noEvidence
        neutral.canRetry = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(neutral), .notice(.insufficientText, nil))
    }

    func testRow12NoIncrementIsVisibleForQuestionsAndOrdinaryTopics() {
        var question = ReaderSearchFeedback.Input()
        question.phase = .completed
        question.hasWebRows = true
        question.outcome = .noInsight
        question.isQuestion = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(question), .notice(.noIncrement, nil))
        XCTAssertEqual(copy(.notice(.noIncrement, nil), input: question, .zh), "没有找到标题之外、可核实的补充。")
        XCTAssertEqual(copy(.notice(.noIncrement, nil), input: question, .en), "No supported detail beyond the headline.")

        // An ordinary topic must not lose its AI slot silently either.
        question.isQuestion = false
        XCTAssertEqual(ReaderSearchFeedback.resolve(question), .notice(.noIncrement, nil))

        var unsupported = question
        unsupported.outcome = .noInsight
        unsupported.reason = .unsupportedDetail
        unsupported.isQuestion = true
        XCTAssertEqual(ReaderSearchFeedback.resolve(unsupported), .notice(.noIncrement, nil))
        unsupported.isQuestion = false
        XCTAssertEqual(ReaderSearchFeedback.resolve(unsupported), .notice(.noIncrement, nil))

        // The same non-silent rule applies when no web row is visible.
        var withoutRows = question
        withoutRows.hasWebRows = false
        withoutRows.outcome = .noInsight
        withoutRows.reason = nil
        withoutRows.notes = []
        XCTAssertEqual(ReaderSearchFeedback.resolve(withoutRows), .notice(.noIncrement, nil))
    }

    func testRow13ConfigurationQuotaAndIdentity() {
        var input = ReaderSearchFeedback.Input()
        input.phase = .completed
        input.hasWebRows = true
        input.outcome = .skip

        input.reason = .missingModel
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.missingModel, .settings))
        XCTAssertEqual(copy(.notice(.missingModel, nil), input: input, .zh), "尚未选择 AI 模型。")
        XCTAssertEqual(copy(.notice(.missingModel, nil), input: input, .en), "No AI model selected.")

        input.reason = .missingProvider
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.providerUnavailable, .settings))
        XCTAssertEqual(copy(.notice(.providerUnavailable, nil), input: input, .zh), "当前 AI 服务不可用，请检查设置。")
        XCTAssertEqual(copy(.notice(.providerUnavailable, nil), input: input, .en), "Check your AI provider settings.")

        input.reason = .aiDisabled
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .none)
        input.reason = .webSummaryDisabled
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .none)
        input.reason = .navigation
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .none)

        input.reason = .summaryDisabled
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.summaryDisabled, nil))

        input.reason = nil
        input.outcome = .configuration
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.notConfigured, .settings))
        XCTAssertEqual(copy(.notice(.notConfigured, nil), input: input, .zh), "尚未配置 AI，已列出搜索结果。")
        XCTAssertEqual(copy(.notice(.notConfigured, nil), input: input, .en), "AI isn’t configured.")

        input.outcome = .skip
        input.notes = [.summaryQuota]
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.aiQuota, nil))
        XCTAssertEqual(copy(.notice(.aiQuota, nil), input: input, .zh), "AI 额度不足，仍可查看网页。")
        XCTAssertEqual(copy(.notice(.aiQuota, nil), input: input, .en), "AI quota reached. Web results are available.")

        input.notes = []
        input.summaryIssue = .missingCredential
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.missingCredential, .settings))
        XCTAssertEqual(copy(.notice(.missingCredential, nil), input: input, .zh), "无法取得 AI 凭据。")
        XCTAssertEqual(copy(.notice(.missingCredential, nil), input: input, .en), "The AI credential is unavailable.")

        input.summaryIssue = .missingModel
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.missingModel, .settings))
        input.summaryIssue = .identityChanged
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.settingsChanged, .searchAgain))
        input.summaryIssue = .quota
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.aiQuota, nil))
        input.summaryIssue = .dispatchLimit
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.summaryLimit, nil))
        input.summaryIssue = .httpRejected
        XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(.summaryAuthFailed, .settings))
    }

    func testRow14SummaryFailuresAreDistinctAndRetryNeedsPermission() {
        let cases: [(ReaderAutoSearchSummaryOutcome, ReaderSearchFeedback.Message, String, String)] = [
            (.auth, .summaryAuthFailed, "AI 服务未能验证凭据，请检查设置。", "The AI service couldn’t verify the credentials. Check settings."),
            (.rateLimit, .summaryRateLimited, "AI 服务请求过多，请稍后重试。", "The AI service is receiving too many requests. Try again later."),
            (.transport, .summaryConnectionFailed, "与 AI 服务的连接中断，请检查网络。", "The connection to the AI service dropped. Check your connection."),
            (.timeout, .summaryTimeout, "摘要超时，已保留结果。", "Summary timed out. Results kept."),
            (.parse, .summaryFormatInvalid, "摘要格式有误，未能生成。", "The summary format was invalid."),
            (.validation, .verificationFailed, "未能核实摘要。", "Couldn’t verify the summary."),
        ]
        for (outcome, message, zh, en) in cases {
            var input = ReaderSearchFeedback.Input()
            input.phase = .completed
            input.hasWebRows = true
            input.outcome = outcome
            input.canRetry = true
            XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(message, .retrySummary), "\(outcome)")
            XCTAssertEqual(copy(.notice(message, .retrySummary), input: input, .zh), zh, "\(outcome)")
            XCTAssertEqual(copy(.notice(message, .retrySummary), input: input, .en), en, "\(outcome)")

            input.canRetry = false
            XCTAssertEqual(ReaderSearchFeedback.resolve(input), .notice(message, nil), "\(outcome)")
        }
    }

    func testEveryMessageHintProgressAndActionHasRealLocalizedCopy() {
        for message in ReaderSearchFeedback.Message.allCases {
            let key = ReaderSearchFeedbackCopy.messageKey(for: message)
            XCTAssertFalse(key.isEmpty)
            let zh = L10n.string(key, language: .zh)
            let en = L10n.string(key, language: .en)
            XCTAssertFalse(zh.isEmpty, key)
            XCTAssertFalse(en.isEmpty, key)
            XCTAssertNotEqual(zh, key, key)
            XCTAssertNotEqual(en, key, key)
            XCTAssertNotEqual(zh, en, "Chinese and English copy should both be present for \(key)")
        }
        for hint in ReaderSearchFeedback.Hint.allCases {
            var input = ReaderSearchFeedback.Input()
            input.consent = hint == .askPermission ? .notAsked : .granted
            input.canSummarize = hint != .web
            input.hasSelection = hint == .openSelection
            let zh = ReaderSearchFeedbackCopy.hintText(hint, input: input, language: .zh)
            let en = ReaderSearchFeedbackCopy.hintText(hint, input: input, language: .en)
            XCTAssertFalse(zh.isEmpty)
            XCTAssertFalse(en.isEmpty)
            XCTAssertNotEqual(zh, en)
        }
        for progress in ReaderSearchFeedback.Progress.allCases {
            let zh = ReaderSearchFeedbackCopy.progressText(progress, input: .init(), language: .zh)
            let en = ReaderSearchFeedbackCopy.progressText(progress, input: .init(), language: .en)
            XCTAssertFalse(zh.isEmpty)
            XCTAssertFalse(en.isEmpty)
            XCTAssertNotEqual(zh, en)
        }
        for action in ReaderSearchFeedback.Action.allCases {
            let zh = ReaderSearchFeedbackCopy.actionTitle(for: action, language: .zh)
            let en = ReaderSearchFeedbackCopy.actionTitle(for: action, language: .en)
            XCTAssertFalse(zh.isEmpty)
            XCTAssertFalse(en.isEmpty)
            XCTAssertNotEqual(zh, en)
        }
        XCTAssertEqual(ReaderSearchFeedbackCopy.actionTitle(for: .retrySummary, language: .zh), "重试摘要")
        XCTAssertEqual(ReaderSearchFeedbackCopy.actionTitle(for: .retrySummary, language: .en), "Retry summary")
        XCTAssertEqual(ReaderSearchFeedbackCopy.actionTitle(for: .searchAgain, language: .zh), "重新搜索")
        XCTAssertEqual(ReaderSearchFeedbackCopy.actionTitle(for: .searchAgain, language: .en), "Search again")
        XCTAssertEqual(ReaderSearchFeedbackCopy.actionTitle(for: .settings, language: .zh), "搜索设置")
        XCTAssertEqual(ReaderSearchFeedbackCopy.actionTitle(for: .settings, language: .en), "Search settings")
    }

    func testSourceCountSingularAndPluralAreDistinct() {
        XCTAssertEqual(
            L10n.string("reader.quickSearch.auto.summary.sourceCountOne", language: .zh),
            "1 篇来源"
        )
        XCTAssertEqual(
            L10n.string("reader.quickSearch.auto.summary.sourceCountOne", language: .en),
            "1 source"
        )
        XCTAssertEqual(
            L10n.string("reader.quickSearch.auto.summary.sourceCountOther", language: .zh, 2),
            "2 篇来源"
        )
        XCTAssertEqual(
            L10n.string("reader.quickSearch.auto.summary.sourceCountOther", language: .en, 2),
            "2 sources"
        )
        XCTAssertEqual(
            L10n.string("reader.quickSearch.auto.summary.sourcesA11yOne", language: .zh),
            "本次摘要共 1 篇来源"
        )
        XCTAssertEqual(
            L10n.string("reader.quickSearch.auto.summary.sourcesA11yOther", language: .en, 3),
            "This summary cites 3 sources"
        )
    }

    func testSubmitHelpNeverClaimsWebSearchBeforeConsent() {
        var input = ReaderSearchFeedback.Input()
        input.consent = .notAsked
        XCTAssertEqual(ReaderSearchFeedbackCopy.submitHelp(input: input, language: .zh), "选择是否联网")
        XCTAssertEqual(ReaderSearchFeedbackCopy.submitHelp(input: input, language: .en), "Choose whether to search the web")

        input.phase = .running
        XCTAssertEqual(ReaderSearchFeedbackCopy.submitHelp(input: input, language: .zh), "停止")
        XCTAssertEqual(ReaderSearchFeedbackCopy.submitHelp(input: input, language: .en), "Stop")

        input.phase = .idle
        input.consent = .granted
        input.isEmpty = true
        XCTAssertEqual(ReaderSearchFeedbackCopy.submitHelp(input: input, language: .zh), "输入内容后搜索")
        input.isEmpty = false
        XCTAssertEqual(ReaderSearchFeedbackCopy.submitHelp(input: input, language: .en), "Search the web")
    }
}
