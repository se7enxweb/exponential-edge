// SPDX-License-Identifier: GPL-2.0-or-later

import Crypto
import Foundation

public struct HeaderField: Codable, Sendable, Equatable {
    public var name: String
    public var value: String

    public init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

/// A response as the caches keep it, with what decides its freshness.
public struct CachedResponse: Codable, Sendable, Equatable {
    public var status: Int
    public var headers: [HeaderField]
    public var body: Data
    public var etag: String
    /// Site-relative cache tags (`c57`, `l2`, `p2`, `pl2`, `dq`).
    public var tags: [String]
    public var storedAt: Date
    /// Seconds; nil means no limit (static pages wait for the webhook).
    public var ttl: Double?
    public var staleWhileRevalidate: Double?
    public var staleIfError: Double?
    public var browserMaxAge: Int
    /// Set by a soft purge: served once more while a new one is made.
    public var invalidated: Bool

    public init(status: Int, headers: [HeaderField], body: Data, tags: [String], policy: CachePolicy, storedAt: Date = Date()) {
        self.status = status
        self.headers = headers
        self.body = body
        etag = CachedResponse.etag(for: body)
        self.tags = tags
        self.storedAt = storedAt
        ttl = policy.ttl.isFinite ? policy.ttl : nil
        staleWhileRevalidate = policy.staleWhileRevalidate.isFinite ? policy.staleWhileRevalidate : nil
        staleIfError = policy.staleIfError.isFinite ? policy.staleIfError : nil
        browserMaxAge = policy.browserMaxAge
        invalidated = false
    }

    /// A strong validator: the start of the body's SHA-256.
    public static func etag(for body: Data) -> String {
        let digest = SHA256.hash(data: body)
        return "\"" + digest.prefix(16).map { String(format: "%02x", $0) }.joined() + "\""
    }

    public enum Freshness: Sendable, Equatable {
        /// Serve it.
        case fresh
        /// Serve it and make a new one in the background.
        case stale
        /// Make a new one first; it may still stand in if that fails (`usableOnError`).
        case expired
    }

    public func freshness(now: Date = Date()) -> Freshness {
        let age = now.timeIntervalSince(storedAt)
        if invalidated {
            return .stale
        }
        guard let ttl else { return .fresh }
        if age < ttl { return .fresh }
        guard let swr = staleWhileRevalidate else { return .stale }
        return age < ttl + swr ? .stale : .expired
    }

    public func usableOnError(now: Date = Date()) -> Bool {
        guard let ttl, let sie = staleIfError else { return true }
        return now.timeIntervalSince(storedAt) < ttl + sie
    }

    /// Seconds after which no rule can use it any more (for the expiry of shared cache keys); nil for never.
    public var lifetime: Double? {
        guard let ttl else { return nil }
        guard let swr = staleWhileRevalidate, let sie = staleIfError else { return nil }
        return ttl + max(swr, sie)
    }

    public var size: Int { body.count + headers.reduce(0) { $0 + $1.name.count + $1.value.count } + 256 }
}

/// A response cache. Keys start with `<site>|`; tags are passed site-relative together with the site.
public protocol ResponseStore: Sendable {
    func get(_ key: String) async -> CachedResponse?
    func set(_ key: String, _ value: CachedResponse) async
    /// Purges every entry of `site` that has one of `tags`; soft marks them stale, hard drops them. Returns the count.
    func invalidate(site: String, tags: Set<String>, hard: Bool) async -> Int
    /// Purges every entry of `site`.
    func invalidateAll(site: String, hard: Bool) async -> Int
    func remove(_ key: String) async
    var count: Int { get async }
}

/// The in-memory cache: least recently used entries go first when either limit is reached.
public actor MemoryResponseStore: ResponseStore {
    struct Slot {
        var value: CachedResponse
        var tick: UInt64
        var expires: Date?
    }

    private var entries: [String: Slot] = [:]
    private var tagIndex: [String: Set<String>] = [:]
    private var bytes = 0
    private var tick: UInt64 = 0
    let maxEntries: Int
    let maxBytes: Int
    /// With a shared cache behind it, entries live here only this long (another instance may have purged them).
    let maxLifetime: Double?

    public init(maxEntries: Int, maxBytes: Int, maxLifetime: Double? = nil) {
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(1024, maxBytes)
        self.maxLifetime = maxLifetime
    }

    static func site(of key: String) -> String {
        String(key.prefix { $0 != "|" })
    }

    public var count: Int { entries.count }

    public func get(_ key: String) -> CachedResponse? {
        guard var slot = entries[key] else { return nil }
        if let expires = slot.expires, expires < Date() {
            drop(key)
            return nil
        }
        tick &+= 1
        slot.tick = tick
        entries[key] = slot
        return slot.value
    }

    public func set(_ key: String, _ value: CachedResponse) {
        drop(key)
        tick &+= 1
        var expires: Date?
        if let lifetime = value.lifetime { expires = value.storedAt.addingTimeInterval(lifetime) }
        if let maxLifetime {
            let cap = Date().addingTimeInterval(maxLifetime)
            expires = min(expires ?? cap, cap)
        }
        entries[key] = Slot(value: value, tick: tick, expires: expires)
        bytes += value.size
        let site = MemoryResponseStore.site(of: key)
        for tag in value.tags {
            tagIndex[site + ":" + tag, default: []].insert(key)
        }
        evictIfNeeded()
    }

    public func remove(_ key: String) {
        drop(key)
    }

    private func drop(_ key: String) {
        guard let old = entries.removeValue(forKey: key) else { return }
        bytes -= old.value.size
        let site = MemoryResponseStore.site(of: key)
        for tag in old.value.tags {
            let full = site + ":" + tag
            tagIndex[full]?.remove(key)
            if tagIndex[full]?.isEmpty == true { tagIndex[full] = nil }
        }
    }

    private func evictIfNeeded() {
        guard entries.count > maxEntries || bytes > maxBytes else { return }
        // Drop the least recently used tenth (at least one) in one pass.
        let victims = entries.sorted { $0.value.tick < $1.value.tick }
        var index = 0
        let target = max(1, entries.count / 10)
        while index < victims.count, entries.count > maxEntries || bytes > maxBytes || index < target {
            drop(victims[index].key)
            index += 1
        }
    }

    public func invalidate(site: String, tags: Set<String>, hard: Bool) -> Int {
        var keys = Set<String>()
        for tag in tags {
            keys.formUnion(tagIndex[site + ":" + tag] ?? [])
        }
        return purge(keys, hard: hard)
    }

    public func invalidateAll(site: String, hard: Bool) -> Int {
        let keys = Set(entries.keys.filter { $0.hasPrefix(site + "|") })
        return purge(keys, hard: hard)
    }

    private func purge(_ keys: Set<String>, hard: Bool) -> Int {
        for key in keys {
            if hard {
                drop(key)
            } else {
                entries[key]?.value.invalidated = true
            }
        }
        return keys.count
    }
}

/// Memory in front of a shared store (Valkey/Redis): reads fill the memory, writes and purges go to both.
public struct TieredResponseStore: ResponseStore {
    public let memory: MemoryResponseStore
    public let shared: any ResponseStore

    public init(memory: MemoryResponseStore, shared: any ResponseStore) {
        self.memory = memory
        self.shared = shared
    }

    public func get(_ key: String) async -> CachedResponse? {
        if let hit = await memory.get(key) { return hit }
        guard let hit = await shared.get(key) else { return nil }
        await memory.set(key, hit)
        return hit
    }

    public func set(_ key: String, _ value: CachedResponse) async {
        await memory.set(key, value)
        await shared.set(key, value)
    }

    public func invalidate(site: String, tags: Set<String>, hard: Bool) async -> Int {
        let local = await memory.invalidate(site: site, tags: tags, hard: hard)
        let remote = await shared.invalidate(site: site, tags: tags, hard: hard)
        return max(local, remote)
    }

    public func invalidateAll(site: String, hard: Bool) async -> Int {
        let local = await memory.invalidateAll(site: site, hard: hard)
        let remote = await shared.invalidateAll(site: site, hard: hard)
        return max(local, remote)
    }

    public func remove(_ key: String) async {
        await memory.remove(key)
        await shared.remove(key)
    }

    public var count: Int {
        get async { await shared.count }
    }
}
