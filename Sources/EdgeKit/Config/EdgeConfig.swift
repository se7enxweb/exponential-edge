// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

extension KeyedDecodingContainer {
    /// The value of `key`, or `fallback` when the key is missing or null.
    func value<T: Decodable>(_ key: Key, _ fallback: @autoclosure () -> T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback()
    }
}

/// The whole configuration of one Edge instance: the server, the shared caches, metrics and the sites it serves.
/// Read from a JSON file (`edge.json`); every key except `sites` has a default.
public struct EdgeConfig: Codable, Sendable, Equatable {
    public var server: ServerConfig
    public var cache: CacheConfig
    public var metrics: MetricsConfig
    public var sites: [SiteConfig]

    public init(server: ServerConfig = .init(), cache: CacheConfig = .init(), metrics: MetricsConfig = .init(), sites: [SiteConfig]) {
        self.server = server
        self.cache = cache
        self.metrics = metrics
        self.sites = sites
    }

    enum CodingKeys: String, CodingKey { case server, cache, metrics, sites }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = try c.value(.server, ServerConfig())
        cache = try c.value(.cache, CacheConfig())
        metrics = try c.value(.metrics, MetricsConfig())
        sites = try c.decode([SiteConfig].self, forKey: .sites)
    }
}

public struct ServerConfig: Codable, Sendable, Equatable {
    /// Address and port to listen on (the command line `--hostname` / `--port` of `serve` win).
    public var hostname: String
    public var port: Int
    /// A PEM certificate chain and private key: with both, the server speaks TLS, and HTTP/2 when `http2` is on.
    public var tlsCertificate: String?
    public var tlsPrivateKey: String?
    public var http2: Bool
    /// gzip/deflate of responses (text, JSON, SVG); pre-compressed Brotli files of static pages are served as they are.
    public var compression: Bool
    public var accessLog: Bool
    /// Where static pre-renders are kept (`<dataDirectory>/static/<site>/...`).
    public var dataDirectory: String
    /// Trust `X-Forwarded-For` / `X-Forwarded-Proto` (only behind a proxy you run).
    public var trustForwardedHeaders: Bool
    /// The bearer token of `POST /_edge/admin/reload`; the route is off without one. `adminTokenEnv` names an
    /// environment variable to read it from instead.
    public var adminToken: String?
    public var adminTokenEnv: String?

    public init() {
        hostname = "0.0.0.0"
        port = 8080
        tlsCertificate = nil
        tlsPrivateKey = nil
        http2 = true
        compression = true
        accessLog = true
        dataDirectory = "var"
        trustForwardedHeaders = false
        adminToken = nil
        adminTokenEnv = nil
    }

    enum CodingKeys: String, CodingKey {
        case hostname, port, tlsCertificate, tlsPrivateKey, http2, compression, accessLog, dataDirectory
        case trustForwardedHeaders, adminToken, adminTokenEnv
    }

    public init(from decoder: any Decoder) throws {
        let d = ServerConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostname = try c.value(.hostname, d.hostname)
        port = try c.value(.port, d.port)
        tlsCertificate = try c.decodeIfPresent(String.self, forKey: .tlsCertificate)
        tlsPrivateKey = try c.decodeIfPresent(String.self, forKey: .tlsPrivateKey)
        http2 = try c.value(.http2, d.http2)
        compression = try c.value(.compression, d.compression)
        accessLog = try c.value(.accessLog, d.accessLog)
        dataDirectory = try c.value(.dataDirectory, d.dataDirectory)
        trustForwardedHeaders = try c.value(.trustForwardedHeaders, d.trustForwardedHeaders)
        adminToken = try c.decodeIfPresent(String.self, forKey: .adminToken)
        adminTokenEnv = try c.decodeIfPresent(String.self, forKey: .adminTokenEnv)
    }

    /// The admin token, from the file or the environment.
    public var resolvedAdminToken: String? {
        if let adminToken, !adminToken.isEmpty { return adminToken }
        if let name = adminTokenEnv, let value = ProcessInfo.processInfo.environment[name], !value.isEmpty { return value }
        return nil
    }
}

public struct CacheConfig: Codable, Sendable, Equatable {
    /// The in-memory response cache: at most this many entries and bytes (least recently used go first).
    public var memoryMaxEntries: Int
    public var memoryMaxBytes: Int
    /// A Valkey or Redis server (`redis://host:6379`) shared by every Edge instance; `redisURLEnv` names an
    /// environment variable to read it from. Without one the cache is per instance.
    public var redisURL: String?
    public var redisURLEnv: String?
    public var redisKeyPrefix: String
    /// Bodies above this size are served but not cached.
    public var maxBodyBytes: Int

    public init() {
        memoryMaxEntries = 10_000
        memoryMaxBytes = 256 * 1024 * 1024
        redisURL = nil
        redisURLEnv = "EXP_EDGE_REDIS_URL"
        redisKeyPrefix = "exp-edge:"
        maxBodyBytes = 8 * 1024 * 1024
    }

    enum CodingKeys: String, CodingKey { case memoryMaxEntries, memoryMaxBytes, redisURL, redisURLEnv, redisKeyPrefix, maxBodyBytes }

    public init(from decoder: any Decoder) throws {
        let d = CacheConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memoryMaxEntries = try c.value(.memoryMaxEntries, d.memoryMaxEntries)
        memoryMaxBytes = try c.value(.memoryMaxBytes, d.memoryMaxBytes)
        redisURL = try c.decodeIfPresent(String.self, forKey: .redisURL)
        redisURLEnv = try c.value(.redisURLEnv, d.redisURLEnv)
        redisKeyPrefix = try c.value(.redisKeyPrefix, d.redisKeyPrefix)
        maxBodyBytes = try c.value(.maxBodyBytes, d.maxBodyBytes)
    }

    public var resolvedRedisURL: String? {
        if let redisURL, !redisURL.isEmpty { return redisURL }
        if let name = redisURLEnv, let value = ProcessInfo.processInfo.environment[name], !value.isEmpty { return value }
        return nil
    }
}

public struct MetricsConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var path: String
    /// A bearer token for the metrics route; open without one (keep it on an internal port or network then).
    public var token: String?

    public init() {
        enabled = true
        path = "/_edge/metrics"
        token = nil
    }

    enum CodingKeys: String, CodingKey { case enabled, path, token }

    public init(from decoder: any Decoder) throws {
        let d = MetricsConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.value(.enabled, d.enabled)
        path = try c.value(.path, d.path)
        token = try c.decodeIfPresent(String.self, forKey: .token)
    }
}

/// How long a response stays fresh, how long a stale one may still be served while a new one is made, and how long a
/// stale one may stand in when the backend fails. Seconds.
public struct CachePolicy: Codable, Sendable, Equatable {
    public var ttl: Double
    public var staleWhileRevalidate: Double
    public var staleIfError: Double
    /// `max-age` sent to browsers; the Edge's own cache uses `ttl`.
    public var browserMaxAge: Int

    public init(ttl: Double = 60, staleWhileRevalidate: Double = 300, staleIfError: Double = 86_400, browserMaxAge: Int = 0) {
        self.ttl = ttl
        self.staleWhileRevalidate = staleWhileRevalidate
        self.staleIfError = staleIfError
        self.browserMaxAge = browserMaxAge
    }

    enum CodingKeys: String, CodingKey { case ttl, staleWhileRevalidate, staleIfError, browserMaxAge }

    public init(from decoder: any Decoder) throws {
        let d = CachePolicy()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ttl = try c.value(.ttl, d.ttl)
        staleWhileRevalidate = try c.value(.staleWhileRevalidate, d.staleWhileRevalidate)
        staleIfError = try c.value(.staleIfError, d.staleIfError)
        browserMaxAge = try c.value(.browserMaxAge, d.browserMaxAge)
    }

    /// The policy of static pre-renders: fresh until the publish webhook replaces them.
    public static let staticPage = CachePolicy(ttl: .infinity, staleWhileRevalidate: .infinity, staleIfError: .infinity, browserMaxAge: 0)
}
