/// Runs every request through both paths, serves one, compares the two, and moves
/// traffic only when the evidence allows it.
///
/// What this type enforces, each with a test:
/// - At most one network call per `handle` (none if the serving path rejects), with the
///   serving path's bytes. The response is
///   replayed to both paths, so a nondeterministic backend can't become noise.
/// - Only the serving path's effects are committed, at most once per `handle` call. The
///   other path's effects are compared (as a final `effects` checkpoint), never committed.
///   If the transport throws `CancellationError`, it's rethrown and nothing is compared,
///   recorded or committed. For any other error, nothing is committed; an input-side difference already
///   known is still recorded (and can roll back), and ``TransportFailure`` carries the
///   kind, the serving path and that difference to the caller, so a server-side gate can
///   count it as a mismatch (a `nil` difference is not a comparison).
/// - ``setCandidateEnabled(_:reason:)`` turns the candidate off for every request routed
///   afterwards (legacy serves; nothing is built, decoded, compared or recorded) and drops
///   the stage to 0%.
/// - ``advanceIfAllowed()`` moves one stage at a time, only when ``CutoverGate`` allows.
///   ``setStage(percent:reason:)`` bypasses the local gate for a server-driven stage.
/// - The bytes each path would send are compared too (after an optional
///   `normalizeWire`), so reported checkpoints can't hide a different request.
/// - Any unaccepted difference on a compared request while the stage is above 0%
///   (whichever path served it) rolls back to shadow
///   mode as soon as that comparison finishes, before that request's effects are
///   committed. The request that tripped it is still served, and its effects still
///   committed, by whichever path it was routed to;
///   requests in flight finish on their path; every request routed afterwards goes to
///   legacy. A request in flight from the *same* build can still trigger the rollback
///   (even one routed before an advance); one from an earlier build can't.
/// - A request that was in flight across an advance, rollback, acceptance, deploy,
///   `setStage`, `restore` or a change to `setCandidateEnabled` is
///   not counted in the new evidence window, and always runs against the candidate build
///   it started with.
/// - An acceptance names a fingerprint *and* the request kinds it covers, and needs a
///   non-empty reason and approver.
///
/// Notes:
/// - At every stage, including 0%, the candidate runs in this process on every request
///   (that is what shadow mode is). A crash in it affects every user, and a hang blocks
///   this actor and every request through it, legacy included; the stage only changes
///   routing. Test the candidate before shadowing, and keep a remote flag
///   wired to ``setCandidateEnabled(_:reason:)``. Store its last value on the device and
///   pass it as `candidateEnabled:` at launch, so a crashing candidate stays off before
///   remote config arrives.
/// - All path work (`buildInput`, `handleOutput`) runs on this actor, so requests are
///   encoded and decoded one at a time. Profile before putting it on a hot path.
/// - State is in memory, in one process. In an app, each install runs its own controller;
///   a server can aggregate `Served.kind` and `Served.difference` (and, for a failed call,
///   `TransportFailure.kind` and `.difference`) across installs, keyed
///   by app build (each app version ships a different candidate, so evidence from one
///   says nothing about another), and push each build's stage back with
///   ``setStage(percent:reason:)``. Persist acceptances yourself and bring them back with
///   ``restore(_:)``.
/// - Acceptances survive ``deploy(_:label:)``: re-review them when you deploy.
/// - Both paths decode the reply to the serving path's request, so an accepted or
///   normalized request difference that changes the backend's reply is never compared.
public actor CutoverController<Legacy: MigrationPath, Candidate: MigrationPath>
where Legacy.Request == Candidate.Request, Legacy.Response == Candidate.Response {
    public typealias Request = Legacy.Request
    public typealias Response = Legacy.Response

    public enum ServingPath: String, Sendable, Hashable { case legacy, candidate }

    public struct Acceptance: Sendable, Hashable, Codable {
        public let fingerprint: Fingerprint
        public let kinds: Set<String>
        public let reason: String
        /// A label you supply. Persist and authenticate acceptances in your own system.
        public let approver: String

        public init(fingerprint: Fingerprint, kinds: Set<String>, reason: String, approver: String) {
            self.fingerprint = fingerprint
            self.kinds = kinds
            self.reason = reason
            self.approver = approver
        }

        var isComplete: Bool {
            !reason.trimmingWhitespace.isEmpty && !approver.trimmingWhitespace.isEmpty && !kinds.isEmpty
        }
    }

    public enum AcceptanceError: Error, Equatable { case reasonApproverAndKindsRequired }
    public enum StageError: Error, Equatable { case notAStageInThePolicy(Int), candidateDisabled }

    public struct Event: Sendable, Hashable, CustomStringConvertible {
        public enum Kind: String, Sendable, Hashable {
            case newFingerprint, accepted, restored, advanced, held, rolledBack, deployed, stageSet,
                 candidateDisabled, candidateEnabled
        }
        public let kind: Kind
        public let detail: String
        public var description: String { "\(kind.rawValue): \(detail)" }
        public init(kind: Kind, detail: String) { self.kind = kind; self.detail = detail }
    }

    public struct Served: Sendable {
        public let path: ServingPath
        /// The request kind. If a server aggregates evidence, send `kind` and `difference`
        /// for every result where `compared` is true (`difference == nil` is then a match).
        public let kind: String
        /// `false` when the candidate was disabled and only legacy ran: not evidence.
        public let compared: Bool
        /// The serving path's decoded result. `nil` when it rejected the request (no
        /// network call was made) or decoded nothing.
        public let value: Response?
        public let difference: DiffRecord?

        public init(path: ServingPath, kind: String, compared: Bool, value: Response?, difference: DiffRecord?) {
            self.path = path
            self.kind = kind
            self.compared = compared
            self.value = value
            self.difference = difference
        }
    }

    private let legacy: Legacy
    private var candidate: Candidate
    public let policy: CutoverPolicy
    private let kindOf: @Sendable (Request) -> String
    private let transport: @Sendable ([UInt8]) async throws -> [UInt8]
    private let commit: @Sendable (ServingPath, String) async -> Void
    private let normalizeWire: @Sendable ([UInt8]) -> [UInt8]
    /// Per-migration salt for ``CutoverBucket``, so each migration starts with a different 1%.
    nonisolated public let bucketSalt: String

    public private(set) var stageIndex = 0
    /// When `false`, `handle` runs only the legacy path: the candidate is not built,
    /// decoded or compared. For a candidate that crashes or hangs, the switch that works is
    /// the stored value passed as `candidateEnabled:` at the next launch: a hang blocks this
    /// actor (and every request through it, legacy included), and a crash ends the process,
    /// so a call to ``setCandidateEnabled(_:reason:)`` can't take effect there.
    public private(set) var candidateEnabled = true
    public private(set) var window = FingerprintLedger()
    public private(set) var acceptances: [Acceptance] = []
    public private(set) var events: [Event] = []
    /// Bumped whenever the evidence window restarts.
    private var generation = 0
    /// Bumped on every deploy.
    private var build = 0

    public var stagePercent: Int { policy.stages.indices.contains(stageIndex) ? policy.stages[stageIndex] : 0 }

    public init(
        legacy: Legacy,
        candidate: Candidate,
        policy: CutoverPolicy,
        kind: @escaping @Sendable (Request) -> String,
        transport: @escaping @Sendable ([UInt8]) async throws -> [UInt8],
        commit: @escaping @Sendable (ServingPath, String) async -> Void,
        normalizeWire: @escaping @Sendable ([UInt8]) -> [UInt8] = { $0 },
        bucketSalt: String = "",
        candidateEnabled: Bool = true
    ) {
        self.legacy = legacy
        self.candidate = candidate
        self.policy = policy
        self.kindOf = kind
        self.transport = transport
        self.commit = commit
        self.normalizeWire = normalizeWire
        self.bucketSalt = bucketSalt
        self.candidateEnabled = candidateEnabled
    }

    public func handle(_ request: Request, userID: String) async throws -> Served {
        guard candidateEnabled else { return try await serveLegacyOnly(request) }
        // Everything this request depends on is captured before the first suspension.
        let candidate = self.candidate
        let startGeneration = generation, startBuild = build
        let kind = kindOf(request)
        let path: ServingPath = CutoverBucket.bucket(for: userID, salt: bucketSalt) < stagePercent ? .candidate : .legacy
        let oldInput = legacy.buildInput(for: request)
        let newInput = candidate.buildInput(for: request)

        var oldOutput: OutputStage<Response>?
        var newOutput: OutputStage<Response>?
        if let wire = path == .legacy ? oldInput.wire : newInput.wire {
            let response: [UInt8]
            do {
                response = try await transport(wire)          // the only network call
            } catch {
                // A cancelled call isn't compared, recorded or able to roll back.
                if error is CancellationError { throw error }
                // No response to replay, but the input side is known. If it already
                // differs (say the backend rejected the new path's malformed request),
                // record it and roll back as usual, then rethrow. If the input matches,
                // nothing is recorded: one call can't tell whose failure it was.
                let inputDifference = ParityComparator.firstUnacceptedDifference(
                    legacy: trail(oldInput, nil), candidate: trail(newInput, nil),
                    accepted: acceptedFingerprints(for: kind))
                if let inputDifference {
                    conclude(inputDifference, kind: kind, generation: startGeneration, build: startBuild)
                }
                throw TransportFailure(underlying: error, kind: kind, difference: inputDifference,
                                       servedByCandidate: path == .candidate)
            }
            if oldInput.wire != nil { oldOutput = legacy.handleOutput(response, for: request) }
            if newInput.wire != nil { newOutput = candidate.handleOutput(response, for: request) }
        }

        // Acceptances are read after the await, so a decision made meanwhile applies.
        let difference = ParityComparator.firstUnacceptedDifference(
            legacy: trail(oldInput, oldOutput),
            candidate: trail(newInput, newOutput),
            accepted: acceptedFingerprints(for: kind)
        )
        conclude(difference, kind: kind, generation: startGeneration, build: startBuild)

        let served = path == .legacy ? oldOutput : newOutput
        for effect in served?.effects ?? [] {
            await commit(path, effect)
        }
        return Served(path: path, kind: kind, compared: true, value: served?.value, difference: difference)
    }

    /// Asks the gate and moves one stage if it allows. A hold is logged with its reasons.
    @discardableResult
    public func advanceIfAllowed() -> GateDecision {
        let decision = CutoverGate.evaluate(policy: policy, stageIndex: stageIndex, window: window)
        switch decision {
        case let .advance(from, to):
            stageIndex += 1
            restartWindow()
            events.append(Event(kind: .advanced, detail: "\(from)% → \(to)%"))
        case let .hold(reasons):
            events.append(Event(kind: .held, detail: reasons.map(\.description).joined(separator: "; ")))
        }
        return decision
    }

    /// Turns the candidate off (or back on) without a new build, for example from remote
    /// config when the new path misbehaves. (It can't help inside a process whose candidate
    /// is hung or has crashed; persist the value and pass it as `candidateEnabled:` at launch.) While it's off, `handle` runs only the
    /// legacy path: the candidate isn't built, decoded or compared. Turning it off also
    /// drops the stage to 0% and restarts the window, and ``setStage(percent:reason:)``
    /// throws while it's off, so turning it back on always starts again in shadow mode
    /// with fresh evidence. A request in flight when you turn it off (or on) finishes on its
    /// path, including the candidate's decode (and, if it was routed to the candidate, is
    /// served by it), but isn't counted and can never trigger a rollback, even if the candidate is turned
    /// back on and the stage raised before it finishes.
    public func setCandidateEnabled(_ enabled: Bool, reason: String) {
        guard enabled != candidateEnabled else { return }
        candidateEnabled = enabled
        stageIndex = 0          // off: serve nobody; back on: start again in shadow mode
        build += 1              // requests in flight across the toggle can't roll back later
        restartWindow()
        events.append(Event(kind: enabled ? .candidateEnabled : .candidateDisabled, detail: reason))
    }

    private func serveLegacyOnly(_ request: Request) async throws -> Served {
        let kind = kindOf(request)
        let input = legacy.buildInput(for: request)
        var output: OutputStage<Response>?
        if let wire = input.wire {
            do {
                output = legacy.handleOutput(try await transport(wire), for: request)
            } catch {
                if error is CancellationError { throw error }
                throw TransportFailure(underlying: error, kind: kind, difference: nil, servedByCandidate: false)
            }
        }
        for effect in output?.effects ?? [] { await commit(.legacy, effect) }
        return Served(path: .legacy, kind: kind, compared: false, value: output?.value, difference: nil)
    }

    /// Sets the stage from outside the local gate, for example from remote config driven
    /// by a server that aggregates evidence across installs. The percent must be one of
    /// the policy's stages. Routing, comparison and automatic rollback work as usual.
    /// Throws while the candidate is disabled: turn it back on first (which starts at 0%).
    public func setStage(percent: Int, reason: String) throws {
        guard candidateEnabled else { throw StageError.candidateDisabled }
        guard let index = policy.stages.firstIndex(of: percent) else { throw StageError.notAStageInThePolicy(percent) }
        let from = stagePercent
        stageIndex = index
        restartWindow()
        events.append(Event(kind: .stageSet, detail: "\(from)% → \(percent)%: \(reason)"))
    }

    /// Restores acceptances persisted earlier (for example at launch, before traffic),
    /// without logging them as new decisions. Each needs a reason, an approver and kinds.
    public func restore(_ restored: [Acceptance]) throws {
        guard restored.allSatisfy(\.isComplete) else { throw AcceptanceError.reasonApproverAndKindsRequired }
        acceptances.append(contentsOf: restored)
        restartWindow()
        events.append(Event(kind: .restored, detail: "\(restored.count) acceptance(s)"))
    }

    /// Returns the events logged so far and clears them. `events` grows with every hold
    /// and new fingerprint; drain it into your own log in a long-running process.
    public func drainEvents() -> [Event] {
        defer { events.removeAll() }
        return events
    }

    /// Rollback for this process (called automatically on an unaccepted difference, or by
    /// you): back to shadow mode, fresh evidence window. The
    /// candidate keeps running in shadow; to stop it running, use
    /// ``setCandidateEnabled(_:reason:)``.
    public func rollback(reason: String) {
        let from = stagePercent
        stageIndex = 0
        restartWindow()
        events.append(Event(kind: .rolledBack, detail: "\(from)% → 0%: \(reason)"))
    }

    /// Records a person's decision that a difference is deliberate for the given request
    /// kinds. Later comparisons of those kinds skip it; the same shape in any other kind
    /// still counts. The window restarts so the gate only counts evidence gathered after
    /// the decision.
    public func accept(_ fingerprint: Fingerprint, kinds: Set<String>, reason: String, approver: String) throws {
        let reason = reason.trimmingWhitespace, approver = approver.trimmingWhitespace
        guard !reason.isEmpty, !approver.isEmpty, !kinds.isEmpty else {
            throw AcceptanceError.reasonApproverAndKindsRequired
        }
        acceptances.append(Acceptance(fingerprint: fingerprint, kinds: kinds, reason: reason, approver: approver))
        restartWindow()
        events.append(Event(kind: .accepted, detail: "\(fingerprint) for \(kinds.sorted().joined(separator: ", ")) by \(approver): \(reason)"))
    }

    /// Swaps in a new candidate build. The old evidence described the old build, so the
    /// window restarts and traffic goes back to shadow mode. Acceptances are kept: a
    /// fingerprint approved for one build is still skipped for the next, so re-review them
    /// (or start a new controller and `restore` only the ones you re-approve).
    public func deploy(_ newCandidate: Candidate, label: String) {
        candidate = newCandidate
        build += 1
        let from = stagePercent
        stageIndex = 0
        restartWindow()
        events.append(Event(kind: .deployed, detail: "\(label), \(from)% → 0%"))
    }

    /// Records the comparison (unless the window restarted meanwhile) and rolls back on an
    /// unaccepted difference from the current build while the stage is above 0%.
    private func conclude(_ difference: DiffRecord?, kind: String, generation startGeneration: Int, build startBuild: Int) {
        if generation == startGeneration {
            if window.record(kind: kind, difference: difference), let difference {
                events.append(Event(kind: .newFingerprint, detail: difference.fingerprint.description))
            }
        }
        if let difference, build == startBuild, stagePercent > 0 {
            rollback(reason: "unaccepted \(difference.fingerprint)")
        }
    }

    private func restartWindow() {
        window = FingerprintLedger()
        generation += 1
    }

    private func acceptedFingerprints(for kind: String) -> Set<Fingerprint> {
        Set(acceptances.filter { $0.kinds.contains(kind) }.map(\.fingerprint))
    }

    /// Reported checkpoints, then the bytes the path would actually send (so a path can't
    /// report matching checkpoints while sending something else), then the output side.
    private func trail(_ input: InputStage, _ output: OutputStage<Response>?) -> [Checkpoint] {
        // A rejection is a wire step with no piece at all, so it can't collide with real
        // bytes: sent-versus-rejected shows up as a structural (missing piece) difference.
        let wire = input.wire.map { Checkpoint("wire", bytes: [normalizeWire($0)]) }
            ?? Checkpoint("wire", bytes: [])
        guard let output else { return input.checkpoints + [wire] }
        return input.checkpoints + [wire] + output.checkpoints + [Checkpoint("effects", output.effects)]
    }
}

extension String {
    var trimmingWhitespace: String {
        var slice = Substring(self)
        while let first = slice.first, first.isWhitespace { slice.removeFirst() }
        while let last = slice.last, last.isWhitespace { slice.removeLast() }
        return String(slice)
    }
}

/// Stable 0–99 bucket for a user: FNV-1a over the UTF-8 bytes of `salt + userID` (not
/// `Hasher`, which is seeded per process). The candidate serves users whose bucket is
/// below the stage's percent, so a user doesn't flip between paths from one request to the
/// next. Use a per-migration salt, or the same users go first in every migration.
public enum CutoverBucket {
    public static func bucket(for userID: String, salt: String = "") -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in Array(salt.utf8) + Array(userID.utf8) {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return Int(hash % 100)
    }
}

/// Thrown by ``CutoverController/handle(_:userID:)`` when the transport throws anything
/// other than `CancellationError` (which is rethrown as is). Other cancellation types, such
/// as `URLError(.cancelled)`, arrive wrapped here: check `underlying` and leave them out
/// of transport-error rates. Never send `underlying` to telemetry: a `URLError` carries the
/// failing URL, query string included. Report only its domain and code. `kind` and
/// `difference` describe the comparison as far as it got (the input side), so a caller
/// reporting evidence to a server can include failed calls. `difference` is `nil` when
/// the inputs matched after `normalizeWire` and acceptances. A `nil` difference is not
/// evidence of a match: don't count it toward a per-kind total.
public struct TransportFailure: Error, CustomStringConvertible, CustomDebugStringConvertible {
    public let underlying: any Error
    public let kind: String
    public let difference: DiffRecord?
    /// Which path's request failed, so you can track transport errors per path.
    public let servedByCandidate: Bool

    public init(underlying: any Error, kind: String, difference: DiffRecord?, servedByCandidate: Bool) {
        self.underlying = underlying
        self.kind = kind
        self.difference = difference
        self.servedByCandidate = servedByCandidate
    }

    /// Redacted: names the underlying error's type only, never its contents, so string
    /// interpolation (`"\(error)"`) and `String(reflecting:)` don't print it. Reflection
    /// (`dump`, `Mirror`, SDKs that walk error properties) still reaches `underlying`, so
    /// don't hand a `TransportFailure` to tools that reflect it; report its domain and code.
    public var description: String {
        "TransportFailure(kind: \(kind), servedByCandidate: \(servedByCandidate), "
            + "difference: \(difference.map { $0.fingerprint.description } ?? "none"), "
            + "underlying: \(type(of: underlying)))"
    }

    public var debugDescription: String { description }
}
