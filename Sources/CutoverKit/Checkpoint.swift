/// One named step of a code path's work, with the pieces that step produced, in order.
///
/// Both the legacy path and the candidate path report the same steps (for example
/// `validate`, `resolveSettings`, `buildRequest`, `decode`). Pieces are compared byte
/// for byte (strings as their UTF-8 bytes). Their bytes never leave the comparison: a ``DiffRecord`` keeps only
/// where two pieces differ and how long each one is. Step names are yours: keep them
/// to code labels, never user data.
public struct Checkpoint: Sendable, Hashable {
    public let step: String
    /// Each piece as raw bytes; this is what the comparator compares.
    public let pieceBytes: [[UInt8]]

    public init(_ step: String, _ pieces: [String]) {
        self.step = step
        self.pieceBytes = pieces.map { Array($0.utf8) }
    }

    public init(_ step: String, bytes: [[UInt8]]) {
        self.step = step
        self.pieceBytes = bytes
    }
}

/// What a path produced before the network call.
public struct InputStage: Sendable {
    public var checkpoints: [Checkpoint]
    /// The bytes this path would send. `nil` means the path rejected the request.
    public var wire: [UInt8]?

    public init(checkpoints: [Checkpoint], wire: [UInt8]?) {
        self.checkpoints = checkpoints
        self.wire = wire
    }
}

/// What a path produced from the (single, replayed) response.
public struct OutputStage<Value: Sendable>: Sendable {
    public var checkpoints: [Checkpoint]
    /// Side effects the path wants committed, such as an analytics event or a usage
    /// count. A path never commits them itself: ``CutoverController`` commits only the
    /// serving path's effects, at most once per `handle` call.
    public var effects: [String]
    /// The decoded result the app shows, from whichever path serves.
    public var value: Value?

    public init(checkpoints: [Checkpoint], effects: [String], value: Value?) {
        self.checkpoints = checkpoints
        self.effects = effects
        self.value = value
    }
}

/// One implementation of the behaviour being migrated: the old code or the new code.
///
/// Both halves must be free of I/O and side effects. The controller performs the network
/// call (at most one per `handle`, none if the serving path rejects) and commits only the
/// serving path's effects, at most once per call. Most networking layers can be split
/// this way at the request builder and the response parser; if yours can't yet, that
/// refactor comes first.
public protocol MigrationPath<Request, Response>: Sendable {
    associatedtype Request: Sendable
    associatedtype Response: Sendable
    func buildInput(for request: Request) -> InputStage
    func handleOutput(_ response: [UInt8], for request: Request) -> OutputStage<Response>
}
