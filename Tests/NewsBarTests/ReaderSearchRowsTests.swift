import XCTest
@testable import NewsBar

final class ReaderSearchRowsTests: XCTestCase {
    func testSameArticleKeepsOneRowAndLocalAction() throws {
        let item = NewsItem(title: "本机新闻", url: "https://news.example/a?utm_source=x", source: .weibo)
        let entry = QuickSearchRowEntry(result: .news(item), duplicates: [])
        let hit = SearchHit(url: "https://news.example/a", title: "网页标题", snippet: "",
                            provider: .tavily, providerRank: 1)
        let web = QuickSearchWebCandidate(hit: hit, relevance: 1, isOnTopic: true,
                                          tier: .primary, isExternalNew: false, duplicateOf: nil)
        let rows = ReaderSearchRows.compose(
            local: .init(primaryRows: [entry]), web: [web], expanded: false,
            researchOpen: false, partialOpen: false
        )
        XCTAssertEqual(rows.primary.count, 1)
        let row = try XCTUnwrap(rows.visible.first)
        guard case .web(_, let local) = row.payload else { return XCTFail("网页位置丢失") }
        XCTAssertEqual(local?.id, entry.id)
        XCTAssertEqual(rows.navigableIDs, [row.id])
        XCTAssertEqual(rows.moreCount, 0)
    }

    func testWebOrderThenLocalAndCountsStayExact() throws {
        let web = (0..<3).map { index in
            webCandidate(
                url: "https://web.example/\(index)",
                title: "Web \(index)",
                providerRank: index + 1
            )
        }
        let localEntries = (0..<16).map { index in
            let item = NewsItem(
                title: "Local \(index)",
                url: "https://news.example/local-\(index)",
                source: .weibo
            )
            return QuickSearchRowEntry(result: .news(item), duplicates: [])
        }
        let snapshot = QuickSearchPresentationSnapshot(primaryRows: localEntries)

        let collapsed = ReaderSearchRows.compose(
            local: snapshot,
            web: web,
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(collapsed.primary.count, 19)
        XCTAssertEqual(collapsed.visible.count, 5)
        XCTAssertEqual(collapsed.navigableIDs.count, 5)
        XCTAssertEqual(collapsed.moreCount, 14)

        guard case .web(let firstWeb, _) = collapsed.primary[0].payload else {
            return XCTFail("网页应先出现")
        }
        XCTAssertEqual(firstWeb.hit.url, "https://web.example/0")
        guard case .local(let fifthLocal) = collapsed.primary[3].payload,
              case .news(let firstLocal) = fifthLocal.result else {
            return XCTFail("本机顺序应保持")
        }
        XCTAssertEqual(firstLocal.title, "Local 0")

        let sixthID = collapsed.primary[5].id
        XCTAssertNil(collapsed.row(id: sixthID))
        XCTAssertFalse(collapsed.navigableIDs.contains(sixthID))

        let expanded = ReaderSearchRows.compose(
            local: snapshot,
            web: web,
            expanded: true,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(expanded.primary.count, 19)
        XCTAssertEqual(expanded.visible.count, 19)
        XCTAssertEqual(expanded.navigableIDs.count, 19)
        XCTAssertEqual(expanded.moreCount, 14)
        XCTAssertNotNil(expanded.row(id: sixthID))
    }

    func testLocalOnlyFifteenRowsStayFifteenAndPrimaryExcludesResearchAndPartial() {
        let localEntries = (0..<15).map { index in
            let item = NewsItem(
                title: "Local \(index)",
                url: "https://news.example/local-only-\(index)",
                source: .weibo
            )
            return QuickSearchRowEntry(result: .news(item), duplicates: [])
        }
        let partial = QuickSearchRowEntry(
            result: .news(NewsItem(
                title: "Partial",
                url: "https://news.example/partial-only",
                source: .weibo
            )),
            duplicates: []
        )
        let research = QuickSearchRowEntry(
            result: .workspace(.evidence(
                id: "research-only",
                subjectID: "subject",
                title: "Research",
                snippet: "snippet",
                url: "https://news.example/research"
            )),
            duplicates: []
        )
        let snapshot = QuickSearchPresentationSnapshot(
            primaryRows: localEntries + [research],
            partialRows: [partial]
        )
        let rows = ReaderSearchRows.compose(
            local: snapshot,
            web: [],
            expanded: true,
            researchOpen: true,
            partialOpen: true
        )
        XCTAssertEqual(rows.primary.count, 15, "local-only count excludes research and partial rows")
        XCTAssertEqual(rows.research.count, 1)
        XCTAssertEqual(rows.partial.count, 1)
        XCTAssertTrue(rows.primary.allSatisfy {
            if case .local = $0.payload { return true }
            return false
        })
    }

    func testCrossSourceDuplicateReducesCountByOne() {
        let web = [
            webCandidate(url: "https://news.example/local-0?utm_source=web", title: "重复网页", providerRank: 1),
            webCandidate(url: "https://web.example/1", title: "Web 1", providerRank: 2),
            webCandidate(url: "https://web.example/2", title: "Web 2", providerRank: 3),
        ]
        let localEntries = (0..<16).map { index in
            let item = NewsItem(
                title: "Local \(index)",
                url: "https://news.example/local-\(index)?utm_medium=feed",
                source: .weibo
            )
            return QuickSearchRowEntry(result: .news(item), duplicates: [])
        }
        let rows = ReaderSearchRows.compose(
            local: QuickSearchPresentationSnapshot(primaryRows: localEntries),
            web: web,
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(rows.primary.count, 18)
        XCTAssertEqual(rows.visible.count, 5)
        XCTAssertEqual(rows.navigableIDs.count, 5)
        XCTAssertEqual(rows.moreCount, 13)
        guard case .web(_, let local) = rows.primary[0].payload else {
            return XCTFail("跨来源重复应留在网页行")
        }
        XCTAssertEqual(local?.result.id, localEntries[0].id)
    }

    func testFilterCannotDeleteWebHit() {
        let web = (0..<3).map { index in
            webCandidate(url: "https://web.example/filter-\(index)", title: "Web \(index)", providerRank: index + 1)
        }
        let rows = ReaderSearchRows.compose(
            local: QuickSearchPresentationSnapshot(),
            web: web,
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(rows.primary.count, 3)
        XCTAssertEqual(rows.visible.count, 3)
        XCTAssertEqual(rows.navigableIDs.count, 3)
        XCTAssertTrue(rows.partial.isEmpty)
        XCTAssertEqual(rows.moreCount, 0)
    }

    func testStaleLocalOrWebInputIsGatedWithoutHidingCurrentSide() {
        let localItem = NewsItem(title: "Local", url: "https://news.example/stale-local", source: .weibo)
        let snapshot = QuickSearchPresentationSnapshot(
            primaryRows: [QuickSearchRowEntry(result: .news(localItem), duplicates: [])]
        )
        let web = [webCandidate(url: "https://web.example/current", title: "Web")]

        let webOnly = ReaderSearchRows.compose(
            local: snapshot,
            localIsCurrent: false,
            web: web,
            webIsCurrent: true,
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(webOnly.primary.count, 1)
        guard case .web = webOnly.primary[0].payload else {
            return XCTFail("旧本机快照不应挡住当前网页")
        }

        let localOnly = ReaderSearchRows.compose(
            local: snapshot,
            localIsCurrent: true,
            web: web,
            webIsCurrent: false,
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(localOnly.primary.count, 1)
        guard case .local = localOnly.primary[0].payload else {
            return XCTFail("旧网页身份不应挡住当前本机结果")
        }

        let neither = ReaderSearchRows.compose(
            local: snapshot,
            localIsCurrent: false,
            web: web,
            webIsCurrent: false,
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertTrue(neither.primary.isEmpty)
        XCTAssertTrue(neither.visible.isEmpty)
        XCTAssertTrue(neither.navigableIDs.isEmpty)
    }

    func testSameArticleKeepsHistoryArchiveWorkspaceAndResearchActions() throws {
        let sharedURL = "https://news.example/shared?utm_source=feed"
        let item = NewsItem(title: "本机新闻", url: sharedURL, source: .weibo)
        let history = historyEntry(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
            title: "历史记录",
            url: "https://news.example/shared"
        )
        let archive = archiveEntry(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000002")!,
            pageURL: "https://news.example/shared"
        )
        let workspace = WorkspaceSearchResult.answer(
            id: "answer-1",
            query: "工作区问答",
            snippet: "片段",
            createdAt: Date(timeIntervalSince1970: 300)
        )
        let research = WorkspaceSearchResult.report(
            recordID: "report-1",
            subjectID: "subject-1",
            title: "研究报告",
            snippet: "片段",
            generatedAt: Date(timeIntervalSince1970: 400)
        )
        let entry = QuickSearchRowEntry(
            result: .news(item),
            duplicates: [.readerHistory(history), .archive(archive), .workspace(workspace)]
        )
        let web = webCandidate(url: "https://news.example/shared", title: "网页")
        let snapshot = QuickSearchPresentationSnapshot(
            primaryRows: [entry],
            researchResults: [research]
        )

        let rows = ReaderSearchRows.compose(
            local: snapshot,
            web: [web],
            expanded: true,
            researchOpen: false,
            partialOpen: false
        )

        XCTAssertEqual(rows.primary.count, 3)
        XCTAssertEqual(
            rows.primary.map(\.id),
            [rows.primary[0].id, QuickSearchResult.archive(archive).id, QuickSearchResult.workspace(workspace).id]
        )
        guard case .web(_, let local) = rows.primary[0].payload else {
            return XCTFail("合并后的文章应在网页行")
        }
        XCTAssertEqual(local?.result.id, QuickSearchResult.news(item).id)
        XCTAssertEqual(local?.duplicates.map(\.id), [QuickSearchResult.readerHistory(history).id])

        guard case .local(let archiveEntry) = rows.primary[1].payload else {
            return XCTFail("档案动作应从旧重复项中独立还原")
        }
        XCTAssertEqual(archiveEntry.result.id, QuickSearchResult.archive(archive).id)

        guard case .local(let workspaceEntry) = rows.primary[2].payload else {
            return XCTFail("工作区动作应从旧重复项中独立还原")
        }
        XCTAssertEqual(workspaceEntry.result.id, QuickSearchResult.workspace(workspace).id)

        XCTAssertEqual(rows.research.count, 1)
        XCTAssertEqual(rows.visible.map(\.id), rows.primary.map(\.id))
        XCTAssertEqual(rows.navigableIDs, rows.primary.map(\.id))

        let expandedResearch = ReaderSearchRows.compose(
            local: snapshot,
            web: [web],
            expanded: true,
            researchOpen: true,
            partialOpen: false
        )
        XCTAssertEqual(
            expandedResearch.navigableIDs,
            expandedResearch.primary.map(\.id) + expandedResearch.research.map(\.id)
        )
        guard case .research(let researchValue) = expandedResearch.research[0].payload else {
            return XCTFail("研究结果应保持研究区")
        }
        XCTAssertEqual(researchValue.id, research.id)
        XCTAssertEqual(expandedResearch.research[0].id, QuickSearchResult.workspace(research).id)
    }

    func testOldDuplicatesRestoreToOriginalLayerAndResearchLeavesPrimary() throws {
        let item = NewsItem(title: "主项", url: "https://news.example/layer-news", source: .weibo)
        let archive = archiveEntry(
            id: UUID(uuidString: "20000000-0000-0000-0000-000000000001")!,
            pageURL: "https://news.example/archive"
        )
        let research = WorkspaceSearchResult.evidence(
            id: "evidence-1",
            subjectID: "subject-1",
            title: "研究证据",
            snippet: "片段",
            url: "https://news.example/layer-news"
        )
        let partialItem = NewsItem(title: "部分命中", url: "https://news.example/partial-news", source: .weibo)
        let partialArchive = archiveEntry(
            id: UUID(uuidString: "20000000-0000-0000-0000-000000000002")!,
            pageURL: "https://news.example/partial-archive"
        )
        let partialWorkspace = WorkspaceSearchResult.answer(
            id: "answer-partial",
            query: "部分工作区",
            snippet: "片段",
            createdAt: Date(timeIntervalSince1970: 500)
        )

        let snapshot = QuickSearchPresentationSnapshot(
            primaryRows: [
                QuickSearchRowEntry(
                    result: .archive(archive),
                    duplicates: [.news(item), .workspace(research)]
                )
            ],
            partialRows: [
                QuickSearchRowEntry(
                    result: .archive(partialArchive),
                    duplicates: [.news(partialItem), .workspace(partialWorkspace)]
                )
            ]
        )
        let rows = ReaderSearchRows.compose(
            local: snapshot,
            web: [],
            expanded: true,
            researchOpen: true,
            partialOpen: true
        )

        XCTAssertEqual(rows.primary.map(\.id), [
            QuickSearchResult.archive(archive).id,
            "article:https://news.example/layer-news",
        ])
        XCTAssertEqual(rows.research.map(\.id), [QuickSearchResult.workspace(research).id])
        XCTAssertEqual(rows.partial.map(\.id), [
            QuickSearchResult.archive(partialArchive).id,
            "article:https://news.example/partial-news",
            QuickSearchResult.workspace(partialWorkspace).id,
        ])
        XCTAssertEqual(rows.visible.map(\.id), rows.primary.map(\.id) + rows.research.map(\.id) + rows.partial.map(\.id))
        XCTAssertEqual(rows.navigableIDs, rows.visible.map(\.id))
    }

    func testPartialArticleAttachesToWebAndIsNotDoubleCounted() throws {
        let partialItem = NewsItem(title: "部分命中", url: "https://news.example/partial", source: .weibo)
        let partialEntry = QuickSearchRowEntry(result: .news(partialItem), duplicates: [])
        let web = webCandidate(url: "https://news.example/partial?utm_medium=social", title: "网页")
        let snapshot = QuickSearchPresentationSnapshot(partialRows: [partialEntry])

        let collapsed = ReaderSearchRows.compose(
            local: snapshot,
            web: [web],
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(collapsed.primary.count, 1)
        XCTAssertTrue(collapsed.partial.isEmpty)
        guard case .web(_, let local) = collapsed.primary[0].payload else {
            return XCTFail("部分命中的同文章动作应附在网页行")
        }
        XCTAssertEqual(local?.result.id, partialEntry.id)

        let partialOpen = ReaderSearchRows.compose(
            local: snapshot,
            web: [web],
            expanded: false,
            researchOpen: false,
            partialOpen: true
        )
        XCTAssertEqual(partialOpen.visible.map(\.id), [collapsed.primary[0].id])
        XCTAssertEqual(partialOpen.navigableIDs, [collapsed.primary[0].id])
    }

    func testSecondaryRowsNavigateOnlyWhenExpanded() throws {
        let localItem = NewsItem(title: "主结果", url: "https://news.example/primary", source: .weibo)
        let partialItem = NewsItem(title: "部分结果", url: "https://news.example/secondary-partial", source: .weibo)
        let research = WorkspaceSearchResult.report(
            recordID: "report-secondary",
            subjectID: "subject-secondary",
            title: "研究结果",
            snippet: "片段",
            generatedAt: Date(timeIntervalSince1970: 600)
        )
        let snapshot = QuickSearchPresentationSnapshot(
            primaryRows: [QuickSearchRowEntry(result: .news(localItem), duplicates: [])],
            partialRows: [QuickSearchRowEntry(result: .news(partialItem), duplicates: [])],
            researchResults: [research]
        )

        let closed = ReaderSearchRows.compose(
            local: snapshot,
            web: [],
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        let primaryID = "article:https://news.example/primary"
        XCTAssertEqual(closed.visible.map(\.id), [primaryID])
        XCTAssertEqual(closed.navigableIDs, closed.visible.map(\.id))
        XCTAssertEqual(closed.research.count, 1)
        XCTAssertEqual(closed.partial.count, 1)

        let bothOpen = ReaderSearchRows.compose(
            local: snapshot,
            web: [],
            expanded: false,
            researchOpen: true,
            partialOpen: true
        )
        let researchID = QuickSearchResult.workspace(research).id
        let partialID = "article:https://news.example/secondary-partial"
        XCTAssertEqual(bothOpen.visible.map(\.id), [primaryID, researchID, partialID])
        XCTAssertEqual(bothOpen.navigableIDs, bothOpen.visible.map(\.id))
        XCTAssertNotNil(bothOpen.row(id: researchID))
        XCTAssertNotNil(bothOpen.row(id: partialID))
        XCTAssertNil(closed.row(id: researchID))
        XCTAssertNil(closed.row(id: partialID))
        guard case .research(let value) = try XCTUnwrap(bothOpen.row(id: researchID)).payload else {
            return XCTFail("按稳定 ID 应直接取得研究目标")
        }
        XCTAssertEqual(value.id, research.id)
        guard case .local(let entry) = try XCTUnwrap(bothOpen.row(id: partialID)).payload else {
            return XCTFail("按稳定 ID 应取得部分命中目标")
        }
        XCTAssertEqual(entry.id, partialID)
    }

    func testBusinessParametersRemainDistinctAndTrackingParamsMerge() {
        let first = NewsItem(
            title: "Same title",
            url: "https://news.example/item?id=1&utm_source=feed",
            source: .weibo
        )
        let trackedCopy = NewsItem(
            title: "Same title copy",
            url: "https://news.example/item?utm_campaign=other&id=1#part",
            source: .weibo
        )
        let distinctBusiness = NewsItem(
            title: "Same title",
            url: "https://news.example/item?id=2&utm_source=feed",
            source: .weibo
        )
        let rows = ReaderSearchRows.compose(
            local: QuickSearchPresentationSnapshot(primaryRows: [
                QuickSearchRowEntry(result: .news(first), duplicates: []),
                QuickSearchRowEntry(result: .news(trackedCopy), duplicates: []),
                QuickSearchRowEntry(result: .news(distinctBusiness), duplicates: []),
            ]),
            web: [],
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(rows.primary.count, 2)
        XCTAssertEqual(rows.primary[0].id, "article:https://news.example/item?id=1")
        XCTAssertEqual(rows.primary[1].id, "article:https://news.example/item?id=2")
        XCTAssertNotEqual(rows.primary[0].id, rows.primary[1].id)
    }

    func testWebOrderDeduplicatesCanonicalKeyAndKeepsNonNewOrReprintRows() throws {
        let first = webCandidate(
            url: "https://web.example/a?utm_source=one",
            title: "第一",
            providerRank: 1,
            isExternalNew: false,
            duplicateOf: nil
        )
        let duplicate = webCandidate(
            url: "https://web.example/a#section",
            title: "同键后到",
            providerRank: 2,
            isExternalNew: false,
            duplicateOf: first.hit.canonicalURL
        )
        let second = webCandidate(
            url: "https://web.example/b",
            title: "第二",
            providerRank: 3,
            isExternalNew: false,
            duplicateOf: "https://other.example/reprint"
        )
        let rows = ReaderSearchRows.compose(
            local: QuickSearchPresentationSnapshot(),
            web: [first, duplicate, second],
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(rows.primary.count, 2)
        guard case .web(let firstValue, _) = rows.primary[0].payload,
              case .web(let secondValue, _) = rows.primary[1].payload else {
            return XCTFail("网页行顺序错误")
        }
        XCTAssertEqual(firstValue.hit.title, "第一")
        XCTAssertEqual(secondValue.hit.title, "第二")
        XCTAssertEqual(rows.navigableIDs, rows.primary.map(\.id))
    }

    func testDisabledLinksRemainVisibleButCannotNavigate() throws {
        let allowedNews = NewsItem(title: "Allowed", url: "https://news.example/ok", source: .weibo)
        let unsafeNews = NewsItem(
            title: "Unsafe",
            url: "https://news.example/unsafe",
            source: .weibo,
            readerURL: "javascript:alert(1)"
        )
        let unsafeHistory = historyEntry(
            id: UUID(uuidString: "30000000-0000-0000-0000-000000000001")!,
            title: "HTTP history",
            url: "http://history.example/unsafe"
        )
        let archive = archiveEntry(
            id: UUID(uuidString: "30000000-0000-0000-0000-000000000002")!,
            pageURL: "https://archive.example/replay"
        )
        let workspace = WorkspaceSearchResult.answer(
            id: "answer-disabled-test",
            query: "工作区",
            snippet: "片段",
            createdAt: Date(timeIntervalSince1970: 700)
        )
        let webUnsafe = webCandidate(url: "http://web.example/unsafe", title: "HTTP web")
        let snapshot = QuickSearchPresentationSnapshot(primaryRows: [
            QuickSearchRowEntry(
                result: .news(allowedNews),
                duplicates: [.readerHistory(unsafeHistory), .archive(archive), .workspace(workspace)]
            ),
            QuickSearchRowEntry(result: .news(unsafeNews), duplicates: []),
        ])
        let rows = ReaderSearchRows.compose(
            local: snapshot,
            web: [webUnsafe],
            expanded: true,
            researchOpen: false,
            partialOpen: false
        )

        XCTAssertEqual(rows.primary.count, 6)
        XCTAssertEqual(rows.visible.count, 6)
        let navigable = rows.navigableIDs
        XCTAssertEqual(navigable, [
            "article:https://news.example/ok",
            QuickSearchResult.archive(archive).id,
            QuickSearchResult.workspace(workspace).id,
        ])
        XCTAssertEqual(navigable.count, 3)
        XCTAssertTrue(rows.visible.contains { $0.id == QuickSearchResult.news(unsafeNews).id })
        XCTAssertTrue(rows.visible.contains { $0.id == QuickSearchResult.readerHistory(unsafeHistory).id })
        XCTAssertTrue(rows.visible.contains { $0.id.hasPrefix("web:http://web.example/unsafe") })
        XCTAssertNil(rows.row(id: QuickSearchResult.news(unsafeNews).id))
        XCTAssertNil(rows.row(id: QuickSearchResult.readerHistory(unsafeHistory).id))
        XCTAssertNotNil(rows.visibleRow(id: QuickSearchResult.news(unsafeNews).id))
        XCTAssertNotNil(rows.row(id: "article:https://news.example/ok"))
        XCTAssertNotNil(rows.row(id: QuickSearchResult.archive(archive).id))
        XCTAssertNotNil(rows.row(id: QuickSearchResult.workspace(workspace).id))
    }

    func testEmptyWebURLsAreNotMergedTogether() {
        let first = webCandidate(url: "", title: "Empty 1", providerRank: 1)
        let second = webCandidate(url: "", title: "Empty 2", providerRank: 2)
        let rows = ReaderSearchRows.compose(
            local: QuickSearchPresentationSnapshot(),
            web: [first, second],
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(rows.primary.count, 2)
        XCTAssertNotEqual(rows.primary[0].id, rows.primary[1].id)
        XCTAssertTrue(rows.navigableIDs.isEmpty)
        XCTAssertNil(rows.row(id: rows.primary[0].id))
    }

    func testExpansionKeepsAnchorAndSelectionBeyondFifthRow() {
        let entries = (0..<6).map { index in
            let item = NewsItem(
                title: "Local \(index)",
                url: "https://news.example/expand-\(index)",
                source: .weibo
            )
            return QuickSearchRowEntry(result: .news(item), duplicates: [])
        }
        let snapshot = QuickSearchPresentationSnapshot(primaryRows: entries)
        let collapsed = ReaderSearchRows.compose(
            local: snapshot,
            web: [],
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        let sixthID = collapsed.primary[5].id
        let fifthID = collapsed.primary[4].id
        XCTAssertTrue(collapsed.requiresPrimaryExpansion(toKeep: [sixthID], expanded: false))
        XCTAssertTrue(collapsed.requiresPrimaryExpansion(toKeep: [sixthID, fifthID], expanded: false))
        XCTAssertFalse(collapsed.requiresPrimaryExpansion(toKeep: [fifthID], expanded: false))
        XCTAssertFalse(collapsed.requiresPrimaryExpansion(toKeep: [sixthID], expanded: true))

        let expanded = ReaderSearchRows.compose(
            local: snapshot,
            web: [],
            expanded: true,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertTrue(expanded.visible.map(\.id).contains(sixthID))
        XCTAssertTrue(expanded.navigableIDs.contains(sixthID))
        XCTAssertNotNil(expanded.row(id: sixthID))
    }

    func testSelectionTargetFollowsVisibleNavigableOrder() {
        let entries = (0..<6).map { index in
            let item = NewsItem(
                title: "Local \(index)",
                url: "https://news.example/select-\(index)",
                source: .weibo
            )
            return QuickSearchRowEntry(result: .news(item), duplicates: [])
        }
        let rows = ReaderSearchRows.compose(
            local: QuickSearchPresentationSnapshot(primaryRows: entries),
            web: [],
            expanded: false,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertEqual(rows.selectionTarget(from: nil, delta: 1), rows.navigableIDs[0])
        XCTAssertEqual(rows.selectionTarget(from: nil, delta: -1), rows.navigableIDs[4])
        XCTAssertEqual(rows.selectionTarget(from: rows.navigableIDs[1], delta: 1), rows.navigableIDs[2])
        XCTAssertEqual(rows.selectionTarget(from: rows.navigableIDs[4], delta: 1), rows.navigableIDs[4])
        XCTAssertEqual(rows.selectionTarget(from: rows.navigableIDs[0], delta: -1), rows.navigableIDs[0])

        XCTAssertTrue(rows.shouldExpandPrimaryForMove(from: rows.navigableIDs[4], delta: 1))
        XCTAssertFalse(rows.shouldExpandPrimaryForMove(from: rows.navigableIDs[3], delta: 1))
        XCTAssertFalse(rows.shouldExpandPrimaryForMove(from: rows.navigableIDs[4], delta: -1))

        let expanded = ReaderSearchRows.compose(
            local: QuickSearchPresentationSnapshot(primaryRows: entries),
            web: [],
            expanded: true,
            researchOpen: false,
            partialOpen: false
        )
        XCTAssertFalse(expanded.shouldExpandPrimaryForMove(from: expanded.navigableIDs[4], delta: 1))
        XCTAssertEqual(expanded.selectionTarget(from: expanded.navigableIDs[4], delta: 1), expanded.navigableIDs[5])
    }
}

// MARK: - Fixtures

private func webCandidate(
    url: String,
    title: String,
    providerRank: Int = 1,
    isExternalNew: Bool = false,
    duplicateOf: String? = nil
) -> QuickSearchWebCandidate {
    let hit = SearchHit(
        url: url,
        title: title,
        snippet: "",
        provider: .tavily,
        providerRank: providerRank
    )
    return QuickSearchWebCandidate(
        hit: hit,
        relevance: 1,
        isOnTopic: true,
        tier: .primary,
        isExternalNew: isExternalNew,
        duplicateOf: duplicateOf
    )
}

private func historyEntry(id: UUID, title: String, url: String) -> ReaderHistoryEntry {
    ReaderHistoryEntry(
        id: id,
        url: url,
        canonicalURL: ContentIdentity.canonicalURL(url),
        title: title,
        host: URL(string: url)?.host ?? "",
        firstOpenedAt: Date(timeIntervalSince1970: 100),
        lastOpenedAt: Date(timeIntervalSince1970: 200),
        visitCount: 1
    )
}

private func archiveEntry(id: UUID, pageURL: String) -> AISearchArchiveEntry {
    AISearchArchiveEntry(
        id: id,
        createdAt: Date(timeIntervalSince1970: 250),
        query: "归档问题",
        scope: .web,
        origin: .readerSearch,
        pageTitle: "归档页面",
        pageURL: pageURL,
        providerName: "Test provider",
        answer: AnswerDocument(
            kind: .term,
            oneLine: "归档回答",
            blocks: [],
            sources: [],
            mode: .web,
            model: "test-model",
            thinking: .medium,
            generatedAt: Date(timeIntervalSince1970: 250),
            question: nil
        )
    )
}
