import Testing
@testable import CutoverKit

private func diff(_ step: String, byte: Int = 0) -> DiffRecord {
    DiffRecord(step: step, piece: 0, firstDifferingByte: byte, legacyLength: 4, candidateLength: 4,
               fingerprint: Fingerprint(step: step, piece: 0, firstDifferingByte: byte, lengthDelta: 0, structural: false))
}

@Suite("FingerprintLedger")
struct LedgerTests {
    @Test func flagsOnlyTheFirstSightingOfAFingerprint() {
        var ledger = FingerprintLedger()
        #expect(ledger.record(kind: "a", difference: nil) == false)
        #expect(ledger.record(kind: "a", difference: diff("x")) == true)
        #expect(ledger.record(kind: "b", difference: diff("x")) == false)
        #expect(ledger.record(kind: "b", difference: diff("y")) == true)
        #expect(ledger.total == 4)
        #expect(ledger.matched == 1)
        #expect(ledger.mismatched == 3)
        #expect(ledger.comparisonsByKind == ["a": 2, "b": 2])
        let first = ledger.groupsByCount.first
        #expect(first?.fingerprint.step == "x")
        #expect(first?.group.count == 2)
        #expect(first?.group.kinds == ["a", "b"])
    }

    @Test func emptyWindowIsNotAPass() {
        #expect(FingerprintLedger().matchRate == 0)
    }
}

@Suite("CutoverGate")
struct GateTests {
    func makePolicy() throws -> CutoverPolicy { try CutoverPolicy(minComparisonsPerKind: 2, requiredKinds: ["a", "b"]) }

    @Test func holdsUntilEveryRequiredKindHasEnoughComparisons() throws {
        let policy = try makePolicy()
        var window = FingerprintLedger()
        window.record(kind: "a", difference: nil)
        window.record(kind: "a", difference: nil)
        window.record(kind: "b", difference: nil)
        #expect(CutoverGate.evaluate(policy: policy, stageIndex: 0, window: window)
                == .hold([.notEnoughEvidence(kind: "b", have: 1, need: 2)]))
    }

    @Test func oneMismatchHoldsEvenAtA99PercentMatchRate() throws {
        let policy = try makePolicy()
        var window = FingerprintLedger()
        for _ in 0..<99 { window.record(kind: "a", difference: nil) }
        window.record(kind: "b", difference: nil)
        window.record(kind: "b", difference: diff("x"))
        #expect(window.matchRate > 0.99)
        guard case let .hold(reasons) = CutoverGate.evaluate(policy: policy, stageIndex: 0, window: window) else {
            Issue.record("expected a hold"); return
        }
        #expect(reasons.count == 1)
    }

    @Test func advancesExactlyOneStageWhenClean() throws {
        let policy = try makePolicy()
        var window = FingerprintLedger()
        for kind in ["a", "a", "b", "b"] { window.record(kind: kind, difference: nil) }
        #expect(CutoverGate.evaluate(policy: policy, stageIndex: 0, window: window) == .advance(fromPercent: 0, toPercent: 1))
        #expect(CutoverGate.evaluate(policy: policy, stageIndex: 3, window: window) == .advance(fromPercent: 50, toPercent: 100))
        #expect(CutoverGate.evaluate(policy: policy, stageIndex: 4, window: window) == .hold([.fullyCutOver]))
        #expect(CutoverGate.evaluate(policy: policy, stageIndex: -1, window: window) == .hold([.fullyCutOver]))
    }

    @Test func rejectsPoliciesThatCouldSkipShadowModeOrNeverFinish() {
        #expect(throws: CutoverPolicy.Invalid.stagesMustStartAtZeroEndAt100AndIncrease) {
            try CutoverPolicy(stages: [1, 100], minComparisonsPerKind: 1, requiredKinds: ["a"])
        }
        #expect(throws: CutoverPolicy.Invalid.stagesMustStartAtZeroEndAt100AndIncrease) {
            try CutoverPolicy(stages: [0, 50, 50, 100], minComparisonsPerKind: 1, requiredKinds: ["a"])
        }
        #expect(throws: CutoverPolicy.Invalid.stagesMustStartAtZeroEndAt100AndIncrease) {
            try CutoverPolicy(stages: [0, 50], minComparisonsPerKind: 1, requiredKinds: ["a"])
        }
        #expect(throws: CutoverPolicy.Invalid.minimumComparisonsMustBePositive) {
            try CutoverPolicy(minComparisonsPerKind: 0, requiredKinds: ["a"])
        }
        #expect(throws: CutoverPolicy.Invalid.requiredKindsMustNotBeEmpty) {
            try CutoverPolicy(minComparisonsPerKind: 1, requiredKinds: [])
        }
    }
}
