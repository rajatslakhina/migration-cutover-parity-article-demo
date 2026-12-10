/// The shape of one difference: positions and a length delta, never the bytes. Offsets and
/// lengths still derive from the input, and `step` is a label you choose (see
/// ``DiffRecord``). In Anthropic's migration a single bug usually produced one recurring
/// fingerprint, which is what makes grouping useful.
public struct Fingerprint: Sendable, Hashable, Codable, CustomStringConvertible {
    public let step: String
    /// Index of the differing piece within the step, or `-1` when the step itself is
    /// missing on one side or the two sides reported different steps.
    public let piece: Int
    /// Offset of the first byte that differs (the common-prefix length).
    public let firstDifferingByte: Int
    /// Candidate length minus legacy length, in bytes. A missing piece counts as 0 bytes.
    public let lengthDelta: Int
    /// `true` when a step or piece exists on one side only.
    public let structural: Bool

    public init(step: String, piece: Int, firstDifferingByte: Int, lengthDelta: Int, structural: Bool) {
        self.step = step
        self.piece = piece
        self.firstDifferingByte = firstDifferingByte
        self.lengthDelta = lengthDelta
        self.structural = structural
    }

    public var description: String {
        let delta = lengthDelta >= 0 ? "+\(lengthDelta)" : "\(lengthDelta)"
        let base = piece < 0 ? "\(step) · step" : "\(step) · piece \(piece) · byte \(firstDifferingByte) · Δ\(delta)"
        guard structural else { return base }
        return base + (piece < 0 && step.contains("≠") ? " · renamed" : " · missing")
    }
}

/// A content-free record of where two paths first differed on one request: positions
/// and lengths, never the bytes. Content-free is not zero-information: offsets and
/// lengths are derived from the request, so don't join records with user IDs, and
/// bucket lengths if that matters for your data.
public struct DiffRecord: Sendable, Hashable, Codable {
    public let step: String
    public let piece: Int
    public let firstDifferingByte: Int
    /// `nil` when the piece (or step) is absent on that side.
    public let legacyLength: Int?
    public let candidateLength: Int?
    public let fingerprint: Fingerprint

    public init(step: String, piece: Int, firstDifferingByte: Int,
                legacyLength: Int?, candidateLength: Int?, fingerprint: Fingerprint) {
        self.step = step
        self.piece = piece
        self.firstDifferingByte = firstDifferingByte
        self.legacyLength = legacyLength
        self.candidateLength = candidateLength
        self.fingerprint = fingerprint
    }
}

public enum ParityComparator {
    /// Walks both checkpoint lists in order and returns the first difference whose
    /// fingerprint is not in `accepted`, or `nil` if everything else matches.
    ///
    /// Accepted fingerprints are skipped piece by piece, so an approved, deliberate
    /// change does not hide a later, unapproved one. Limits:
    /// - A second difference inside the *same* piece, after an accepted one, that leaves
    ///   the same length delta is not seen, because the piece's fingerprint is unchanged.
    /// - Accepting a structural step fingerprint (`piece == -1`) skips that whole step.
    /// - Steps are compared by position. After a missing step, later steps are misaligned
    ///   and report as structural differences until the step lists line up again.
    /// - The fingerprint includes the absolute offset, so one bug in variable-length input
    ///   (different query lengths, say) yields several fingerprints, and a deliberate
    ///   change that lands after variable-length content can't be covered by one
    ///   acceptance. Split pieces so deliberate changes land at fixed offsets.
    public static func firstUnacceptedDifference(
        legacy: [Checkpoint],
        candidate: [Checkpoint],
        accepted: Set<Fingerprint> = []
    ) -> DiffRecord? {
        let stepCount = max(legacy.count, candidate.count)
        for index in 0..<stepCount {
            let old = legacy.indices.contains(index) ? legacy[index] : nil
            let new = candidate.indices.contains(index) ? candidate[index] : nil

            guard let old, let new, old.step == new.step else {
                let step: String
                if let old, let new {
                    step = "\(old.step)≠\(new.step)"
                } else {
                    step = old?.step ?? new?.step ?? "?"
                }
                let fingerprint = Fingerprint(step: step, piece: -1, firstDifferingByte: 0, lengthDelta: 0, structural: true)
                if accepted.contains(fingerprint) { continue }
                return DiffRecord(step: step, piece: -1, firstDifferingByte: 0,
                                  legacyLength: nil, candidateLength: nil, fingerprint: fingerprint)
            }

            let pieceCount = max(old.pieceBytes.count, new.pieceBytes.count)
            for piece in 0..<pieceCount {
                let oldBytes = old.pieceBytes.indices.contains(piece) ? old.pieceBytes[piece] : nil
                let newBytes = new.pieceBytes.indices.contains(piece) ? new.pieceBytes[piece] : nil
                if oldBytes == newBytes { continue }

                let first = commonPrefixLength(oldBytes ?? [], newBytes ?? [])
                let fingerprint = Fingerprint(
                    step: old.step,
                    piece: piece,
                    firstDifferingByte: first,
                    lengthDelta: (newBytes?.count ?? 0) - (oldBytes?.count ?? 0),
                    structural: oldBytes == nil || newBytes == nil
                )
                if accepted.contains(fingerprint) { continue }
                return DiffRecord(step: old.step, piece: piece, firstDifferingByte: first,
                                  legacyLength: oldBytes?.count, candidateLength: newBytes?.count,
                                  fingerprint: fingerprint)
            }
        }
        return nil
    }

    static func commonPrefixLength(_ a: [UInt8], _ b: [UInt8]) -> Int {
        var index = 0
        let limit = min(a.count, b.count)
        while index < limit, a[index] == b[index] { index += 1 }
        return index
    }
}
