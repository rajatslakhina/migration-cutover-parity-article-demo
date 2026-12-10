import CutoverKit

/// A stand-in backend. It ignores the target and headers and answers from the JSON body, so the same bytes always
/// get the same reply. Search: 5 items with a next cursor. Feed page 4: the last page, so
/// `next=null`. Any other feed page: 20 items with a next cursor.
public enum FakeFeedBackend {
    public static func respond(_ wire: [UInt8]) -> [UInt8] {
        let body = FeedWire.body(of: wire)
        if body.hasPrefix("{\"q\":") { return Array("items=5;next=s2".utf8) }
        if body.contains("\"page\":4,") { return Array("items=2;next=null".utf8) }
        return Array("items=20;next=more".utf8)
    }
}

/// Deterministic traffic for the demo and the tests.
public enum SampleTraffic {
    public typealias Item = (userID: String, request: FeedRequest)

    /// 240 requests, 60 of each kind. Kind cycles feed, feed.paged, search, search.emoji;
    /// paged requests cycle pages 2, 3, 4, and page 4 is the last page (`next=null`).
    public static func shadowWindow(count: Int = 240) -> [Item] {
        (0..<count).map { index in (userID: "user-\(index)", request: request(at: index, ramp: false)) }
    }

    /// The same traffic, except that late in the window a query with a slash starts
    /// trending ("AC/DC live" at requests 178, 198, 218 and 238). It is still kind
    /// `search`, a kind the shadow window covered 60 times without ever containing a `/`.
    public static func rampWindow(count: Int = 240) -> [Item] {
        (0..<count).map { index in (userID: "user-\(index)", request: request(at: index, ramp: true)) }
    }

    static func request(at index: Int, ramp: Bool) -> FeedRequest {
        switch index % 4 {
        case 0: return FeedRequest()
        case 1: return FeedRequest(page: 2 + index % 3)
        case 2:
            let trending = ramp && index >= 176 && index % 20 == 18
            return FeedRequest(query: trending ? "AC/DC live" : "flat white")
        default: return FeedRequest(query: "flat white ☕")
        }
    }
}

public enum Scenarios {
    public typealias Controller = CutoverController<LegacyFeedPath, CandidateFeedPath>

    public static func policy() throws -> CutoverPolicy {
        try CutoverPolicy(stages: [0, 1, 10, 50, 100], minComparisonsPerKind: 50, requiredKinds: FeedRequest.allKinds)
    }

    /// Counts committed effects by path, so the demo and tests can show who served.
    public actor CommitLog {
        public private(set) var byPath: [String: Int] = [:]
        public init() {}
        public func add(_ path: String) { byPath[path, default: 0] += 1 }
        public func reset() { byPath = [:] }
    }

    public static func controller(_ build: CandidateFeedPath.Changes, log: CommitLog = CommitLog()) throws -> Controller {
        Controller(
            legacy: LegacyFeedPath(),
            candidate: CandidateFeedPath(build),
            policy: try policy(),
            kind: { $0.kind },
            transport: { FakeFeedBackend.respond($0) },
            commit: { path, _ in await log.add(path.rawValue) },
            normalizeWire: stripDeliberateHeader
        )
    }

    public struct ParityRow: Sendable {
        public let build: CandidateBuild
        public let window: FingerprintLedger
        public let decision: GateDecision
    }

    /// Replays the shadow window against each candidate build, in shadow mode, and asks
    /// the gate what it would do. Nothing is accepted here.
    public static func parityRows() async throws -> [ParityRow] {
        var rows: [ParityRow] = []
        for build in CandidateBuild.allCases {
            let controller = try controller(build.changes)
            for item in SampleTraffic.shadowWindow() {
                _ = try await controller.handle(item.request, userID: item.userID)
            }
            let window = await controller.window
            let decision = CutoverGate.evaluate(policy: try policy(), stageIndex: 0, window: window)
            rows.append(ParityRow(build: build, window: window, decision: decision))
        }
        return rows
    }

    public struct CutoverStory: Sendable {
        public let events: [Controller.Event]
        public let finalPercent: Int
        /// Requests served per path during the ramp window only.
        public let rampServedByPath: [String: Int]
        /// Every fingerprint the lead accepted, in order.
        public let acceptedFingerprints: [Fingerprint]
    }

    public static let acceptanceReason = "Deliberate: the new client sends X-Client so the backend can tell the two paths apart."
    public static let approver = "iOS lead"

    /// The deliberate X-Client header, exactly as build 4 sends it.
    public static let deliberateHeaderLine = Array("\nX-Client: ios-async/2".utf8)

    /// Removes that one header line from the wire before comparison. The lead accepts the
    /// header once, at the reported headers checkpoint (with a reason and an approver);
    /// stripping the exact line from the wire keeps the rest of the bytes compared in
    /// full. (Accepting a wire fingerprint instead would cover any later same-length
    /// change in the wire too.)
    @Sendable public static func stripDeliberateHeader(_ wire: [UInt8]) -> [UInt8] {
        // Match the whole line: the header text followed by a newline, so a longer value
        // ("ios-async/20") or a header glued into another line isn't stripped.
        let line = deliberateHeaderLine
        let lineWithEnd = line + [UInt8(ascii: "\n")]
        guard wire.count >= lineWithEnd.count else { return wire }
        for start in 0...(wire.count - lineWithEnd.count)
        where wire[start..<(start + lineWithEnd.count)].elementsEqual(lineWithEnd) {
            return Array(wire[..<start]) + Array(wire[(start + line.count)...])
        }
        return wire
    }

    /// The lead's judgement, written down: the only deliberate change in build 4 is the
    /// 22-byte X-Client header in the reported headers piece.
    static func isTheDeliberateHeader(_ fingerprint: Fingerprint) -> Bool {
        fingerprint == Fingerprint(step: "buildRequest", piece: 1, firstDifferingByte: 47, lengthDelta: 22, structural: false)
    }

    /// Build 4 end to end: shadow, a held gate, the lead accepting the deliberate header,
    /// a clean window, the advance to 1%, then the ramp window, where the first
    /// "AC/DC live" request trips the rollback.
    public static func cutoverStory() async throws -> CutoverStory {
        let controller = try controller(CandidateBuild.four.changes)
        var accepted: [Fingerprint] = []

        for _ in 0..<3 {
            for item in SampleTraffic.shadowWindow() { _ = try await controller.handle(item.request, userID: item.userID) }
            if case .advance = await controller.advanceIfAllowed() { break }
            for (fingerprint, group) in await controller.window.groupsByCount where isTheDeliberateHeader(fingerprint) {
                try await controller.accept(fingerprint, kinds: group.kinds, reason: acceptanceReason, approver: approver)
                accepted.append(fingerprint)
            }
        }

        var served: [String: Int] = [:]
        for item in SampleTraffic.rampWindow() {
            let result = try await controller.handle(item.request, userID: item.userID)
            served[result.path.rawValue, default: 0] += 1
        }

        return CutoverStory(
            events: await controller.events,
            finalPercent: await controller.stagePercent,
            rampServedByPath: served,
            acceptedFingerprints: accepted
        )
    }
}
