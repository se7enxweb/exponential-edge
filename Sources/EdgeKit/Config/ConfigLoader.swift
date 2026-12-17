// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

public struct ConfigError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Reads `edge.json` and checks it before an instance uses it (a reload that fails the checks keeps the old one).
public enum ConfigLoader {
    public static func load(path: String) throws -> EdgeConfig {
        let url = URL(fileURLWithPath: path)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ConfigError("cannot read \(path): \(error.localizedDescription)")
        }
        return try decode(data, baseDirectory: url.deletingLastPathComponent().path)
    }

    /// Decodes and validates; relative directories are made absolute against `baseDirectory`.
    public static func decode(_ data: Data, baseDirectory: String) throws -> EdgeConfig {
        var config: EdgeConfig
        do {
            config = try JSONDecoder().decode(EdgeConfig.self, from: data)
        } catch let error as DecodingError {
            throw ConfigError("edge.json: \(describe(error))")
        }
        config.server.dataDirectory = absolute(config.server.dataDirectory, base: baseDirectory)
        for index in config.sites.indices {
            let id = config.sites[index].id
            config.sites[index].templates = absolute(config.sites[index].templates ?? "sites/\(id)/templates", base: baseDirectory)
            if let pub = config.sites[index].publicDirectory {
                config.sites[index].publicDirectory = absolute(pub, base: baseDirectory)
            }
        }
        try validate(config)
        return config
    }

    public static func validate(_ config: EdgeConfig) throws {
        guard !config.sites.isEmpty else { throw ConfigError("no sites: add at least one entry to `sites`") }
        var ids = Set<String>()
        var hosts = [String: String]()
        for site in config.sites {
            guard site.id.range(of: "^[a-z0-9][a-z0-9_-]{0,62}$", options: .regularExpression) != nil else {
                throw ConfigError("site id `\(site.id)`: lowercase letters, digits, `-` and `_` only")
            }
            guard ids.insert(site.id).inserted else { throw ConfigError("site id `\(site.id)` is used twice") }
            for host in site.hosts.map({ $0.lowercased() }) {
                if let other = hosts[host] { throw ConfigError("host `\(host)` belongs to `\(other)` and `\(site.id)`") }
                hosts[host] = site.id
            }
            for node in site.backend.nodes {
                guard let url = URL(string: node.url), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else {
                    throw ConfigError("site `\(site.id)`: backend `\(node.url)` is not an http(s) URL")
                }
            }
            guard site.backend.nodes.contains(where: { $0.weight > 0 }) else {
                throw ConfigError("site `\(site.id)`: every backend node has weight 0")
            }
            guard site.backend.maxAttempts >= 1 else { throw ConfigError("site `\(site.id)`: backend.maxAttempts is at least 1") }
            for route in site.routes {
                guard route.path.hasPrefix("/") else { throw ConfigError("site `\(site.id)`: route `\(route.path)` does not start with /") }
                if route.mode == .api, route.api == nil {
                    throw ConfigError("site `\(site.id)`: API route `\(route.path)` needs `api.operation`")
                }
                if route.path.hasPrefix("/_edge/") {
                    throw ConfigError("site `\(site.id)`: `/_edge/` is reserved for the Edge's own routes")
                }
            }
            for language in site.languages where !language.prefix.isEmpty {
                guard language.prefix.hasPrefix("/"), !language.prefix.hasSuffix("/") else {
                    throw ConfigError("site `\(site.id)`: language prefix `\(language.prefix)` is `/xx` (or empty for the root)")
                }
            }
            if let webhook = site.webhook, webhook.resolvedSecret == nil {
                throw ConfigError("site `\(site.id)`: the webhook has no secret (set `secret` or the variable `secretEnv` names)")
            }
            if let limit = site.rateLimit, limit.requestsPerMinute <= 0 || limit.burst < 1 {
                throw ConfigError("site `\(site.id)`: rateLimit needs requestsPerMinute > 0 and burst >= 1")
            }
        }
        if (config.server.tlsCertificate == nil) != (config.server.tlsPrivateKey == nil) {
            throw ConfigError("server: TLS needs both tlsCertificate and tlsPrivateKey")
        }
    }

    static func absolute(_ path: String, base: String) -> String {
        if path.hasPrefix("/") { return path }
        return URL(fileURLWithPath: base).appendingPathComponent(path).standardizedFileURL.path
    }

    static func describe(_ error: DecodingError) -> String {
        func at(_ path: [any CodingKey]) -> String {
            path.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        }
        switch error {
        case let .keyNotFound(key, context): return "missing `\(key.stringValue)` at \(at(context.codingPath))"
        case let .typeMismatch(_, context): return "wrong type at \(at(context.codingPath)): \(context.debugDescription)"
        case let .valueNotFound(_, context): return "missing value at \(at(context.codingPath))"
        case let .dataCorrupted(context): return "\(context.debugDescription) at \(at(context.codingPath))"
        @unknown default: return "\(error)"
        }
    }
}
