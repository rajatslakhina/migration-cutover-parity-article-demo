import Testing
@testable import CutoverKit

@Suite("ParityComparator")
struct ParityComparatorTests {
    let base = [Checkpoint("validate", ["ok"]), Checkpoint("build", ["/v2/feed", "Accept: json", "{\"q\":\"x\"}"])]

    @Test func identicalTrailsMatch() {
        #expect(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: base) == nil)
    }

    @Test func recordsPositionAndLengthsButNoContent() throws {
        let candidate = [Checkpoint("validate", ["ok"]), Checkpoint("build", ["/v2/feed", "Accept: JSON!", "{\"q\":\"x\"}"])]
        let record = try #require(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: candidate))
        #expect(record.step == "build")
        #expect(record.piece == 1)
        #expect(record.firstDifferingByte == 8)
        #expect(record.legacyLength == 12)
        #expect(record.candidateLength == 13)
        #expect(record.fingerprint == Fingerprint(step: "build", piece: 1, firstDifferingByte: 8, lengthDelta: 1, structural: false))
        // The record type has no field that can hold piece contents.
        let labels = Mirror(reflecting: record).children.compactMap(\.label)
        #expect(Set(labels) == ["step", "piece", "firstDifferingByte", "legacyLength", "candidateLength", "fingerprint"])
    }

    @Test func reportsOnlyTheFirstDifferenceSoEarlierBugsMaskLaterOnes() throws {
        let candidate = [Checkpoint("validate", ["OK"]), Checkpoint("build", ["/v3/feed", "Accept: json", "{}"])]
        let record = try #require(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: candidate))
        #expect(record.step == "validate")
        #expect(record.firstDifferingByte == 0)
    }

    @Test func missingPieceIsStructural() throws {
        let candidate = [Checkpoint("validate", ["ok"]), Checkpoint("build", ["/v2/feed", "Accept: json"])]
        let record = try #require(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: candidate))
        #expect(record.piece == 2)
        #expect(record.candidateLength == nil)
        #expect(record.legacyLength == 9)
        #expect(record.fingerprint.structural)
        #expect(record.fingerprint.lengthDelta == -9)
    }

    @Test func missingOrRenamedStepIsStructural() throws {
        let missing = try #require(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: [Checkpoint("validate", ["ok"])]))
        #expect(missing.step == "build")
        #expect(missing.piece == -1)
        #expect(missing.fingerprint.structural)

        let renamed = try #require(ParityComparator.firstUnacceptedDifference(
            legacy: base, candidate: [Checkpoint("validate", ["ok"]), Checkpoint("compose", [])]))
        #expect(renamed.step == "build≠compose")
        #expect(renamed.piece == -1)
    }

    @Test func candidateAcceptingWhatLegacyRejectedIsADifference() throws {
        let legacy = [Checkpoint("validate", ["rejected:400 page_size"])]
        let candidate = [Checkpoint("validate", ["ok"]), Checkpoint("build", ["/v2/feed"])]
        let record = try #require(ParityComparator.firstUnacceptedDifference(legacy: legacy, candidate: candidate))
        #expect(record.step == "validate")
        #expect(record.piece == 0)
    }

    @Test func acceptedFingerprintIsSkippedAndALaterDifferenceIsStillReported() throws {
        let candidate = [Checkpoint("validate", ["ok"]), Checkpoint("build", ["/v2/feed", "Accept: json\nX-Client: 2", "{\"q\":\"y\"}"])]
        let header = try #require(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: candidate))
        #expect(header.piece == 1)

        let body = try #require(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: candidate, accepted: [header.fingerprint]))
        #expect(body.piece == 2)
        #expect(body.firstDifferingByte == 6)
    }

    @Test func acceptanceIsExactSoADifferentLengthDeltaIsNotCovered() throws {
        let deliberate = [Checkpoint("validate", ["ok"]), Checkpoint("build", ["/v2/feed", "Accept: json\nX-Client: 2", "{\"q\":\"x\"}"])]
        let accepted = try #require(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: deliberate)).fingerprint
        let drifted = [Checkpoint("validate", ["ok"]), Checkpoint("build", ["/v2/feed", "Accept: json\nX-Client: 22", "{\"q\":\"x\"}"])]
        #expect(ParityComparator.firstUnacceptedDifference(legacy: base, candidate: drifted, accepted: [accepted]) != nil)
    }

    @Test func rawBytePiecesCompareByteForByte() throws {
        let record = try #require(ParityComparator.firstUnacceptedDifference(
            legacy: [Checkpoint("wire", bytes: [[0x00, 0xFF, 0x01]])],
            candidate: [Checkpoint("wire", bytes: [[0x00, 0xFE, 0x01]])]))
        #expect(record.firstDifferingByte == 1)
    }

    @Test func comparesBytesNotCharacters() throws {
        // "é" precomposed (2 bytes) vs "e" + combining acute (3 bytes): equal as Swift
        // Strings, different on the wire.
        #expect("caf\u{E9}" == "cafe\u{301}")
        let legacy = [Checkpoint("build", ["caf\u{E9}"])]
        let candidate = [Checkpoint("build", ["cafe\u{301}"])]
        let record = try #require(ParityComparator.firstUnacceptedDifference(legacy: legacy, candidate: candidate))
        #expect(record.firstDifferingByte == 3)
        #expect(record.fingerprint.lengthDelta == 1)
    }
}
