// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Static pre-renders on disk: `<root>/<site>/<path>/index.html`, its metadata (tags, ETag, time) next to it as
/// `index.html.json`, and optionally a Brotli copy `index.html.br` that `exp-edge build --brotli` writes. The files are
/// plain, so a build can be copied to another instance, a CDN or any web server.
public actor StaticStore: ResponseStore {
    struct Meta: Codable {
        var status: Int
        var headers: [HeaderField]
        var etag: String
        var tags: [String]
        var storedAt: Date
        var ttl: Double?
        var browserMaxAge: Int
        var invalidated: Bool
    }

    public let root: String
    private var index: [String: Meta] = [:]

    public init(root: String) {
        self.root = root
        index = StaticStore.scan(root: root)
    }

    /// The file of a key `<site>|<path>`; nil for a path that could leave the directory.
    nonisolated func file(for key: String) -> String? {
        let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let site = String(parts[0])
        var path = String(parts[1])
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        let segments = path.split(separator: "/").map(String.init)
        for segment in [site] + segments {
            if segment.isEmpty || segment == "." || segment == ".." || segment.contains("\0") || segment.contains("\\") || segment.hasPrefix(".") {
                return nil
            }
        }
        return ([root, site] + segments + ["index.html"]).joined(separator: "/")
    }

    static func scan(root: String) -> [String: Meta] {
        var found: [String: Meta] = [:]
        let fm = FileManager.default
        guard let sites = try? fm.contentsOfDirectory(atPath: root) else { return found }
        for site in sites {
            let base = root + "/" + site
            guard let walker = fm.enumerator(atPath: base) else { continue }
            while let relative = walker.nextObject() as? String {
                guard relative == "index.html.json" || relative.hasSuffix("/index.html.json") else { continue }
                guard let data = fm.contents(atPath: base + "/" + relative), let meta = try? JSONDecoder.edge.decode(Meta.self, from: data) else { continue }
                let dir = String(relative.dropLast("index.html.json".count))
                var path = "/" + dir
                while path.count > 1, path.hasSuffix("/") { path.removeLast() }
                found[site + "|" + path] = meta
            }
        }
        return found
    }

    public var count: Int { index.count }

    public func keys(site: String) -> [String] {
        index.keys.filter { $0.hasPrefix(site + "|") }.sorted()
    }

    public func keys(site: String, tags: Set<String>) -> [String] {
        index.filter { $0.key.hasPrefix(site + "|") && !tags.isDisjoint(with: $0.value.tags) }.map(\.key).sorted()
    }

    public func get(_ key: String) -> CachedResponse? {
        let key = StaticStore.normalize(key)
        guard let meta = index[key], let file = file(for: key), let body = FileManager.default.contents(atPath: file) else { return nil }
        var policy = CachePolicy.staticPage
        if let ttl = meta.ttl { policy.ttl = ttl }
        policy.browserMaxAge = meta.browserMaxAge
        var entry = CachedResponse(status: meta.status, headers: meta.headers, body: body, tags: meta.tags, policy: policy, storedAt: meta.storedAt)
        entry.etag = meta.etag
        entry.invalidated = meta.invalidated
        return entry
    }

    /// The Brotli copy of a page, when the build made one.
    public func brotli(_ key: String) -> Data? {
        guard let file = file(for: StaticStore.normalize(key)) else { return nil }
        return FileManager.default.contents(atPath: file + ".br")
    }

    public func set(_ key: String, _ value: CachedResponse) {
        let key = StaticStore.normalize(key)
        guard let file = file(for: key) else { return }
        let meta = Meta(status: value.status, headers: value.headers, etag: value.etag, tags: value.tags, storedAt: value.storedAt, ttl: value.ttl, browserMaxAge: value.browserMaxAge, invalidated: false)
        do {
            let dir = (file as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try value.body.write(to: URL(fileURLWithPath: file), options: .atomic)
            try JSONEncoder.edge.encode(meta).write(to: URL(fileURLWithPath: file + ".json"), options: .atomic)
            // A Brotli copy of the old page would be served in place of the new one.
            if FileManager.default.fileExists(atPath: file + ".br") {
                try? FileManager.default.removeItem(atPath: file + ".br")
            }
            index[key] = meta
        } catch {
            // Disk trouble: the page is still served from the response cache and rendered again later.
        }
    }

    public func remove(_ key: String) {
        index[StaticStore.normalize(key)] = nil
    }

    public func invalidate(site: String, tags: Set<String>, hard: Bool) -> Int {
        let keys = keys(site: site, tags: tags)
        for key in keys { mark(key) }
        return keys.count
    }

    public func invalidateAll(site: String, hard: Bool) -> Int {
        let keys = keys(site: site)
        for key in keys { mark(key) }
        return keys.count
    }

    private func mark(_ key: String) {
        guard var meta = index[key], let file = file(for: key) else { return }
        meta.invalidated = true
        index[key] = meta
        try? JSONEncoder.edge.encode(meta).write(to: URL(fileURLWithPath: file + ".json"), options: .atomic)
    }

    static func normalize(_ key: String) -> String {
        var key = key
        if let query = key.firstIndex(of: "?") { key = String(key[..<query]) }
        while key.hasSuffix("/"), !key.hasSuffix("|/") { key.removeLast() }
        return key
    }
}
