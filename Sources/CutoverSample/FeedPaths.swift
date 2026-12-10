import CutoverKit

/// A feed/search request, as an app's networking layer sees it.
public struct FeedRequest: Sendable, Hashable {
    public let query: String?
    public let page: Int?
    public let pageSize: Int?

    public init(query: String? = nil, page: Int? = nil, pageSize: Int? = nil) {
        self.query = query
        self.page = page
        self.pageSize = pageSize
    }

    /// Feature tags used to compare like with like: the request kinds the old layer is
    /// known to handle.
    public var kind: String {
        if let query { return query.unicodeScalars.contains { !$0.isASCII } ? "search.emoji" : "search" }
        return page == nil ? "feed" : "feed.paged"
    }

    public static let allKinds: Set<String> = ["feed", "feed.paged", "search", "search.emoji"]
}

/// What the app shows: the decoded page.
public struct FeedPage: Sendable, Hashable {
    public let items: Int
    public let next: String?
}

/// The old networking layer (think: the Objective-C client nobody wants to touch),
/// modelled as a pure function so both versions can be compared step by step.
public struct LegacyFeedPath: MigrationPath {
    public typealias Response = FeedPage
    public init() {}

    public func buildInput(for request: FeedRequest) -> InputStage {
        if let size = request.pageSize, !(1...200).contains(size) {
            return InputStage(checkpoints: [Checkpoint("validate", ["rejected:400 page_size"])], wire: nil)
        }
        let size = min(request.pageSize ?? 20, 100)
        let page = request.page ?? 1
        let locale = "en-US"
        let body = FeedJSON.body(query: request.query, page: page, size: size,
                                 escapeNonASCII: true, escapeSlash: false)
        let target = (request.query == nil ? "/v2/feed" : "/v2/search") + "?page=\(page)"
        let headers = "Accept: application/json\nAccept-Language: \(locale)"
        return InputStage(checkpoints: [
            Checkpoint("validate", ["ok"]),
            Checkpoint("resolveSettings", ["pageSize=\(size)", "locale=\(locale)", "timeout=30"]),
            Checkpoint("buildRequest", [target, headers, body])
        ], wire: FeedWire.encode(target: target, headers: headers, body: body))
    }

    public func handleOutput(_ response: [UInt8], for request: FeedRequest) -> OutputStage<FeedPage> {
        let reply = FeedReply(response)
        return OutputStage(
            checkpoints: [Checkpoint("decode", ["items=\(reply.items)", "next=\(reply.next ?? "<none>")"])],
            effects: ["impression:\(reply.items)"],
            value: FeedPage(items: reply.items, next: reply.next)
        )
    }
}

/// The rewrite (think: the new async/await client an agent drafted). It's hand-written
/// here, with each flag simulating a bug of the kind agent-written ports introduce, or a
/// deliberate change, so the demo can replay the same traffic against successive builds.
public struct CandidateFeedPath: MigrationPath {
    public typealias Response = FeedPage
    public struct Changes: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// Bug A when missing: locale written as `en_US` (Foundation-style) not `en-US`.
        public static let fixLocale = Changes(rawValue: 1 << 0)
        /// Bug B when missing: non-ASCII written as raw UTF-8, where legacy writes `\uXXXX`.
        public static let fixEscaping = Changes(rawValue: 1 << 1)
        /// Bug C when missing: a `null` next cursor decoded as an empty string.
        public static let fixNullCursor = Changes(rawValue: 1 << 2)
        /// Deliberate change: the new client identifies itself with an `X-Client` header.
        public static let addClientHeader = Changes(rawValue: 1 << 3)
        /// Bug D when missing: `/` written as `\/`, as `JSONSerialization` does.
        public static let fixSlashEscaping = Changes(rawValue: 1 << 4)
    }

    public let changes: Changes
    public init(_ changes: Changes) { self.changes = changes }

    public func buildInput(for request: FeedRequest) -> InputStage {
        if let size = request.pageSize, !(1...200).contains(size) {
            return InputStage(checkpoints: [Checkpoint("validate", ["rejected:400 page_size"])], wire: nil)
        }
        let size = min(request.pageSize ?? 20, 100)
        let page = request.page ?? 1
        let locale = changes.contains(.fixLocale) ? "en-US" : "en_US"
        var headers = "Accept: application/json\nAccept-Language: \(locale)"
        if changes.contains(.addClientHeader) { headers += "\nX-Client: ios-async/2" }
        let body = FeedJSON.body(query: request.query, page: page, size: size,
                                 escapeNonASCII: changes.contains(.fixEscaping),
                                 escapeSlash: !changes.contains(.fixSlashEscaping))
        let target = (request.query == nil ? "/v2/feed" : "/v2/search") + "?page=\(page)"
        return InputStage(checkpoints: [
            Checkpoint("validate", ["ok"]),
            Checkpoint("resolveSettings", ["pageSize=\(size)", "locale=\(locale)", "timeout=30"]),
            Checkpoint("buildRequest", [target, headers, body])
        ], wire: FeedWire.encode(target: target, headers: headers, body: body))
    }

    public func handleOutput(_ response: [UInt8], for request: FeedRequest) -> OutputStage<FeedPage> {
        let reply = FeedReply(response)
        let next = reply.next ?? (changes.contains(.fixNullCursor) ? nil : "")
        return OutputStage(
            checkpoints: [Checkpoint("decode", ["items=\(reply.items)", "next=\(next ?? "<none>")"])],
            effects: ["impression:\(reply.items)"],
            value: FeedPage(items: reply.items, next: next)
        )
    }
}

/// The candidate builds the demo replays, in order.
public enum CandidateBuild: Int, CaseIterable, Sendable {
    case one = 1, two, three, four

    public var changes: CandidateFeedPath.Changes {
        switch self {
        case .one: []
        case .two: [.fixLocale]
        case .three: [.fixLocale, .fixEscaping]
        case .four: [.fixLocale, .fixEscaping, .fixNullCursor, .addClientHeader]
        }
    }

    public var note: String {
        switch self {
        case .one: "first simulated build"
        case .two: "fixes the locale (A)"
        case .three: "fixes non-ASCII escaping (B)"
        case .four: "fixes the null cursor (C), adds X-Client on purpose"
        }
    }
}

/// The bytes on the wire: request target, headers, a blank line, then the JSON body.
enum FeedWire {
    static func encode(target: String, headers: String, body: String) -> [UInt8] {
        Array("POST \(target)\n\(headers)\n\n\(body)".utf8)
    }

    /// The JSON body: everything after the first blank line.
    static func body(of wire: [UInt8]) -> String {
        let newline = UInt8(ascii: "\n")
        for index in wire.indices.dropLast() where wire[index] == newline && wire[index + 1] == newline {
            return String(decoding: wire[(index + 2)...], as: UTF8.self)
        }
        return ""
    }
}

enum FeedJSON {
    static func body(query: String?, page: Int, size: Int, escapeNonASCII: Bool, escapeSlash: Bool) -> String {
        let tail = "\"page\":\(page),\"size\":\(size)}"
        guard let query else { return "{" + tail }
        return "{\"q\":\"" + escape(query, nonASCII: escapeNonASCII, slash: escapeSlash) + "\"," + tail
    }

    static func escape(_ text: String, nonASCII: Bool, slash: Bool) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "/": out += slash ? "\\/" : "/"
            default:
                if scalar.value < 0x20 {
                    out += unicodeEscape(UInt16(scalar.value))
                } else if scalar.isASCII || !nonASCII {
                    out.unicodeScalars.append(scalar)
                } else {
                    for unit in String(scalar).utf16 { out += unicodeEscape(unit) }
                }
            }
        }
        return out
    }

    private static func unicodeEscape(_ unit: UInt16) -> String {
        let hex = String(unit, radix: 16)
        return "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
    }
}

/// Parses the fake backend's `items=N;next=X` reply. `next=null` becomes `nil`.
struct FeedReply {
    let items: Int
    let next: String?

    init(_ bytes: [UInt8]) {
        var items = 0
        var next: String?
        for field in String(decoding: bytes, as: UTF8.self).split(separator: ";") {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let value = String(pair[1])
            switch pair[0] {
            case "items": items = Int(value) ?? 0
            case "next": next = value == "null" ? nil : value
            default: break
            }
        }
        self.items = items
        self.next = next
    }
}
