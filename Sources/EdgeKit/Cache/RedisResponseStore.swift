// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@preconcurrency import Redis
import Vapor

/// The shared response cache on Valkey or Redis: one key per response (JSON), one set per tag, one set per site for
/// purging everything. Keys expire when no rule can use them any more. Errors are logged and count as a miss, so a
/// cache outage slows the site down but does not take it down.
public struct RedisResponseStore: ResponseStore, @unchecked Sendable {
    let client: any RedisClient
    let prefix: String
    let logger: Logger

    public init(client: any RedisClient, prefix: String, logger: Logger) {
        self.client = client
        self.prefix = prefix
        self.logger = logger
    }

    func entryKey(_ key: String) -> String { prefix + "r:" + key }
    func tagKey(site: String, tag: String) -> String { prefix + "t:" + site + ":" + tag }
    func siteKey(_ site: String) -> String { prefix + "s:" + site }

    func run(_ command: String, _ arguments: [String]) async throws -> RESPValue {
        try await client.send(command: command, with: arguments.map { RESPValue(from: $0) }).get()
    }

    public func get(_ key: String) async -> CachedResponse? {
        do {
            let value = try await run("GET", [entryKey(key)])
            guard let text = value.string, let data = text.data(using: .utf8) else { return nil }
            return try JSONDecoder.edge.decode(CachedResponse.self, from: data)
        } catch {
            logger.warning("shared cache read failed: \(error)")
            return nil
        }
    }

    public func set(_ key: String, _ value: CachedResponse) async {
        do {
            let json = String(decoding: try JSONEncoder.edge.encode(value), as: UTF8.self)
            let site = MemoryResponseStore.site(of: key)
            if let lifetime = value.lifetime {
                let seconds = String(max(1, Int(lifetime.rounded(.up))))
                _ = try await run("SET", [entryKey(key), json, "EX", seconds])
            } else {
                _ = try await run("SET", [entryKey(key), json])
            }
            for set in value.tags.map({ tagKey(site: site, tag: $0) }) + [siteKey(site)] {
                _ = try await run("SADD", [set, key])
            }
        } catch {
            logger.warning("shared cache write failed: \(error)")
        }
    }

    public func remove(_ key: String) async {
        _ = try? await run("DEL", [entryKey(key)])
    }

    public func invalidate(site: String, tags: Set<String>, hard: Bool) async -> Int {
        var keys = Set<String>()
        for tag in tags {
            keys.formUnion(await members(tagKey(site: site, tag: tag)))
        }
        return await purge(keys, hard: hard)
    }

    public func invalidateAll(site: String, hard: Bool) async -> Int {
        await purge(Set(await members(siteKey(site))), hard: hard)
    }

    public var count: Int {
        get async {
            (try? await run("DBSIZE", []).int) ?? 0
        }
    }

    private func members(_ set: String) async -> [String] {
        do {
            return try await run("SMEMBERS", [set]).array?.compactMap(\.string) ?? []
        } catch {
            logger.warning("shared cache tag read failed: \(error)")
            return []
        }
    }

    private func purge(_ keys: Set<String>, hard: Bool) async -> Int {
        var count = 0
        for key in keys {
            if hard {
                _ = try? await run("DEL", [entryKey(key)])
                count += 1
            } else if var entry = await get(key) {
                entry.invalidated = true
                if let json = try? JSONEncoder.edge.encode(entry) {
                    _ = try? await run("SET", [entryKey(key), String(decoding: json, as: UTF8.self), "KEEPTTL"])
                }
                count += 1
            }
        }
        return count
    }
}

extension JSONEncoder {
    static var edge: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var edge: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
