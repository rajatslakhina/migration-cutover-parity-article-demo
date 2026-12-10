import Foundation
import Testing
@testable import CutoverKit

/// A tiny path. Its wire bytes carry its tag, its effect can be named after its tag, and
/// its decoded value names the path. Settings can be made to differ per request.
private struct Toy: MigrationPath {
    typealias Response = String
    var tag = "legacy"
    var settings = "a"
    var reject = false
    /// When the request equals this, the settings piece differs.
    var divergeOn: String?
    /// When false, the effect is the shared "count:1", so effects match across paths.
    var taggedEffect = false
    /// When true, the tag is left out of the wire, so legacy and candidate send identical
    /// bytes. When false (default), the bytes differ by tag and the controller needs a
    /// wire normalizer that strips it.
    var untaggedWire = false
    /// When true, the path reports "ok" but sends nothing (claims to accept, actually rejects).
    var silentlyRejects = false
    /// Prefixed to the decoded piece, so a build can differ only in `handleOutput`.
    var decodePrefix = ""
    /// Bumped on every `buildInput` and `handleOutput` call, when set.
    var calls: CallCounter?

    func buildInput(for request: String) -> InputStage {
        calls?.bump()
        if reject { return InputStage(checkpoints: [Checkpoint("validate", ["rejected"])], wire: nil) }
        return InputStage(
            checkpoints: [Checkpoint("validate", ["ok"]),
                          Checkpoint("settings", [request == divergeOn ? settings + "!" : settings])],
            wire: silentlyRejects ? nil : Array((untaggedWire ? "|\(request)" : "\(tag)|\(request)").utf8))
    }

    func handleOutput(_ response: [UInt8], for request: String) -> OutputStage<String> {
        calls?.bump()
        // Decodes only the part after "|", so both paths agree on a replayed response.
        let text = String(decoding: response, as: UTF8.self)
        let body = text.split(separator: "|", maxSplits: 1).last.map(String.init) ?? ""
        return OutputStage(checkpoints: [Checkpoint("decode", [decodePrefix + body])],
                           effects: [taggedEffect ? "\(tag)-effect" : "count:1"],
                           value: "\(tag) decoded \(body)")
    }
}

/// Counts how often a path's code runs.
private final class CallCounter: @unchecked Sendable {   // all access goes through `lock`
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

private actor Recorder {
    var wires: [String] = []
    var commits: [(path: String, effect: String)] = []
    func sent(_ wire: [UInt8]) { wires.append(String(decoding: wire, as: UTF8.self)) }
    func commit(_ path: String, _ effect: String) { commits.append((path, effect)) }
}

private struct BackendDown: Error {}
private struct LeakyError: Error { let url = "https://api.example.com/v2/search?q=my+secret+query" }

private actor StageLog {
    var stages: [Int] = []
    func add(_ stage: Int) { stages.append(stage) }
}

/// Lets a test hold a request inside the transport while it changes the controller.
private actor Hold {
    private var waiter: CheckedContinuation<Void, Never>?
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?

    func enter() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        await withCheckedContinuation { waiter = $0 }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }
}

private typealias Controller = CutoverController<Toy, Toy>

/// Lets a commit closure reach the controller it belongs to.
private actor StageBox {
    static let shared = StageBox()
    var controller: Controller?
    func set(_ c: Controller) { controller = c }
}

private func makeController(
    candidate: Toy = Toy(tag: "candidate"),
    legacy: Toy = Toy(),
    recorder: Recorder,
    transport: (@Sendable ([UInt8]) async throws -> [UInt8])? = nil
) throws -> Controller {
    Controller(
        legacy: legacy, candidate: candidate,
        policy: try CutoverPolicy(stages: [0, 100], minComparisonsPerKind: 1, requiredKinds: ["k"]),
        kind: { _ in "k" },
        transport: transport ?? { wire in await recorder.sent(wire); return wire },
        commit: { path, effect in await recorder.commit(path.rawValue, effect) },
        normalizeWire: { Array($0.drop { $0 != UInt8(ascii: "|") }) }   // strip the path tag
    )
}

@Suite("CutoverController")
struct CutoverControllerTests {
    @Test func inShadowLegacyBytesAreSentOnceAndOnlyLegacyEffectsAreCommitted() async throws {
        let recorder = Recorder()
        let controller = try makeController(candidate: Toy(tag: "candidate", taggedEffect: true),
                                            legacy: Toy(taggedEffect: true), recorder: recorder)
        for index in 0..<3 {
            let served = try await controller.handle("r\(index)", userID: "u")
            #expect(served.path == .legacy)
            #expect(served.value == "legacy decoded r\(index)")
            #expect(served.difference?.step == "effects")      // only the effects differ, and that is caught
        }
        #expect(await recorder.wires == ["legacy|r0", "legacy|r1", "legacy|r2"])
        #expect(await recorder.commits.map(\.effect) == ["legacy-effect", "legacy-effect", "legacy-effect"])
        #expect(await recorder.commits.allSatisfy { $0.path == "legacy" })
    }

    @Test func atFullCutoverCandidateBytesAreSentAndOnlyCandidateEffectsAreCommitted() async throws {
        let recorder = Recorder()
        let controller = try makeController(recorder: recorder)
        _ = try await controller.handle("r", userID: "u")
        #expect(await controller.advanceIfAllowed() == .advance(fromPercent: 0, toPercent: 100))

        let served = try await controller.handle("s", userID: "u")
        #expect(served.path == .candidate)
        #expect(served.value == "candidate decoded s")
        #expect(served.difference == nil)
        #expect(await recorder.wires == ["legacy|r", "candidate|s"])
        #expect(await recorder.commits.map(\.path) == ["legacy", "candidate"])
    }

    @Test func theCommittedEffectIsTheServingPathsOwnNotJustItsLabel() async throws {
        let recorder = Recorder()
        let controller = try makeController(candidate: Toy(tag: "candidate", taggedEffect: true),
                                            legacy: Toy(taggedEffect: true), recorder: recorder)
        try await controller.setStage(percent: 100, reason: "test")
        _ = try await controller.handle("s", userID: "u")      // effects differ, so this also rolls back
        #expect(await recorder.commits.map { "\($0.path):\($0.effect)" } == ["candidate:candidate-effect"])
        _ = try await controller.handle("s", userID: "u")
        #expect(await recorder.commits.map { "\($0.path):\($0.effect)" } == ["candidate:candidate-effect", "legacy:legacy-effect"])
    }

    @Test func matchingCheckpointsCantHideDifferentWireBytes() async throws {
        let controller = Controller(
            legacy: Toy(untaggedWire: true), candidate: Toy(tag: "candidate"),   // same checkpoints, different bytes
            policy: try CutoverPolicy(stages: [0, 100], minComparisonsPerKind: 1, requiredKinds: ["k"]),
            kind: { _ in "k" }, transport: { $0 }, commit: { _, _ in })          // no normalizer
        let served = try await controller.handle("r", userID: "u")
        #expect(served.difference?.step == "wire")
        #expect(served.difference?.firstDifferingByte == 0)
    }

    @Test func aPathThatSaysOKButSendsNothingIsCaught() async throws {
        let controller = try makeController(candidate: Toy(tag: "candidate", silentlyRejects: true), recorder: Recorder())
        let served = try await controller.handle("r", userID: "u")
        #expect(served.difference?.step == "wire")   // validate pieces match; the wire doesn't
        #expect(served.difference?.fingerprint.structural == true)
        #expect(served.difference?.candidateLength == nil)
    }

    @Test func legacyRejectingWhileCandidateAcceptsIsCaughtEvenWithMatchingValidatePieces() async throws {
        let recorder = Recorder()
        let controller = try makeController(legacy: Toy(silentlyRejects: true), recorder: recorder)
        let served = try await controller.handle("r", userID: "u")
        #expect(served.path == .legacy)
        #expect(served.value == nil)
        #expect(served.difference?.step == "wire")
        #expect(await recorder.wires.isEmpty)
    }

    @Test func aThrowingTransportRecordsAndCommitsNothing() async throws {
        let recorder = Recorder()
        let controller = try makeController(recorder: recorder, transport: { _ in throw BackendDown() })
        do {
            _ = try await controller.handle("r", userID: "u")
            Issue.record("expected a TransportFailure")
        } catch let failure as TransportFailure {
            #expect(failure.underlying is BackendDown)
            #expect(failure.kind == "k")
            #expect(failure.difference == nil)          // inputs matched
            #expect(failure.servedByCandidate == false)
        }
        #expect(await controller.window.total == 0)
        #expect(await recorder.commits.isEmpty)
    }

    @Test func aCandidateRequestTheBackendRejectsStillRollsBack() async throws {
        // At 100% the candidate's (different) request goes out and the backend throws.
        let recorder = Recorder()
        let controller = try makeController(candidate: Toy(tag: "candidate", divergeOn: "bad"), recorder: recorder,
                                            transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("bad") { throw BackendDown() }
            return wire
        })
        _ = try await controller.handle("good", userID: "u")
        await controller.advanceIfAllowed()
        #expect(await controller.stagePercent == 100)
        let commitsBefore = await recorder.commits.count
        do {
            _ = try await controller.handle("bad", userID: "u")
            Issue.record("expected a TransportFailure")
        } catch let failure as TransportFailure {
            #expect(failure.underlying is BackendDown)
            #expect(failure.difference?.step == "settings")    // reported to the caller too
            #expect(failure.servedByCandidate == true)
        }
        #expect(await recorder.commits.count == commitsBefore) // nothing committed for the failed call
        #expect(await controller.stagePercent == 0)
        #expect(await controller.events.suffix(2).map(\.kind) == [.newFingerprint, .rolledBack])
    }

    @Test func anAcceptanceMadeWhileARequestIsInFlightAppliesToIt() async throws {
        let hold = Hold()
        let controller = try makeController(candidate: Toy(tag: "candidate", settings: "b"), recorder: Recorder(),
                                            transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        let first = try await controller.handle("fast", userID: "u")
        let fingerprint = try #require(first.difference?.fingerprint)
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        try await controller.accept(fingerprint, kinds: ["k"], reason: "deliberate", approver: "lead")
        await hold.release()
        #expect(try await inFlight.value.difference == nil)   // the decision applied to it
        #expect(await controller.window.total == 0)           // and it isn't counted as post-decision evidence
    }

    @Test func aRequestInFlightAcrossARollbackIsNotCounted() async throws {
        let hold = Hold()
        let controller = try makeController(recorder: Recorder(), transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        try await controller.setStage(percent: 100, reason: "remote")
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        await controller.rollback(reason: "manual")
        await hold.release()
        #expect(try await inFlight.value.path == .candidate)
        #expect(await controller.window.total == 0)
    }

    @Test func aRequestInFlightAcrossARemoteStageChangeIsNotCounted() async throws {
        let hold = Hold()
        let controller = try makeController(recorder: Recorder(), transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        try await controller.setStage(percent: 100, reason: "remote")
        await hold.release()
        _ = try await inFlight.value
        #expect(await controller.window.total == 0)
        #expect(await controller.stagePercent == 100)
    }

    @Test func aRequestInFlightAcrossARestoreIsNotCounted() async throws {
        let hold = Hold()
        let controller = try makeController(recorder: Recorder(), transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        let fingerprint = Fingerprint(step: "settings", piece: 0, firstDifferingByte: 0, lengthDelta: 0, structural: false)
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        try await controller.restore([.init(fingerprint: fingerprint, kinds: ["k"], reason: "persisted", approver: "lead")])
        await hold.release()
        _ = try await inFlight.value
        #expect(await controller.window.total == 0)
    }

    @Test func drainingEventsReturnsThemAndClears() async throws {
        let controller = try makeController(candidate: Toy(tag: "candidate", settings: "b"), recorder: Recorder())
        _ = try await controller.handle("r", userID: "u")
        await controller.advanceIfAllowed()
        #expect(await controller.drainEvents().map(\.kind) == [.newFingerprint, .held])
        #expect(await controller.events.isEmpty)
    }

    @Test func aDisabledCandidateIsNeitherRunNorComparedAndLegacyServes() async throws {
        let recorder = Recorder()
        let candidateCalls = CallCounter()
        let controller = try makeController(candidate: Toy(tag: "candidate", settings: "b", taggedEffect: true, calls: candidateCalls),
                                            legacy: Toy(taggedEffect: true), recorder: recorder)
        try await controller.setStage(percent: 100, reason: "remote")
        await controller.setCandidateEnabled(false, reason: "candidate crashes on iOS 18.1")
        #expect(await controller.stagePercent == 0)           // turning it off also drops the stage
        let served = try await controller.handle("r", userID: "u")
        #expect(candidateCalls.count == 0)                    // never built or decoded
        #expect(served.path == .legacy)
        #expect(served.compared == false)
        #expect(served.difference == nil)
        #expect(served.value == "legacy decoded r")
        #expect(await recorder.wires == ["legacy|r"])         // only legacy bytes went out
        #expect(await recorder.commits.map { "\($0.path):\($0.effect)" } == ["legacy:legacy-effect"])
        #expect(await controller.window.total == 0)           // not evidence

        await controller.setCandidateEnabled(true, reason: "fixed")
        #expect(await controller.stagePercent == 0)           // back on, but in shadow mode
        let compared = try await controller.handle("r", userID: "u")
        #expect(candidateCalls.count == 2)                    // built and decoded again
        #expect(compared.path == .legacy)
        #expect(compared.compared == true)
        #expect(compared.difference?.step == "settings")
        #expect(await controller.events.suffix(3).map(\.kind) == [.candidateDisabled, .candidateEnabled, .newFingerprint])
    }

    @Test func aRequestInFlightWhenTheCandidateIsTurnedOffIsNotCounted() async throws {
        let hold = Hold()
        let controller = try makeController(candidate: Toy(tag: "candidate", divergeOn: "slow"), recorder: Recorder(),
                                            transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        try await controller.setStage(percent: 100, reason: "remote")
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        await controller.setCandidateEnabled(false, reason: "crash reports")
        await hold.release()
        #expect(try await inFlight.value.path == .candidate)   // finished on the path it was routed to
        #expect(await controller.window.total == 0)
        #expect(await controller.events.last?.kind == .candidateDisabled)   // no rollback from the stale request
    }

    @Test func aRemoteStageCantSkipShadowModeAroundADisable() async throws {
        let controller = try makeController(recorder: Recorder())
        await controller.setCandidateEnabled(false, reason: "crash reports")
        await #expect(throws: Controller.StageError.candidateDisabled) {
            try await controller.setStage(percent: 100, reason: "config refresh")
        }
        await controller.setCandidateEnabled(true, reason: "fixed")
        #expect(await controller.stagePercent == 0)
        #expect(try await controller.handle("r", userID: "u").path == .legacy)
    }

    @Test func aRequestInFlightAcrossAToggleCantRollBackALaterStage() async throws {
        let hold = Hold()
        let candidateCalls = CallCounter()
        let controller = try makeController(candidate: Toy(tag: "candidate", divergeOn: "slow", calls: candidateCalls), recorder: Recorder(),
                                            transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        await controller.setCandidateEnabled(false, reason: "crash reports")
        await controller.setCandidateEnabled(true, reason: "fixed")
        try await controller.setStage(percent: 100, reason: "remote")
        await hold.release()
        #expect(try await inFlight.value.difference != nil)
        #expect(candidateCalls.count == 2)                    // built and decoded by the build it started with
        #expect(await controller.stagePercent == 100)         // the stale difference didn't roll back
    }

    @Test func aControllerCanStartWithTheCandidateOff() async throws {
        let candidateCalls = CallCounter()
        let controller = Controller(
            legacy: Toy(), candidate: Toy(tag: "candidate", calls: candidateCalls),
            policy: try CutoverPolicy(stages: [0, 100], minComparisonsPerKind: 1, requiredKinds: ["k"]),
            kind: { _ in "k" }, transport: { $0 }, commit: { _, _ in },
            candidateEnabled: false)
        let served = try await controller.handle("r", userID: "u")
        #expect(served.compared == false)
        #expect(candidateCalls.count == 0)                    // off from the very first request
        await #expect(throws: Controller.StageError.candidateDisabled) {
            try await controller.setStage(percent: 100, reason: "config")
        }
    }

    @Test func theTrippingRequestsEffectsAreCommittedAfterTheRollback() async throws {
        let stageAtCommit = StageLog()
        let controller = Controller(
            legacy: Toy(), candidate: Toy(tag: "candidate", divergeOn: "bad"),
            policy: try CutoverPolicy(stages: [0, 100], minComparisonsPerKind: 1, requiredKinds: ["k"]),
            kind: { _ in "k" }, transport: { $0 },
            commit: { _, _ in if let c = await StageBox.shared.controller { await stageAtCommit.add(await c.stagePercent) } },
            normalizeWire: { Array($0.drop { $0 != UInt8(ascii: "|") }) })
        await StageBox.shared.set(controller)
        try await controller.setStage(percent: 100, reason: "remote")
        let bad = try await controller.handle("bad", userID: "u")
        #expect(bad.path == .candidate)
        #expect(await stageAtCommit.stages == [0])            // committed, but after the rollback
    }

    @Test func aTransportFailurePrintsWithoutItsUnderlyingContents() {
        let failure = TransportFailure(underlying: LeakyError(), kind: "search", difference: nil, servedByCandidate: true)
        #expect(!"\(failure)".contains("secret"))
        #expect(!String(reflecting: failure).contains("secret"))
        #expect("\(failure)".contains("LeakyError"))
        #expect("\(failure)".contains("servedByCandidate: true"))
    }

    @Test func publicInitializersAllowTestDoubles() {
        let served = Controller.Served(path: .legacy, kind: "k", compared: true, value: "v", difference: nil)
        let event = Controller.Event(kind: .held, detail: "x")
        #expect(served.compared && served.value == "v")
        #expect(event.description == "held: x")
    }

    @Test func aComparedResultSaysSo() async throws {
        let served = try await makeController(recorder: Recorder()).handle("r", userID: "u")
        #expect(served.compared == true)
    }

    @Test func cancellationIsRethrownUnwrappedAndCommitsNothing() async throws {
        let recorder = Recorder()
        let controller = try makeController(recorder: recorder, transport: { _ in throw CancellationError() })
        await #expect(throws: CancellationError.self) { try await controller.handle("r", userID: "u") }
        await controller.setCandidateEnabled(false, reason: "legacy-only path too")
        await #expect(throws: CancellationError.self) { try await controller.handle("r", userID: "u") }
        #expect(await recorder.commits.isEmpty)
        #expect(await controller.window.total == 0)
    }

    @Test func aCancelledCallWithADifferenceIsNotComparedOrRolledBack() async throws {
        let recorder = Recorder()
        let controller = try makeController(candidate: Toy(tag: "candidate", divergeOn: "bad"), recorder: recorder,
                                            transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("bad") { throw CancellationError() }
            return wire
        })
        try await controller.setStage(percent: 100, reason: "remote")
        await #expect(throws: CancellationError.self) { try await controller.handle("bad", userID: "u") }
        #expect(await controller.window.total == 0)
        #expect(await controller.stagePercent == 100)
        #expect(await recorder.commits.isEmpty)
    }

    @Test func shadowModeRecordsDifferencesWithoutRollingBack() async throws {
        let controller = try makeController(candidate: Toy(tag: "candidate", settings: "b"), recorder: Recorder())
        let served = try await controller.handle("r", userID: "u")
        #expect(served.path == .legacy)
        #expect(served.difference?.step == "settings")
        #expect(await controller.stagePercent == 0)
        #expect(await controller.events.map(\.kind) == [.newFingerprint])
    }

    @Test func anUnacceptedDifferenceWhileServingRollsBackToShadow() async throws {
        let recorder = Recorder()
        let controller = try makeController(candidate: Toy(tag: "candidate", divergeOn: "bad", taggedEffect: true),
                                            legacy: Toy(taggedEffect: true), recorder: recorder)
        try await controller.setStage(percent: 100, reason: "test")   // effects differ, so the gate would hold

        let bad = try await controller.handle("bad", userID: "u")
        #expect(bad.path == .candidate)                       // already routed and served
        #expect(bad.difference?.step == "settings")
        #expect(await recorder.commits.last.map { "\($0.path):\($0.effect)" } == "candidate:candidate-effect")
        #expect(!(await recorder.commits.contains { $0.path == "candidate" && $0.effect == "legacy-effect" }))
        #expect(await controller.stagePercent == 0)
        #expect(await controller.events.last?.kind == .rolledBack)
        #expect(await controller.window.total == 0)           // fresh evidence window

        let next = try await controller.handle("good", userID: "u")
        #expect(next.path == .legacy)
        #expect(await recorder.commits.last.map { "\($0.path):\($0.effect)" } == "legacy:legacy-effect")
    }

    @Test func acceptancesSurviveADeploy() async throws {
        let controller = try makeController(candidate: Toy(tag: "candidate", settings: "b"), recorder: Recorder())
        let fingerprint = try #require(try await controller.handle("r", userID: "u").difference?.fingerprint)
        try await controller.accept(fingerprint, kinds: ["k"], reason: "deliberate", approver: "lead")
        await controller.deploy(Toy(tag: "candidate", settings: "c"), label: "build 2")  // same shape, different change
        #expect(await controller.acceptances.count == 1)
        #expect(try await controller.handle("r", userID: "u").difference == nil)     // still skipped: re-review on deploy
    }

    @Test func aRequestInFlightAcrossADeployIsNotCountedAndUsesItsOwnBuild() async throws {
        let hold = Hold()
        let controller = try makeController(recorder: Recorder(), transport: { wire in
            await hold.enter()
            return wire
        })
        let inFlight = Task { try await controller.handle("r", userID: "u") }
        await hold.waitUntilEntered()
        // Build 2 differs only in handleOutput, which runs after the await.
        await controller.deploy(Toy(tag: "candidate", decodePrefix: "v2:"), label: "build 2")
        await hold.release()
        let served = try await inFlight.value

        #expect(served.difference == nil)                     // decoded by the build it started with
        #expect(await controller.window.total == 0)           // not counted in the new build's window
        #expect(await controller.events.map(\.kind) == [.deployed])
    }

    @Test func aRequestInFlightAcrossAnAdvanceIsNotCountedTowardTheNewStage() async throws {
        let hold = Hold()
        let controller = try makeController(recorder: Recorder(), transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        _ = try await controller.handle("fast", userID: "u")
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        #expect(await controller.advanceIfAllowed() == .advance(fromPercent: 0, toPercent: 100))
        await hold.release()
        _ = try await inFlight.value
        #expect(await controller.window.total == 0)
        #expect(await controller.stagePercent == 100)
    }

    @Test func anInFlightRequestFromTheSameBuildCanStillTriggerRollbackAfterAnAdvance() async throws {
        let hold = Hold()
        let controller = try makeController(candidate: Toy(tag: "candidate", divergeOn: "slow"), recorder: Recorder(),
                                            transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        _ = try await controller.handle("fast", userID: "u")
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        #expect(await controller.advanceIfAllowed() == .advance(fromPercent: 0, toPercent: 100))
        await hold.release()
        let served = try await inFlight.value
        #expect(served.path == .legacy)                       // routed in shadow
        #expect(served.difference != nil)
        #expect(await controller.stagePercent == 0)           // same build: the difference still counts
        #expect(await controller.events.last?.kind == .rolledBack)
    }

    @Test func anInFlightRequestFromAnEarlierBuildNeverTriggersRollback() async throws {
        let hold = Hold()
        let controller = try makeController(candidate: Toy(tag: "candidate", divergeOn: "slow"), recorder: Recorder(),
                                            transport: { wire in
            if String(decoding: wire, as: UTF8.self).hasSuffix("slow") { await hold.enter() }
            return wire
        })
        let inFlight = Task { try await controller.handle("slow", userID: "u") }
        await hold.waitUntilEntered()
        await controller.deploy(Toy(tag: "candidate"), label: "build 2")
        _ = try await controller.handle("fast", userID: "u")
        #expect(await controller.advanceIfAllowed() == .advance(fromPercent: 0, toPercent: 100))
        await hold.release()
        let served = try await inFlight.value
        #expect(served.difference != nil)                     // build 1's difference, compared against build 1
        #expect(await controller.stagePercent == 100)         // but it says nothing about build 2
        #expect(await controller.window.total == 0)
    }

    @Test func deployingANewBuildReturnsToShadowWithFreshEvidence() async throws {
        let controller = try makeController(recorder: Recorder())
        _ = try await controller.handle("good", userID: "u")
        await controller.advanceIfAllowed()
        #expect(await controller.stagePercent == 100)
        await controller.deploy(Toy(tag: "candidate", divergeOn: "x"), label: "build 2")
        #expect(await controller.stagePercent == 0)
        #expect(await controller.window.total == 0)
        #expect(await controller.events.last?.kind == .deployed)
    }

    @Test func acceptedDifferenceNoLongerHoldsOrRollsBack() async throws {
        let controller = try makeController(candidate: Toy(tag: "candidate", settings: "b"), recorder: Recorder())
        let first = try await controller.handle("r", userID: "u")
        let fingerprint = try #require(first.difference?.fingerprint)
        #expect(await controller.advanceIfAllowed() == .hold([.unacceptedDifferences(fingerprint, count: 1)]))

        try await controller.accept(fingerprint, kinds: ["k"], reason: "renamed on purpose", approver: "lead")
        #expect(await controller.window.total == 0)           // only post-decision evidence counts
        #expect(await controller.acceptances.first?.approver == "lead")
        _ = try await controller.handle("r", userID: "u")
        #expect(await controller.advanceIfAllowed() == .advance(fromPercent: 0, toPercent: 100))
        #expect(try await controller.handle("r", userID: "u").difference == nil)
        #expect(await controller.stagePercent == 100)
    }

    @Test func anAcceptanceCoversOnlyTheKindsItNames() async throws {
        let controller = Controller(
            legacy: Toy(), candidate: Toy(tag: "candidate", settings: "b"),
            policy: try CutoverPolicy(stages: [0, 100], minComparisonsPerKind: 1, requiredKinds: ["a", "b"]),
            kind: { $0 }, transport: { $0 }, commit: { _, _ in },
            normalizeWire: { Array($0.drop { $0 != UInt8(ascii: "|") }) })
        let first = try await controller.handle("a", userID: "u")
        let fingerprint = try #require(first.difference?.fingerprint)
        try await controller.accept(fingerprint, kinds: ["a"], reason: "deliberate for a", approver: "lead")
        #expect(try await controller.handle("a", userID: "u").difference == nil)
        #expect(try await controller.handle("b", userID: "u").difference?.fingerprint == fingerprint)
    }

    @Test func acceptanceNeedsAReasonAnApproverAndKinds() async throws {
        let controller = try makeController(candidate: Toy(tag: "candidate", settings: "b"), recorder: Recorder())
        let fingerprint = Fingerprint(step: "settings", piece: 0, firstDifferingByte: 0, lengthDelta: 0, structural: false)
        await #expect(throws: Controller.AcceptanceError.reasonApproverAndKindsRequired) {
            try await controller.accept(fingerprint, kinds: ["k"], reason: "  ", approver: "lead")
        }
        await #expect(throws: Controller.AcceptanceError.reasonApproverAndKindsRequired) {
            try await controller.accept(fingerprint, kinds: ["k"], reason: "why", approver: "\n")
        }
        await #expect(throws: Controller.AcceptanceError.reasonApproverAndKindsRequired) {
            try await controller.accept(fingerprint, kinds: [], reason: "why", approver: "lead")
        }
        #expect(await controller.acceptances.isEmpty)
    }

    @Test func aPathThatRejectsMakesNoNetworkCall() async throws {
        let recorder = Recorder()
        let controller = try makeController(candidate: Toy(tag: "candidate", reject: true),
                                            legacy: Toy(reject: true), recorder: recorder)
        let served = try await controller.handle("r", userID: "u")
        #expect(served.value == nil)
        #expect(served.difference == nil)
        #expect(await recorder.wires.isEmpty)
        #expect(await recorder.commits.isEmpty)
    }

    @Test func candidateAcceptingWhatLegacyRejectsIsCaughtInShadow() async throws {
        let recorder = Recorder()
        let controller = try makeController(legacy: Toy(reject: true), recorder: recorder)
        let served = try await controller.handle("r", userID: "u")
        #expect(served.path == .legacy)
        #expect(served.difference?.step == "validate")
        #expect(await recorder.wires.isEmpty)   // legacy served, and legacy rejected
    }

    @Test func bucketsAreStableAndInRange() {
        #expect(CutoverBucket.bucket(for: "user-166") == 0)
        #expect(CutoverBucket.bucket(for: "user-166") == CutoverBucket.bucket(for: "user-166"))
        #expect((0..<1000).allSatisfy { (0..<100).contains(CutoverBucket.bucket(for: "u\($0)")) })
    }

    @Test func aSaltPutsADifferentOnePercentFirst() async throws {
        let unsalted = (0..<1000).filter { CutoverBucket.bucket(for: "u\($0)") < 1 }
        let salted = (0..<1000).filter { CutoverBucket.bucket(for: "u\($0)", salt: "feed-rewrite-2027") < 1 }
        #expect(!unsalted.isEmpty && !salted.isEmpty)
        #expect(Set(unsalted) != Set(salted))

        // The controller routes with its salt.
        let controller = Controller(
            legacy: Toy(), candidate: Toy(tag: "candidate"),
            policy: try CutoverPolicy(stages: [0, 1, 100], minComparisonsPerKind: 1, requiredKinds: ["k"]),
            kind: { _ in "k" }, transport: { $0 }, commit: { _, _ in },
            normalizeWire: { Array($0.drop { $0 != UInt8(ascii: "|") }) }, bucketSalt: "feed-rewrite-2027")
        try await controller.setStage(percent: 1, reason: "test")
        let first = try #require(salted.first)
        #expect(try await controller.handle("r", userID: "u\(first)").path == .candidate)
        let other = try #require(unsalted.first { !salted.contains($0) })
        #expect(try await controller.handle("r", userID: "u\(other)").path == .legacy)
    }

    @Test func aRemotelySetStageRoutesByBucketAndStillComparesAndRollsBack() async throws {
        let recorder = Recorder()
        let controller = try makeController(candidate: Toy(tag: "candidate", divergeOn: "bad"), recorder: recorder)
        try await controller.setStage(percent: 100, reason: "remote config")    // no local evidence needed
        let good = try await controller.handle("good", userID: "u")
        #expect(good.path == .candidate)
        #expect(good.kind == "k")
        #expect(good.difference == nil)
        let bad = try await controller.handle("bad", userID: "u")
        #expect(bad.difference?.step == "settings")
        #expect(await controller.stagePercent == 0)
        #expect(await controller.events.map(\.kind) == [.stageSet, .newFingerprint, .rolledBack])
    }

    @Test func aRemoteStageMustBeOneOfThePolicysStages() async throws {
        let controller = try makeController(recorder: Recorder())
        await #expect(throws: Controller.StageError.notAStageInThePolicy(50)) {
            try await controller.setStage(percent: 50, reason: "typo")
        }
        #expect(await controller.stagePercent == 0)
    }

    @Test func acceptancesRoundTripAndRestoreWithoutBeingLoggedAsNewDecisions() async throws {
        let fingerprint = Fingerprint(step: "settings", piece: 0, firstDifferingByte: 0, lengthDelta: 0, structural: false)
        let acceptance = Controller.Acceptance(fingerprint: fingerprint, kinds: ["k"], reason: "deliberate", approver: "lead")
        let decoded = try JSONDecoder().decode(Controller.Acceptance.self, from: JSONEncoder().encode(acceptance))
        #expect(decoded == acceptance)

        let controller = try makeController(candidate: Toy(tag: "candidate", settings: "b"), recorder: Recorder())
        try await controller.restore([decoded])
        #expect(try await controller.handle("r", userID: "u").difference == nil)
        #expect(await controller.events.map(\.kind) == [.restored])

        let incomplete = Controller.Acceptance(fingerprint: fingerprint, kinds: ["k"], reason: " ", approver: "lead")
        await #expect(throws: Controller.AcceptanceError.reasonApproverAndKindsRequired) {
            try await controller.restore([incomplete])
        }
    }

    @Test func recordsRoundTripThroughCodable() throws {
        let record = DiffRecord(step: "s", piece: 1, firstDifferingByte: 2, legacyLength: 3, candidateLength: nil,
                                fingerprint: Fingerprint(step: "s", piece: 1, firstDifferingByte: 2, lengthDelta: -3, structural: true))
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(DiffRecord.self, from: data) == record)
    }
}
