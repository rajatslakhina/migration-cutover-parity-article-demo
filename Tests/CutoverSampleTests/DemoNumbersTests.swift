import Testing
import CutoverKit
@testable import CutoverSample

/// Pins every number the README, the article and the demo screens quote.
@Suite("Demo numbers")
struct DemoNumbersTests {
    @Test func shadowWindowHas60OfEachKind() {
        var counts: [String: Int] = [:]
        for item in SampleTraffic.shadowWindow() { counts[item.request.kind, default: 0] += 1 }
        #expect(counts == ["feed": 60, "feed.paged": 60, "search": 60, "search.emoji": 60])
        #expect(!SampleTraffic.shadowWindow().contains { $0.request.query?.contains("/") == true })
    }

    @Test func rampWindowAddsFourSlashQueriesLate() {
        let slash = SampleTraffic.rampWindow().enumerated()
            .filter { $0.element.request.query?.contains("/") == true }.map(\.offset)
        #expect(slash == [178, 198, 218, 238])
        #expect(SampleTraffic.rampWindow().allSatisfy { FeedRequest.allKinds.contains($0.request.kind) })
    }

    @Test func parityRowsMatchTheArticle() async throws {
        let rows = try await Scenarios.parityRows()
        #expect(rows.map(\.window.total) == [240, 240, 240, 240])
        #expect(rows.map(\.window.matched) == [0, 160, 220, 0])

        let groups = rows.map { $0.window.groupsByCount.map { "\($0.group.count)× \($0.fingerprint)" } }
        #expect(groups[0] == ["240× resolveSettings · piece 1 · byte 9 · Δ+0"])
        #expect(groups[1] == ["60× buildRequest · piece 2 · byte 17 · Δ-3", "20× decode · piece 1 · byte 5 · Δ-6"])
        #expect(groups[2] == ["20× decode · piece 1 · byte 5 · Δ-6"])
        #expect(groups[3] == ["240× buildRequest · piece 1 · byte 47 · Δ+22"])

        #expect(rows[1].window.groupsByCount.first?.group.kinds == ["search.emoji"])
        #expect(rows[1].window.groupsByCount.last?.group.kinds == ["feed.paged"])
        for row in rows {
            guard case .hold = row.decision else { Issue.record("build \(row.build.rawValue) should hold"); continue }
        }
    }

    @Test func cutoverStoryEndsWithTheRollback() async throws {
        let story = try await Scenarios.cutoverStory()
        #expect(story.events.map(\.kind) == [.newFingerprint, .held, .accepted, .advanced, .newFingerprint, .rolledBack, .newFingerprint])
        #expect(story.acceptedFingerprints.map(\.description) == ["buildRequest · piece 1 · byte 47 · Δ+22"])
        #expect(story.events[2].detail.hasPrefix("buildRequest · piece 1 · byte 47 · Δ+22 for feed, feed.paged, search, search.emoji by iOS lead: "))
        #expect(story.events[3].detail == "0% → 1%")
        #expect(story.events[0].detail == "buildRequest · piece 1 · byte 47 · Δ+22")
        #expect(story.events[4].detail == "buildRequest · piece 2 · byte 8 · Δ+1")
        #expect(story.events[5].detail == "1% → 0%: unaccepted buildRequest · piece 2 · byte 8 · Δ+1")
        #expect(story.events[6].detail == story.events[4].detail)      // the same slash fingerprint, new window
        #expect(story.finalPercent == 0)
        #expect(story.rampServedByPath == ["candidate": 1, "legacy": 239])
    }

    @Test func unnormalizedTheHeaderLandsAtByte69ForFeedAnd71ForSearch() throws {
        func offset(_ request: FeedRequest) throws -> Int {
            let legacy = try #require(LegacyFeedPath().buildInput(for: request).wire)
            let candidate = try #require(CandidateFeedPath(CandidateBuild.four.changes).buildInput(for: request).wire)
            let record = try #require(ParityComparator.firstUnacceptedDifference(
                legacy: [Checkpoint("wire", bytes: [legacy])], candidate: [Checkpoint("wire", bytes: [candidate])]))
            return record.firstDifferingByte
        }
        #expect(try offset(FeedRequest()) == 69)
        #expect(try offset(FeedRequest(query: "flat white")) == 71)
    }

    @Test func theWireNormalizerStripsOnlyTheExactDeliberateLine() {
        let withHeader = Array("POST /v2/feed?page=1\nAccept: application/json\nX-Client: ios-async/2\n\n{}".utf8)
        let without = Array("POST /v2/feed?page=1\nAccept: application/json\n\n{}".utf8)
        #expect(Scenarios.stripDeliberateHeader(withHeader) == without)
        let other = Array("POST /v2/feed?page=1\nX-Client: ios-async/3\n\n{}".utf8)
        #expect(Scenarios.stripDeliberateHeader(other) == other)     // a different header is still compared
        let longer = Array("POST /v2/feed?page=1\nX-Client: ios-async/20\n\n{}".utf8)
        #expect(Scenarios.stripDeliberateHeader(longer) == longer)   // a longer value isn't a match
        // A header glued into another line must not be stripped into something that matches legacy.
        let legacy = Array("POST /v2/feed?page=1\nAccept-Language: en-US\n\n{}".utf8)
        let sneaky = Array("POST /v2/feed?page=1\nAccept-Language: en\nX-Client: ios-async/2-US\n\n{}".utf8)
        #expect(Scenarios.stripDeliberateHeader(sneaky) != legacy)
        #expect(Scenarios.stripDeliberateHeader([]) == [])
    }

    @Test func aBodyChangeAfterTheDeliberateHeaderIsStillCaughtOnTheWire() {
        // Same reported checkpoints, same header, but a different body on the wire.
        let legacy = Array("POST /v2/feed?page=1\nA\n\n{\"page\":1}".utf8)
        let candidate = Array("POST /v2/feed?page=1\nA\nX-Client: ios-async/2\n\n{\"page\":2}".utf8)
        let record = ParityComparator.firstUnacceptedDifference(
            legacy: [Checkpoint("wire", bytes: [Scenarios.stripDeliberateHeader(legacy)])],
            candidate: [Checkpoint("wire", bytes: [Scenarios.stripDeliberateHeader(candidate)])])
        #expect(record?.step == "wire")
        #expect(record?.fingerprint.lengthDelta == 0)
    }

    @Test func theSaltCanBeReadSynchronouslyFromAnotherModule() throws {
        let controller = try Scenarios.controller(CandidateBuild.four.changes)
        let salt = controller.bucketSalt            // nonisolated: no await needed
        #expect(salt == "")
        #expect(CutoverBucket.bucket(for: "user-166", salt: salt) == 0)
    }

    @Test func atOnePercentTheCandidateServesUsers166And214() {
        let candidateUsers = SampleTraffic.shadowWindow().map(\.userID)
            .filter { CutoverBucket.bucket(for: $0) < 1 }
        #expect(candidateUsers == ["user-166", "user-214"])
    }
}

@Suite("Feed paths")
struct FeedPathTests {
    @Test func legacyEscapesNonASCIIAsUTF16Units() {
        #expect(FeedJSON.escape("☕", nonASCII: true, slash: false) == "\\u2615")
        #expect(FeedJSON.escape("😀", nonASCII: true, slash: false) == "\\ud83d\\ude00")
        #expect(FeedJSON.escape("a\"b\\c\n\u{1}", nonASCII: true, slash: false) == "a\\\"b\\\\c\\n\\u0001")
        #expect(FeedJSON.escape("AC/DC", nonASCII: true, slash: false) == "AC/DC")
    }

    @Test func candidateBugsAreWhatTheirNamesSay() {
        #expect(FeedJSON.escape("☕", nonASCII: false, slash: true) == "☕")
        #expect(FeedJSON.escape("AC/DC", nonASCII: true, slash: true) == "AC\\/DC")
    }

    @Test func bothPathsRejectAnOutOfRangePageSize() {
        let request = FeedRequest(pageSize: 500)
        let legacy = LegacyFeedPath().buildInput(for: request)
        let candidate = CandidateFeedPath(CandidateBuild.four.changes).buildInput(for: request)
        #expect(legacy.wire == nil && candidate.wire == nil)
        #expect(ParityComparator.firstUnacceptedDifference(legacy: legacy.checkpoints, candidate: candidate.checkpoints) == nil)
    }

    @Test func fakeBackendIsDeterministic() {
        func reply(_ body: String) -> String {
            String(decoding: FakeFeedBackend.respond(FeedWire.encode(target: "/v2/x", headers: "Accept: application/json", body: body)), as: UTF8.self)
        }
        #expect(reply("{\"q\":\"x\",\"page\":1,\"size\":20}") == "items=5;next=s2")
        #expect(reply("{\"page\":4,\"size\":20}") == "items=2;next=null")
        #expect(reply("{\"page\":2,\"size\":20}") == "items=20;next=more")
        #expect(String(decoding: FakeFeedBackend.respond(Array("no blank line".utf8)), as: UTF8.self) == "items=20;next=more")
    }

    @Test func theWireCarriesTheDeliberateHeader() {
        let request = FeedRequest(query: "flat white")
        let legacy = String(decoding: LegacyFeedPath().buildInput(for: request).wire ?? [], as: UTF8.self)
        let candidate = String(decoding: CandidateFeedPath(CandidateBuild.four.changes).buildInput(for: request).wire ?? [], as: UTF8.self)
        #expect(legacy == "POST /v2/search?page=1\nAccept: application/json\nAccept-Language: en-US\n\n{\"q\":\"flat white\",\"page\":1,\"size\":20}")
        #expect(candidate.contains("\nX-Client: ios-async/2\n\n"))
    }

    @Test func theServingPathsDecodedPageReachesTheCaller() async throws {
        let controller = try Scenarios.controller(CandidateBuild.three.changes)
        let paged = try await controller.handle(FeedRequest(page: 4), userID: "user-1")
        #expect(paged.path == .legacy)
        #expect(paged.value == FeedPage(items: 2, next: nil))
        #expect(paged.difference?.step == "decode")   // build 3 still reads the null cursor as ""
    }

    @Test func replyParserToleratesJunk() {
        let reply = FeedReply(Array("garbage;items=x;next;=;next=null".utf8))
        #expect(reply.items == 0)
        #expect(reply.next == nil)
    }
}
