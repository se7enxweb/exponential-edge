// SPDX-License-Identifier: GPL-2.0-or-later

import Crypto
import Foundation

/// The kernel's signed webhooks: `X-Exponential-Timestamp`, `X-Exponential-Signature` (`sha256=<hex>`, the HMAC-SHA-256
/// of `<timestamp>.<raw body>`, two comma-separated during a secret rotation) and `X-Exponential-Delivery`.
public enum WebhookSignature {
    public enum Verdict: Equatable, Sendable {
        case ok
        case missing
        case staleTimestamp
        case badSignature

        public var reason: String {
            switch self {
            case .ok: return "ok"
            case .missing: return "missing"
            case .staleTimestamp: return "stale_timestamp"
            case .badSignature: return "bad_signature"
            }
        }
    }

    public static func sign(secret: String, timestamp: String, body: Data) -> String {
        var message = Data(timestamp.utf8)
        message.append(UInt8(ascii: "."))
        message.append(body)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(secret.utf8)))
        return "sha256=" + mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(secret: String, timestamp: String?, signature: String?, body: Data, tolerance: Double = 300, now: Date = Date()) -> Verdict {
        guard !secret.isEmpty, let timestamp, !timestamp.isEmpty, let signature, !signature.isEmpty else { return .missing }
        guard timestamp.allSatisfy(\.isASCIIDigit), let seconds = Double(timestamp) else { return .staleTimestamp }
        guard abs(now.timeIntervalSince1970 - seconds) <= tolerance else { return .staleTimestamp }
        let expected = Array(sign(secret: secret, timestamp: timestamp, body: body).utf8)
        var match = false
        for given in signature.split(separator: ",") {
            let candidate = Array(given.trimmingCharacters(in: .whitespaces).lowercased().utf8)
            if constantTimeEqual(expected, candidate) { match = true }
        }
        return match ? .ok : .badSignature
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// `data.contentEvent` of a webhook body (`Payload=event`).
public struct ContentEvent: Codable, Sendable, Equatable {
    public var id: String
    public var event: String
    public var time: String?
    public var objectId: Int?
    public var remoteId: String?
    public var classIdentifier: String?
    public var language: String?
    public var nodeIds: [Int]?
    public var mainNodeId: Int?
    public var parentNodeIds: [Int]?
    public var oldParentNodeId: Int?
    public var newParentNodeId: Int?
    public var objectIds: [Int]?
    public var pathStrings: [String]?
    public var purgeTags: [String]?

    public init(id: String, event: String, objectId: Int? = nil, nodeIds: [Int]? = nil, mainNodeId: Int? = nil, parentNodeIds: [Int]? = nil, pathStrings: [String]? = nil) {
        self.id = id
        self.event = event
        self.objectId = objectId
        self.nodeIds = nodeIds
        self.mainNodeId = mainNodeId
        self.parentNodeIds = parentNodeIds
        self.pathStrings = pathStrings
    }

    struct Envelope: Decodable {
        struct DataPart: Decodable { let contentEvent: ContentEvent }
        let data: DataPart
    }

    /// The event of a webhook body, or nil when it is not one.
    public static func parse(_ body: Data) -> ContentEvent? {
        try? JSONDecoder().decode(Envelope.self, from: body).data.contentEvent
    }
}

/// The cache tags an event purges: the same rules as the kernel's SDKs (`c<object>`, `l<node>`, `pl`/`l`/`p` of
/// parents, `p` of every node on the paths, `dq` for content changes, `ez-all` for `clear`, nothing for `ping`).
public enum CacheTags {
    static let contentKinds: Set<String> = ["publish", "update", "trash", "delete", "move", "hide", "reveal", "mutation"]
    public static let all = "ez-all"

    /// `^[a-z-]+[0-9]*$`: letters or dashes, then digits.
    public static func isValid(_ tag: String) -> Bool {
        let bytes = Array(tag.utf8)
        var index = 0
        while index < bytes.count, (bytes[index] >= 97 && bytes[index] <= 122) || bytes[index] == 45 { index += 1 }
        guard index > 0 else { return false }
        while index < bytes.count, bytes[index] >= 48 && bytes[index] <= 57 { index += 1 }
        return index == bytes.count
    }

    public static func forEvent(_ event: ContentEvent) -> [String] {
        if event.event == "clear" { return [all] }
        if event.event == "ping" { return [] }
        var tags: [String] = []
        func add(_ tag: String) { if !tags.contains(tag) { tags.append(tag) } }
        for tag in event.purgeTags ?? [] where isValid(tag) { add(tag) }
        for id in [event.objectId].compactMap({ $0 }) + (event.objectIds ?? []) where id > 0 { add("c\(id)") }
        for node in (event.nodeIds ?? []) + [event.mainNodeId].compactMap({ $0 }) where node > 0 { add("l\(node)") }
        let parents = (event.parentNodeIds ?? []) + [event.oldParentNodeId, event.newParentNodeId].compactMap { $0 }
        for parent in parents where parent > 0 {
            add("pl\(parent)")
            add("l\(parent)")
            add("p\(parent)")
        }
        for path in event.pathStrings ?? [] {
            for part in path.split(separator: "/") {
                if let number = Int(part), number > 1 { add("p\(number)") }
            }
        }
        if contentKinds.contains(event.event) { add("dq") }
        return tags
    }

    /// The tags of a page showing `content` (and its children when `listing`).
    public static func forPage(contentId: Int, locationId: Int, pathString: String, listing: Bool) -> [String] {
        var tags = ["c\(contentId)", "l\(locationId)"]
        for part in pathString.split(separator: "/") {
            if let number = Int(part), number > 1, !tags.contains("p\(number)") { tags.append("p\(number)") }
        }
        if listing { tags.append("pl\(locationId)") }
        return tags
    }
}

/// Delivery ids already handled, so a repeated delivery is answered without purging again (bounded, per instance).
public actor DeliveryLog {
    private var seen: [String] = []
    private var set: Set<String> = []
    let capacity: Int

    public init(capacity: Int = 2048) { self.capacity = capacity }

    public func contains(_ id: String) -> Bool { set.contains(id) }

    public func remember(_ id: String) {
        guard set.insert(id).inserted else { return }
        seen.append(id)
        if seen.count > capacity {
            set.remove(seen.removeFirst())
        }
    }
}
