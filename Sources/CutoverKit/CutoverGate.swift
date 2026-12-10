/// How a migration moves traffic, and what evidence each move needs.
public struct CutoverPolicy: Sendable, Hashable {
    public enum Invalid: Error, Equatable {
        case stagesMustStartAtZeroEndAt100AndIncrease
        case minimumComparisonsMustBePositive
        case requiredKindsMustNotBeEmpty
    }

    /// Percent of users served by the candidate at each stage, e.g. `[0, 1, 10, 50, 100]`.
    /// Stage 0 is shadow mode: the candidate runs on every request but serves nobody.
    public let stages: [Int]
    /// Comparisons each required kind needs in the current window before any advance.
    public let minComparisonsPerKind: Int
    /// The request kinds the old system is known to handle. A kind with too few
    /// comparisons blocks an advance, so "no traffic of that kind yet" never reads as
    /// "that kind matches".
    public let requiredKinds: Set<String>

    public init(stages: [Int] = [0, 1, 10, 50, 100], minComparisonsPerKind: Int, requiredKinds: Set<String>) throws {
        guard stages.first == 0, stages.last == 100,
              zip(stages, stages.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw Invalid.stagesMustStartAtZeroEndAt100AndIncrease
        }
        guard minComparisonsPerKind > 0 else { throw Invalid.minimumComparisonsMustBePositive }
        guard !requiredKinds.isEmpty else { throw Invalid.requiredKindsMustNotBeEmpty }
        self.stages = stages
        self.minComparisonsPerKind = minComparisonsPerKind
        self.requiredKinds = requiredKinds
    }
}

public enum HoldReason: Sendable, Hashable, CustomStringConvertible {
    case notEnoughEvidence(kind: String, have: Int, need: Int)
    case unacceptedDifferences(Fingerprint, count: Int)
    case fullyCutOver

    public var description: String {
        switch self {
        case let .notEnoughEvidence(kind, have, need): "\(kind): \(have) of \(need) comparisons"
        case let .unacceptedDifferences(fingerprint, count): "\(count)× \(fingerprint)"
        case .fullyCutOver: "already at 100%"
        }
    }
}

public enum GateDecision: Sendable, Hashable {
    case advance(fromPercent: Int, toPercent: Int)
    case hold([HoldReason])
}

public enum CutoverGate {
    /// Advance one stage only when every required kind has enough comparisons in this
    /// window and the window holds no unaccepted difference at all. The bar is exact
    /// parity, not a match rate: one mismatch in the window holds the stage.
    public static func evaluate(policy: CutoverPolicy, stageIndex: Int, window: FingerprintLedger) -> GateDecision {
        guard policy.stages.indices.contains(stageIndex),
              policy.stages.indices.contains(stageIndex + 1) else {
            return .hold([.fullyCutOver])
        }
        var reasons: [HoldReason] = []
        for kind in policy.requiredKinds.sorted() {
            let have = window.comparisonsByKind[kind, default: 0]
            if have < policy.minComparisonsPerKind {
                reasons.append(.notEnoughEvidence(kind: kind, have: have, need: policy.minComparisonsPerKind))
            }
        }
        for (fingerprint, group) in window.groupsByCount {
            reasons.append(.unacceptedDifferences(fingerprint, count: group.count))
        }
        guard reasons.isEmpty else { return .hold(reasons) }
        return .advance(fromPercent: policy.stages[stageIndex], toPercent: policy.stages[stageIndex + 1])
    }
}
