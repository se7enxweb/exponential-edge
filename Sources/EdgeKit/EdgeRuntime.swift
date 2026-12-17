// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Vapor

/// Everything one site needs at request time, built from its configuration.
public final class SiteRuntime: Sendable {
    public let config: SiteConfig
    public let cluster: BackendCluster
    public let gateway: ContentGateway
    public let renderer: SiteRenderer
    public let routes: RouteTable
    public let limiter: RateLimiter?

    init(config: SiteConfig, previous: SiteRuntime?, defaultTemplates: String, fileio: NonBlockingFileIO, templateCache: Bool, metrics: EdgeMetrics) throws {
        self.config = config
        cluster = BackendCluster(siteID: config.id, config: config.backend, previous: previous?.cluster)
        gateway = ContentGateway(site: config, cluster: cluster, metrics: metrics)
        renderer = try SiteRenderer(siteTemplates: config.templates, defaultTemplates: defaultTemplates, fileio: fileio, cacheEnabled: templateCache)
        routes = RouteTable(config.routes)
        if let limit = config.rateLimit {
            limiter = previous?.config.rateLimit == limit ? previous?.limiter : RateLimiter(config: limit)
        } else {
            limiter = nil
        }
    }
}

/// One configuration in use. A reload builds a new one and swaps it in; requests that started on the old one finish
/// on it, so no request sees half a configuration.
public final class EdgeSnapshot: Sendable {
    public let config: EdgeConfig
    public let sites: [SiteRuntime]
    let byHost: [String: SiteRuntime]
    let fallback: SiteRuntime?
    public let loadedAt: Date

    init(config: EdgeConfig, sites: [SiteRuntime]) {
        self.config = config
        self.sites = sites
        var byHost: [String: SiteRuntime] = [:]
        var fallback: SiteRuntime?
        for site in sites {
            for host in site.config.hosts.map({ $0.lowercased() }) {
                if host == "*" { fallback = fallback ?? site } else { byHost[host] = site }
            }
        }
        self.byHost = byHost
        self.fallback = fallback
        loadedAt = Date()
    }

    /// The site of a `Host` header (port and trailing dot ignored).
    public func site(host: String?) -> SiteRuntime? {
        guard var name = host?.lowercased() else { return fallback }
        if name.hasPrefix("[") {
            if let end = name.firstIndex(of: "]") { name = String(name[...end]) }
        } else if let colon = name.lastIndex(of: ":") {
            name = String(name[..<colon])
        }
        if name.hasSuffix(".") { name.removeLast() }
        return byHost[name] ?? fallback
    }

    public func site(id: String) -> SiteRuntime? {
        sites.first { $0.config.id == id }
    }
}

/// Startup options that are not part of `edge.json`.
public struct EdgeOptions: Sendable {
    /// The file `reload` reads again; nil for a configuration given in code.
    public var configPath: String?
    /// `exp-edge dev`: no response cache, no template cache, live reload, file watching, no CSP.
    public var devMode: Bool
    /// Skip active health probes (the build command, tests that drive health by hand).
    public var healthChecks: Bool
    /// Reload when the configuration file changes (a Kubernetes ConfigMap update); dev mode always does.
    public var watchConfig: Bool

    public init(configPath: String? = nil, devMode: Bool = false, healthChecks: Bool = true, watchConfig: Bool = false) {
        self.configPath = configPath
        self.devMode = devMode
        self.healthChecks = healthChecks
        self.watchConfig = watchConfig
    }
}

/// The state of one Edge instance: the current snapshot, the caches, metrics and background work.
public final class EdgeRuntime: @unchecked Sendable {
    private let lock = NSLock()
    private var current: EdgeSnapshot
    private var devCounter = 0
    public let options: EdgeOptions
    public let metrics: EdgeMetrics
    public let cache: any ResponseStore
    public let staticStore: StaticStore
    public let deliveries = DeliveryLog()
    public let background = BackgroundWork()
    let inflight = InFlight()
    let defaultTemplates: String
    let fileio: NonBlockingFileIO
    public let client: any Client
    public let eventLoopGroup: any EventLoopGroup
    public let logger: Logger
    var signalSource: (any DispatchSourceSignal)?
    var watcher: Task<Void, Never>?
    var healthTask: Task<Void, Never>?

    init(config: EdgeConfig, options: EdgeOptions, cache: any ResponseStore, metrics: EdgeMetrics, defaultTemplates: String, fileio: NonBlockingFileIO, client: any Client, eventLoopGroup: any EventLoopGroup, logger: Logger) throws {
        self.options = options
        self.metrics = metrics
        self.cache = cache
        staticStore = StaticStore(root: config.server.dataDirectory + "/static")
        self.defaultTemplates = defaultTemplates
        self.fileio = fileio
        self.client = client
        self.eventLoopGroup = eventLoopGroup
        self.logger = logger
        current = try EdgeRuntime.build(config: config, previous: nil, defaultTemplates: defaultTemplates, fileio: fileio, devMode: options.devMode, metrics: metrics)
    }

    static func build(config: EdgeConfig, previous: EdgeSnapshot?, defaultTemplates: String, fileio: NonBlockingFileIO, devMode: Bool, metrics: EdgeMetrics) throws -> EdgeSnapshot {
        let sites = try config.sites.map { site in
            try SiteRuntime(config: site, previous: previous?.site(id: site.id), defaultTemplates: defaultTemplates, fileio: fileio, templateCache: !devMode, metrics: metrics)
        }
        return EdgeSnapshot(config: config, sites: sites)
    }

    public var snapshot: EdgeSnapshot {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    /// A number that changes whenever the configuration or (in dev) a template changes: the live reload script polls it.
    public var devVersion: Int {
        lock.lock(); defer { lock.unlock() }
        return devCounter
    }

    private func swap(_ next: EdgeSnapshot) {
        lock.lock(); defer { lock.unlock() }
        current = next
        devCounter += 1
    }

    func bumpDevVersion() {
        lock.lock(); defer { lock.unlock() }
        devCounter += 1
    }

    /// Swaps in a new configuration. A configuration that fails to load or validate is refused and the old one stays.
    @discardableResult
    public func apply(_ config: EdgeConfig) async throws -> EdgeSnapshot {
        let old = snapshot
        if old.config.server != config.server {
            logger.notice("server settings (address, TLS, data directory) change only on a restart; the rest is applied")
        }
        let next = try EdgeRuntime.build(config: config, previous: old, defaultTemplates: defaultTemplates, fileio: fileio, devMode: options.devMode, metrics: metrics)
        swap(next)
        // Pages of a site whose settings changed (branding, templates, routes) are made again, the old ones served
        // meanwhile.
        let changed = config.sites.filter { site in old.site(id: site.id)?.config != site }.map(\.id)
        if !changed.isEmpty {
            let cache = self.cache
            await background.spawn {
                for id in changed { _ = await cache.invalidateAll(site: id, hard: false) }
            }
        }
        return next
    }

    /// Reads the configuration file again and applies it (SIGHUP, `POST /_edge/admin/reload`, dev file watching).
    @discardableResult
    public func reload() async -> Result<Int, ConfigError> {
        guard let path = options.configPath else { return .failure(ConfigError("no configuration file to reload")) }
        do {
            let config = try ConfigLoader.load(path: path)
            let next = try await apply(config)
            metrics.increment("edge_config_reloads_total", ["result": "ok"])
            logger.info("configuration reloaded from \(path): \(next.sites.count) site(s)")
            return .success(next.sites.count)
        } catch {
            metrics.increment("edge_config_reloads_total", ["result": "error"])
            let failure = (error as? ConfigError) ?? ConfigError(String(describing: error))
            logger.error("configuration not reloaded, the previous one stays: \(failure.description)")
            return .failure(failure)
        }
    }

    /// Reloads on SIGHUP.
    func installSignalHandler() {
        #if os(Linux) || os(macOS)
        signal(SIGHUP, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global())
        source.setEventHandler { @Sendable [weak self] in
            Task { _ = await self?.reload() }
        }
        source.resume()
        signalSource = source
        #endif
    }

    /// Active health probes: every node of every site, each site at its own interval.
    func startHealthChecks() {
        guard options.healthChecks else { return }
        healthTask = Task { [weak self] in
            var last: [String: Date] = [:]
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date()
                for site in self.snapshot.sites where site.config.backend.healthCheck.enabled {
                    let interval = max(0.2, site.config.backend.healthCheck.intervalSeconds)
                    if let previous = last[site.config.id], now.timeIntervalSince(previous) < interval { continue }
                    last[site.config.id] = now
                    await self.probe(site)
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    /// Probes the nodes of one site once (also used by tests and the readiness route).
    public func probe(_ site: SiteRuntime) async {
        let check = site.config.backend.healthCheck
        let client = self.client
        await withTaskGroup(of: Void.self) { group in
            for node in site.config.backend.nodes {
                group.addTask {
                    let started = DispatchTime.now().uptimeNanoseconds
                    var ok = false
                    do {
                        var built = ClientRequest(method: .GET, url: URI(string: node.base + check.path), headers: ["User-Agent": "exponential-edge/\(EdgeVersion.current) health"])
                        built.timeout = .milliseconds(Int64(check.timeoutSeconds * 1000))
                        let request = built
                        let response = try await withTimeout(check.timeoutSeconds + 0.5) { try await client.send(request).get() }
                        ok = (200 ..< 300).contains(Int(response.status.code))
                    } catch {
                        ok = false
                    }
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                    site.cluster.recordProbe(node: node.base, success: ok, latencyMs: ok ? ms : nil)
                }
            }
        }
        for status in site.cluster.status {
            metrics.gauge("edge_backend_node_healthy", ["site": site.config.id, "node": status.url], status.healthy ? 1 : 0)
            if let latency = status.latencyMs {
                metrics.gauge("edge_backend_node_latency_ms", ["site": site.config.id, "node": status.url], latency)
            }
        }
    }

    /// In `exp-edge dev`: polls the configuration file and every site's templates and public files once a second.
    /// With `watchConfig`: polls the configuration file only, every five seconds.
    func startWatching() {
        guard options.devMode || (options.watchConfig && options.configPath != nil) else { return }
        let dev = options.devMode
        watcher = Task { [weak self] in
            var seen: [String: Date] = [:]
            var first = true
            while !Task.isCancelled {
                guard let self else { return }
                var paths: [String] = []
                if let config = self.options.configPath { paths.append(config) }
                if dev {
                    for site in self.snapshot.sites {
                        paths += [site.config.templates, site.config.publicDirectory].compactMap { $0 }
                    }
                }
                let stamps = EdgeRuntime.modificationTimes(paths)
                if !first, stamps != seen {
                    let configChanged = self.options.configPath.map { stamps[$0] != seen[$0] } ?? false
                    if configChanged { _ = await self.reload() } else { self.bumpDevVersion() }
                }
                seen = stamps
                first = false
                try? await Task.sleep(nanoseconds: dev ? 1_000_000_000 : 5_000_000_000)
            }
        }
    }

    static func modificationTimes(_ roots: [String]) -> [String: Date] {
        let fm = FileManager.default
        var result: [String: Date] = [:]
        for given in roots {
            // A ConfigMap file is a symbolic link whose target changes: look at the target.
            let root = URL(fileURLWithPath: given).resolvingSymlinksInPath().path
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root, isDirectory: &isDirectory) else { continue }
            if !isDirectory.boolValue {
                if let date = (try? fm.attributesOfItem(atPath: root)[.modificationDate]) as? Date { result[given] = date }
                continue
            }
            guard let walker = fm.enumerator(atPath: root) else { continue }
            while let relative = walker.nextObject() as? String {
                let path = root + "/" + relative
                if let date = (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date {
                    result[path] = date
                }
            }
        }
        return result
    }

    func shutdown() {
        healthTask?.cancel()
        watcher?.cancel()
        signalSource?.cancel()
    }
}

/// Background work (revalidations, static re-renders) that tests and the build can wait for.
public actor BackgroundWork {
    private var tasks: [UUID: Task<Void, Never>] = [:]

    public init() {}

    public func spawn(_ work: @escaping @Sendable () async -> Void) {
        let id = UUID()
        tasks[id] = Task {
            await work()
            self.finish(id)
        }
    }

    private func finish(_ id: UUID) {
        tasks[id] = nil
    }

    /// Waits until no background work is left.
    public func idle() async {
        while let task = tasks.values.first {
            await task.value
            // `finish` may not have run yet for this one; yield so it can.
            await Task.yield()
            if tasks.values.contains(where: { $0 == task }) {
                tasks = tasks.filter { $0.value != task }
            }
        }
    }

    public var pending: Int { tasks.count }
}

/// One render per key at a time: requests for the same page while it is made wait for that one.
actor InFlight {
    private var tasks: [String: Task<CachedResponse, any Error>] = [:]

    func run(_ key: String, _ operation: @escaping @Sendable () async throws -> CachedResponse) async throws -> CachedResponse {
        if let running = tasks[key] {
            return try await running.value
        }
        let task = Task { try await operation() }
        tasks[key] = task
        defer { tasks[key] = nil }
        return try await task.value
    }

    func isRunning(_ key: String) -> Bool { tasks[key] != nil }
}

/// A token bucket per client address.
public final class RateLimiter: @unchecked Sendable {
    let config: RateLimitConfig
    private let lock = NSLock()
    private var buckets: [String: (tokens: Double, at: Date)] = [:]

    public init(config: RateLimitConfig) {
        self.config = config
    }

    /// Whether the request may pass, and if not, after how many seconds it could.
    public func take(client: String, now: Date = Date()) -> (allowed: Bool, retryAfter: Int) {
        lock.lock(); defer { lock.unlock() }
        let rate = config.requestsPerMinute / 60
        var bucket = buckets[client] ?? (config.burst, now)
        bucket.tokens = min(config.burst, bucket.tokens + now.timeIntervalSince(bucket.at) * rate)
        bucket.at = now
        if buckets.count > 50_000 {
            buckets = buckets.filter { now.timeIntervalSince($0.value.at) < 600 }
        }
        if bucket.tokens >= 1 {
            bucket.tokens -= 1
            buckets[client] = bucket
            return (true, 0)
        }
        buckets[client] = bucket
        return (false, max(1, Int(((1 - bucket.tokens) / rate).rounded(.up))))
    }
}
