// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NIOSSL
import Redis
import Vapor

struct RuntimeKey: StorageKey {
    typealias Value = EdgeRuntime
}

extension Application {
    /// The Edge runtime `Edge.configure` installed.
    public var edge: EdgeRuntime? {
        get { storage[RuntimeKey.self] }
        set { storage[RuntimeKey.self] = newValue }
    }
}

/// Sets an application up as an Exponential Edge instance.
public enum Edge {
    @discardableResult
    public static func configure(_ app: Application, config: EdgeConfig, options: EdgeOptions = EdgeOptions()) throws -> EdgeRuntime {
        let server = config.server
        app.http.server.configuration.hostname = server.hostname
        app.http.server.configuration.port = server.port
        if server.compression {
            app.http.server.configuration.responseCompression = .enabledForCompressibleTypes
        }
        if let certificate = server.tlsCertificate, let key = server.tlsPrivateKey {
            let chain = try NIOSSLCertificate.fromPEMFile(certificate).map { NIOSSLCertificateSource.certificate($0) }
            var tls = TLSConfiguration.makeServerConfiguration(certificateChain: chain, privateKey: .privateKey(try NIOSSLPrivateKey(file: key, format: .pem)))
            if server.http2 {
                tls.applicationProtocols = ["h2", "http/1.1"]
                app.http.server.configuration.supportVersions = [.one, .two]
            } else {
                app.http.server.configuration.supportVersions = [.one]
            }
            app.http.server.configuration.tlsConfiguration = tls
        }

        let metrics = EdgeMetrics()
        let memory = MemoryResponseStore(maxEntries: config.cache.memoryMaxEntries, maxBytes: config.cache.memoryMaxBytes, maxLifetime: config.cache.resolvedRedisURL == nil ? nil : 2)
        let cache: any ResponseStore
        if let url = config.cache.resolvedRedisURL {
            app.redis.configuration = try RedisConfiguration(url: url)
            cache = TieredResponseStore(memory: memory, shared: RedisResponseStore(client: app.redis, prefix: config.cache.redisKeyPrefix, logger: app.logger))
        } else {
            cache = memory
        }

        let runtime = try EdgeRuntime(
            config: config,
            options: options,
            cache: cache,
            metrics: metrics,
            defaultTemplates: try DefaultTemplates.materialized(),
            fileio: app.fileio,
            client: app.client,
            eventLoopGroup: app.eventLoopGroup,
            logger: app.logger
        )
        app.edge = runtime

        app.middleware = Middlewares()
        app.middleware.use(EdgeMiddleware(runtime: runtime))
        routes(app, runtime: runtime)
        app.lifecycle.use(EdgeLifecycle(runtime: runtime))
        return runtime
    }

    static func routes(_ app: Application, runtime: EdgeRuntime) {
        let edge = app.grouped("_edge")
        edge.get("health", "live") { _ -> Response in
            plain(.ok, "ok")
        }
        edge.get("health", "ready") { _ -> Response in
            let snapshot = runtime.snapshot
            var sites: [String: [NodeStatus]] = [:]
            var ready = true
            for site in snapshot.sites {
                sites[site.config.id] = site.cluster.status
                if site.config.backend.healthCheck.enabled, !site.cluster.hasHealthyNode { ready = false }
            }
            let body = (try? JSONEncoder.edge.encode(ReadyReport(ready: ready, version: EdgeVersion.current, sites: sites))) ?? Data()
            var headers = HTTPHeaders()
            headers.contentType = .json
            headers.replaceOrAdd(name: .cacheControl, value: "no-store")
            return Response(status: ready ? .ok : .serviceUnavailable, headers: headers, body: .init(data: body))
        }
        let metricsPath = runtime.snapshot.config.metrics.path.split(separator: "/").map { PathComponent(stringLiteral: String($0)) }
        if runtime.snapshot.config.metrics.enabled, !metricsPath.isEmpty {
            app.get(metricsPath) { req -> Response in
                if let token = runtime.snapshot.config.metrics.token, req.headers.bearerAuthorization?.token != token {
                    return plain(.unauthorized, "unauthorized")
                }
                var headers = HTTPHeaders()
                headers.replaceOrAdd(name: .contentType, value: "text/plain; version=0.0.4; charset=utf-8")
                headers.replaceOrAdd(name: .cacheControl, value: "no-store")
                return Response(status: .ok, headers: headers, body: .init(string: runtime.metrics.render()))
            }
        }
        edge.post("admin", "reload") { req -> Response in
            guard let token = runtime.snapshot.config.server.resolvedAdminToken else { return plain(.notFound, "Not found") }
            guard let given = req.headers.bearerAuthorization?.token, WebhookSignature.constantTimeEqual(Array(given.utf8), Array(token.utf8)) else {
                return plain(.unauthorized, "unauthorized")
            }
            switch await runtime.reload() {
            case let .success(count): return plain(.ok, "reloaded: \(count) site(s)")
            case let .failure(error): return plain(.unprocessableEntity, "not reloaded, the previous configuration stays: \(error.description)")
            }
        }
        edge.get("dev", "version") { _ -> Response in
            guard runtime.options.devMode else { return plain(.notFound, "Not found") }
            return plain(.ok, String(runtime.devVersion))
        }

        let responder = EdgeResponder(runtime: runtime)
        for method in [HTTPMethod.GET, .POST, .OPTIONS] {
            app.on(method, "**", body: method == .POST ? .collect(maxSize: "1mb") : .collect) { req in
                try await responder.handle(req)
            }
            app.on(method, body: method == .POST ? .collect(maxSize: "1mb") : .collect) { req in
                try await responder.handle(req)
            }
        }
    }
}

struct ReadyReport: Codable {
    let ready: Bool
    let version: String
    let sites: [String: [NodeStatus]]
}

/// Starts health probes, file watching (dev) and SIGHUP handling with the server; stops them with it.
struct EdgeLifecycle: LifecycleHandler {
    let runtime: EdgeRuntime

    func didBoot(_ application: Application) throws {
        runtime.installSignalHandler()
        runtime.startHealthChecks()
        runtime.startWatching()
    }

    func shutdown(_ application: Application) {
        runtime.shutdown()
    }
}
