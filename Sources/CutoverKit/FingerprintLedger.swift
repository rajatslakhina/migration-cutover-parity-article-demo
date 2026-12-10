/// Counts comparisons per request kind and groups mismatches by fingerprint, for one
/// evidence window. The controller starts a fresh window whenever the evidence it holds
/// stops describing the code that is running: after an advance, a rollback, an
/// acceptance, a restore, a remote `setStage`, a new candidate build, or turning the
/// candidate off or on.
public struct FingerprintLedger: Sendable {
    public struct Group: Sendable, Hashable {
        public internal(set) var count: Int
        public internal(set) var kinds: Set<String>
    }

    public private(set) var comparisonsByKind: [String: Int] = [:]
    public private(set) var groups: [Fingerprint: Group] = [:]
    public private(set) var total = 0
    public private(set) var matched = 0

    public init() {}

    /// Records one comparison. Returns `true` when `difference` carries a fingerprint
    /// this window has not seen before (the signal worth alerting a person or an agent
    /// on), and `false` for a match or a repeat of a known fingerprint.
    @discardableResult
    public mutating func record(kind: String, difference: DiffRecord?) -> Bool {
        total += 1
        comparisonsByKind[kind, default: 0] += 1
        guard let difference else {
            matched += 1
            return false
        }
        let fingerprint = difference.fingerprint
        if var group = groups[fingerprint] {
            group.count += 1
            group.kinds.insert(kind)
            groups[fingerprint] = group
            return false
        }
        groups[fingerprint] = Group(count: 1, kinds: [kind])
        return true
    }

    public var mismatched: Int { total - matched }

    /// Share of comparisons that matched, from 0 to 1. Zero comparisons gives 0, not 1:
    /// no evidence is not a pass.
    public var matchRate: Double { total == 0 ? 0 : Double(matched) / Double(total) }

    /// Groups, largest first, ties broken by description so the order is stable.
    public var groupsByCount: [(fingerprint: Fingerprint, group: Group)] {
        groups.map { (fingerprint: $0.key, group: $0.value) }
            .sorted { lhs, rhs in
                lhs.group.count != rhs.group.count
                    ? lhs.group.count > rhs.group.count
                    : lhs.fingerprint.description < rhs.fingerprint.description
            }
    }
}
