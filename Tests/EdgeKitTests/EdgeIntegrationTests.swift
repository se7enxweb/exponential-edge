// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import XCTVapor
@testable import EdgeKit

/// The Edge in front of mock Exponential installations on real ports: rendering, caching, cluster failover, webhook
/// revalidation, preview, GraphQL, API, images, i18n and the operational routes.
final class EdgeIntegrationTests: XCTestCase {
    var backends: [MockBackend] = []
    var app: Application?

    override func tearDown() async throws {
        if let app {
            await app.edge?.background.idle()
            try await app.asyncShutdown()
        }
        app = nil
        for backend in backends { try? await backend.stop() }
        backends = []
    }

    func startBackends(_ names: [String]) async throws -> [MockBackend] {
        var started: [MockBackend] = []
        for name in names { started.append(try await MockBackend.start(name: name)) }
        backends += started
        return started
    }

    func edge(_ config: EdgeConfig, options: EdgeOptions = EdgeOptions(healthChecks: false)) async throws -> EdgeRuntime {
        let app = try await Application.make(.testing)
        app.logger.logLevel = .error
        self.app = app
        return try Edge.configure(app, config: config, options: options)
    }

    func get(_ path: String, headers: HTTPHeaders = [:]) async throws -> XCTHTTPResponse {
        var headers = headers
        if !headers.contains(name: .host) { headers.add(name: .host, value: "demo.test") }
        return try await app!.sendRequest(.GET, path, headers: headers)
    }

    func post(_ path: String, body: Data, headers: HTTPHeaders = [:]) async throws -> XCTHTTPResponse {
        var headers = headers
        if !headers.contains(name: .host) { headers.add(name: .host, value: "demo.test") }
        return try await app!.sendRequest(.POST, path, headers: headers, body: ByteBuffer(bytes: body))
    }

    func signedWebhook(_ event: String, secret: String = "hook-secret", delivery: String = UUID().uuidString, timestamp: Date = Date()) -> (Data, HTTPHeaders) {
        let body = Data(event.utf8)
        let stamp = String(Int(timestamp.timeIntervalSince1970))
        var headers = HTTPHeaders()
        headers.add(name: "X-Exponential-Timestamp", value: stamp)
        headers.add(name: "X-Exponential-Signature", value: WebhookSignature.sign(secret: secret, timestamp: stamp, body: body))
        headers.add(name: "X-Exponential-Delivery", value: delivery)
        headers.add(name: .contentType, value: "application/json")
        return (body, headers)
    }

    // MARK: Rendering and caching

    func testServerSideRenderingCachesAndRevalidatesWithETags() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend))

        let first = try await get("/")
        XCTAssertEqual(first.status, .ok)
        XCTAssertTrue(first.body.string.contains("<h1>Home</h1>"), first.body.string)
        XCTAssertTrue(first.body.string.contains("href=\"/about\""), "children are listed with their Edge paths")
        XCTAssertEqual(first.headers.first(name: "X-Edge-Cache"), "MISS")
        let etag = try XCTUnwrap(first.headers.first(name: .eTag))
        XCTAssertEqual(first.headers.first(name: "X-Frame-Options"), "SAMEORIGIN")
        XCTAssertNotNil(first.headers.first(name: "Content-Security-Policy"))
        XCTAssertEqual(first.headers.first(name: "X-Content-Type-Options"), "nosniff")

        let second = try await get("/")
        XCTAssertEqual(second.headers.first(name: "X-Edge-Cache"), "HIT")
        XCTAssertEqual(second.body.string, first.body.string)
        XCTAssertEqual(backend[0].state.hits("resolve"), 1)

        let notModified = try await get("/", headers: ["If-None-Match": etag])
        XCTAssertEqual(notModified.status, .notModified)
        XCTAssertEqual(notModified.body.readableBytes, 0)
    }

    func testClassTemplateImageFieldsAndNotFound() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend))
        let page = try await get("/about")
        XCTAssertEqual(page.status, .ok)
        XCTAssertTrue(page.body.string.contains("<p>Body</p>"), "rich text is rendered as HTML")
        XCTAssertTrue(page.body.string.contains("/_edge/image/58/image/large"), "images go through the image route")
        XCTAssertTrue(page.body.string.contains("node-a"))

        let missing = try await get("/no/such/page")
        XCTAssertEqual(missing.status, .notFound)
        XCTAssertTrue(missing.body.string.contains("Page not found"))
    }

    func testStaleWhileRevalidateServesTheOldPageOnceAndRefreshesInTheBackground() async throws {
        let backend = try await startBackends(["node-a"])
        let runtime = try await edge(TestConfig.make(nodes: backend) { site in
            site.cache = CachePolicy(ttl: 0, staleWhileRevalidate: 60, staleIfError: 60)
        })
        _ = try await get("/about")
        backend[0].state.rename(location: 60, to: "About the team")
        let stale = try await get("/about")
        XCTAssertEqual(stale.headers.first(name: "X-Edge-Cache"), "STALE")
        XCTAssertTrue(stale.body.string.contains("About us"))
        await runtime.background.idle()
        XCTAssertEqual(backend[0].state.hits("resolve"), 2, "one background render")
        let fresh = try await get("/about")
        XCTAssertTrue(fresh.body.string.contains("About the team"))
    }

    func testStaleIfErrorStandsInWhileTheBackendIsDown() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend) { site in
            site.cache = CachePolicy(ttl: 0, staleWhileRevalidate: 0, staleIfError: 600)
            site.backend.maxAttempts = 1
        })
        let warm = try await get("/about")
        XCTAssertEqual(warm.status, .ok)
        backend[0].state.failing = true
        let fallback = try await get("/about")
        XCTAssertEqual(fallback.status, .ok)
        XCTAssertEqual(fallback.headers.first(name: "X-Edge-Cache"), "STALE-IF-ERROR")
        let uncached = try await get("/news")
        XCTAssertEqual(uncached.status, .serviceUnavailable)
        XCTAssertEqual(uncached.headers.first(name: .retryAfter), "10")
    }

    // MARK: Cluster

    func testClusterFailsOverFromABrokenNodeAndTakesItOut() async throws {
        let nodes = try await startBackends(["node-a", "node-b"])
        let runtime = try await edge(TestConfig.make(nodes: nodes, weights: [100, 1]))
        nodes[0].state.failing = true
        for index in 0 ..< 8 {
            let page = try await get("/about?n=\(index)")
            XCTAssertEqual(page.status, .ok)
            XCTAssertTrue(page.body.string.contains("node-b"), "served by the healthy node")
        }
        let site = try XCTUnwrap(runtime.snapshot.sites.first)
        let a = try XCTUnwrap(site.cluster.status.first { $0.url == nodes[0].url })
        XCTAssertFalse(a.healthy, "two failures in a row take the node out")
        XCTAssertLessThanOrEqual(nodes[0].state.hits("failed"), 3, "an unhealthy node is not asked first any more")
        XCTAssertGreaterThan(runtime.metrics.value("edge_backend_requests_total", ["site": "demo", "node": nodes[0].url, "outcome": "failover"]), 0)
    }

    func testClusterFailsOverFromANodeThatIsGone() async throws {
        let nodes = try await startBackends(["node-a", "node-b"])
        _ = try await edge(TestConfig.make(nodes: nodes, weights: [100, 1]))
        try await nodes[0].stop()
        backends.removeFirst()
        for index in 0 ..< 3 {
            let page = try await get("/about?gone=\(index)")
            XCTAssertEqual(page.status, .ok)
            XCTAssertTrue(page.body.string.contains("node-b"))
        }
    }

    func testHealthProbesAndReadiness() async throws {
        let nodes = try await startBackends(["node-a", "node-b"])
        let runtime = try await edge(TestConfig.make(nodes: nodes))
        let site = try XCTUnwrap(runtime.snapshot.sites.first)
        nodes[0].state.healthy = false
        await runtime.probe(site)
        await runtime.probe(site)
        XCTAssertFalse(site.cluster.status[0].healthy)
        XCTAssertTrue(site.cluster.status[1].healthy)
        let value1 = try await get("/_edge/health/ready").status
        XCTAssertEqual(value1, .ok)
        nodes[1].state.healthy = false
        await runtime.probe(site)
        await runtime.probe(site)
        let value2 = try await get("/_edge/health/ready").status
        XCTAssertEqual(value2, .serviceUnavailable)
        nodes[0].state.healthy = true
        await runtime.probe(site)
        await runtime.probe(site)
        XCTAssertTrue(site.cluster.status[0].healthy, "two good probes bring a node back")
        let value3 = try await get("/_edge/health/ready").status
        XCTAssertEqual(value3, .ok)
        let value4 = try await get("/_edge/health/live").status
        XCTAssertEqual(value4, .ok)
        XCTAssertEqual(runtime.metrics.value("edge_backend_node_healthy", ["site": "demo", "node": nodes[0].url]), 1)
    }

    func testActiveHealthChecksRunOnTheirOwn() async throws {
        let nodes = try await startBackends(["node-a", "node-b"])
        let runtime = try await edge(TestConfig.make(nodes: nodes), options: EdgeOptions(healthChecks: true))
        _ = try await get("/_edge/health/live")
        nodes[0].state.healthy = false
        let site = try XCTUnwrap(runtime.snapshot.sites.first)
        var waited = 0
        while site.cluster.status[0].healthy, waited < 50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        XCTAssertFalse(site.cluster.status[0].healthy)
    }

    // MARK: Webhooks

    func testPublishWebhookRegeneratesStaticPages() async throws {
        let backend = try await startBackends(["node-a"])
        let data = TestConfig.temporaryDirectory()
        let runtime = try await edge(TestConfig.make(nodes: backend, dataDirectory: data) { site in
            site.webhook = WebhookConfig(secret: "hook-secret")
            site.routes = [RouteConfig(path: "/about", mode: .static), RouteConfig(path: "/**", mode: .ssr)]
        })
        let first = try await get("/about")
        XCTAssertEqual(first.headers.first(name: "X-Edge-Cache"), "MISS")
        XCTAssertTrue(FileManager.default.fileExists(atPath: data + "/static/demo/about/index.html"))
        let value5 = try await get("/about").headers.first(name: "X-Edge-Cache")
        XCTAssertEqual(value5, "STATIC")

        backend[0].state.rename(location: 60, to: "About the team")
        let (body, headers) = signedWebhook(#"{"data":{"contentEvent":{"id":"e1","event":"publish","objectId":58,"nodeIds":[60],"parentNodeIds":[2]}}}"#)
        let hook = try await post("/_edge/revalidate", body: body, headers: headers)
        XCTAssertEqual(hook.status, .noContent)
        await runtime.background.idle()

        let after = try await get("/about")
        XCTAssertEqual(after.headers.first(name: "X-Edge-Cache"), "STATIC")
        XCTAssertTrue(after.body.string.contains("About the team"), after.body.string)
        XCTAssertEqual(runtime.metrics.value("edge_static_renders_total", ["site": "demo", "trigger": "webhook"]), 1)

        let duplicate = try await post("/_edge/revalidate", body: body, headers: headers)
        XCTAssertEqual(duplicate.status, .ok)
        XCTAssertEqual(duplicate.body.string, "duplicate")
    }

    func testWebhookSoftPurgeOfServerRenderedPages() async throws {
        let backend = try await startBackends(["node-a"])
        let runtime = try await edge(TestConfig.make(nodes: backend) { site in
            site.webhook = WebhookConfig(secret: "hook-secret")
            site.cache = CachePolicy(ttl: 3600, staleWhileRevalidate: 3600, staleIfError: 3600)
        })
        _ = try await get("/about")
        _ = try await get("/news")
        backend[0].state.rename(location: 60, to: "About the team")
        let (body, headers) = signedWebhook(#"{"data":{"contentEvent":{"id":"e2","event":"update","objectId":58,"nodeIds":[60]}}}"#)
        let value6 = try await post("/_edge/revalidate", body: body, headers: headers).status
        XCTAssertEqual(value6, .noContent)
        let stale = try await get("/about")
        XCTAssertEqual(stale.headers.first(name: "X-Edge-Cache"), "STALE")
        await runtime.background.idle()
        let fresh = try await get("/about")
        XCTAssertEqual(fresh.headers.first(name: "X-Edge-Cache"), "HIT")
        XCTAssertTrue(fresh.body.string.contains("About the team"))
        let value7 = try await get("/news").headers.first(name: "X-Edge-Cache")
        XCTAssertEqual(value7, "HIT", "pages without the tags stay")
    }

    func testWebhookRefusesForgedStaleAndWrongRequests() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend) { site in
            site.webhook = WebhookConfig(secret: "hook-secret")
        })
        let event = #"{"data":{"contentEvent":{"id":"e3","event":"publish","objectId":58}}}"#
        let (body, forged) = signedWebhook(event, secret: "wrong")
        let refused = try await post("/_edge/revalidate", body: body, headers: forged)
        XCTAssertEqual(refused.status, .unauthorized)
        XCTAssertEqual(refused.body.string, "bad_signature")
        let (oldBody, old) = signedWebhook(event, timestamp: Date().addingTimeInterval(-3600))
        let value8 = try await post("/_edge/revalidate", body: oldBody, headers: old).body.string
        XCTAssertEqual(value8, "stale_timestamp")
        let (notEvent, notEventHeaders) = signedWebhook(#"{"hello":1}"#)
        let value9 = try await post("/_edge/revalidate", body: notEvent, headers: notEventHeaders).status
        XCTAssertEqual(value9, .badRequest)
        let value10 = try await get("/_edge/revalidate").status
        XCTAssertEqual(value10, .methodNotAllowed)
    }

    // MARK: Preview

    func testPreviewTokensShowTheDraftUncached() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend))
        let enter = try await get("/_edge/preview?token=good-token&to=/about")
        XCTAssertEqual(enter.status, .temporaryRedirect)
        XCTAssertEqual(enter.headers.first(name: .location), "/about")
        let cookie = try XCTUnwrap(enter.headers.first(name: .setCookie))
        XCTAssertTrue(cookie.contains("exp_preview=good-token"))
        XCTAssertTrue(cookie.lowercased().contains("httponly"))

        let draft = try await get("/about", headers: ["Cookie": "exp_preview=good-token"])
        XCTAssertEqual(draft.status, .ok)
        XCTAssertTrue(draft.body.string.contains("About us (draft)"), draft.body.string)
        XCTAssertTrue(draft.body.string.contains("Draft intro"))
        XCTAssertTrue(draft.body.string.contains("Leave preview"))
        XCTAssertEqual(draft.headers.first(name: .cacheControl), "private, no-store")

        let other = try await get("/news", headers: ["Cookie": "exp_preview=good-token"])
        XCTAssertEqual(other.headers.first(name: .cacheControl), "private, no-store")
        XCTAssertFalse(other.body.string.contains("Leave preview"))

        let value11 = try await get("/_edge/preview?token=bad-token&to=/about").status
        XCTAssertEqual(value11, .unauthorized)
        let value12 = try await get("/_edge/preview?to=/about").status
        XCTAssertEqual(value12, .badRequest)
        let exit = try await get("/_edge/preview/exit?to=//evil.example")
        XCTAssertEqual(exit.headers.first(name: .location), "/")
    }

    // MARK: GraphQL, API, images, files

    func testGraphQLPassThroughCachesOnlyAnonymousReads() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend))
        let query = Data(#"{"query":"{ node }"}"#.utf8)
        let json: HTTPHeaders = ["Content-Type": "application/json"]
        let first = try await post("/api/graphql", body: query, headers: json)
        XCTAssertEqual(first.status, .ok)
        XCTAssertEqual(first.headers.first(name: "X-Edge-Cache"), "MISS")
        XCTAssertTrue(first.body.string.contains("node-a"))
        let value13 = try await post("/api/graphql", body: query, headers: json).headers.first(name: "X-Edge-Cache")
        XCTAssertEqual(value13, "HIT")
        XCTAssertEqual(backend[0].state.hits("graphql"), 1)

        var signedIn = json
        signedIn.add(name: .authorization, value: "Bearer user-token")
        let value14 = try await post("/api/graphql", body: query, headers: signedIn).headers.first(name: "X-Edge-Cache")
        XCTAssertEqual(value14, "BYPASS")
        XCTAssertEqual(backend[0].state.lastHeaders["authorization"], "Bearer user-token")

        let mutation = Data(#"{"query":"mutation { publishDraft(id: 1) { status } }"}"#.utf8)
        let value15 = try await post("/api/graphql", body: mutation, headers: json).headers.first(name: "X-Edge-Cache")
        XCTAssertEqual(value15, "BYPASS")
        XCTAssertEqual(backend[0].state.hits("graphql"), 3)
    }

    func testAPIRoutePicksFieldsAndSendsCORS() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend) { site in
            site.corsOrigins = ["https://app.example"]
            site.routes = [RouteConfig(path: "/api/menu", mode: .api, api: APIRouteConfig(operation: .children, locationId: 2, pick: ["id", "name"])),
                           RouteConfig(path: "/api/search", mode: .api, api: APIRouteConfig(operation: .search))] + RouteConfig.defaults
        })
        let menu = try await get("/api/menu", headers: ["Origin": "https://app.example"])
        XCTAssertEqual(menu.status, .ok)
        XCTAssertEqual(menu.headers.first(name: .accessControlAllowOrigin), "https://app.example")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(menu.body.readableBytesView)) as? [String: Any])
        let items = try XCTUnwrap(object["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(items[0].keys), ["id", "name"])
        let value16 = try await get("/api/menu").headers.first(name: "X-Edge-Cache")
        XCTAssertEqual(value16, "HIT")
        let value17 = try await get("/api/search").status
        XCTAssertEqual(value17, .badRequest)
        let search = try await get("/api/search?q=story")
        XCTAssertTrue(search.body.string.contains("First story"))
    }

    func testImageRouteServesAliasesFromTheBackend() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend) { site in
            site.images.aliases = ["large", "small"]
        })
        let image = try await get("/_edge/image/58/image/large")
        XCTAssertEqual(image.status, .ok)
        XCTAssertEqual(image.headers.first(name: .contentType), "image/jpeg")
        XCTAssertEqual(image.body.string, "JPEG:/var/storage/images/58/large.jpg", "fetched from the backend by path, not from the public host")
        XCTAssertEqual(image.headers.first(name: .cacheControl)?.hasPrefix("public, max-age=86400"), true)
        let value18 = try await get("/_edge/image/58/image/large").headers.first(name: "X-Edge-Cache")
        XCTAssertEqual(value18, "HIT")
        let value19 = try await get("/_edge/image/58/image/huge").status
        XCTAssertEqual(value19, .notFound)
        let value20 = try await get("/_edge/image/x/image/large").status
        XCTAssertEqual(value20, .notFound)
    }

    func testProxyRoutePassesFiles() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend))
        let file = try await get("/var/site/storage/file.pdf")
        XCTAssertEqual(file.status, .ok)
        XCTAssertEqual(file.body.string, "JPEG:/var/site/storage/file.pdf")
    }

    // MARK: i18n, redirects, rate limits

    func testLanguagePrefixesChooseLanguageAndSiteaccess() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend) { site in
            site.languages = [LanguageConfig(prefix: "", lang: "eng-GB", label: "English"), LanguageConfig(prefix: "/de", lang: "ger-DE", siteaccess: "ger", label: "Deutsch")]
        })
        let german = try await get("/de/about")
        XCTAssertEqual(german.status, .ok)
        XCTAssertTrue(german.body.string.contains("About us (de)"))
        XCTAssertTrue(german.body.string.contains("lang=\"de-DE\""))
        XCTAssertEqual(backend[0].state.lastHeaders["x-siteaccess"], "ger")
        let english = try await get("/about")
        XCTAssertTrue(english.body.string.contains(">About us<"))
        XCTAssertTrue(english.body.string.contains("hreflang=\"ger-DE\""))
    }

    func testRedirectsRewritesAndPublicFiles() async throws {
        let backend = try await startBackends(["node-a"])
        let project = TestConfig.temporaryDirectory()
        try FileManager.default.createDirectory(atPath: project + "/public", withIntermediateDirectories: true)
        try Data("body{}".utf8).write(to: URL(fileURLWithPath: project + "/public/site.css"))
        _ = try await edge(TestConfig.make(nodes: backend) { site in
            site.redirects = [RedirectRule(from: "/old/*", to: "/news/*", status: 308)]
            site.rewrites = [RewriteRule(from: "/team", to: "/about")]
            site.publicDirectory = project + "/public"
        })
        let redirect = try await get("/old/first-story?x=1")
        XCTAssertEqual(redirect.status, .permanentRedirect)
        XCTAssertEqual(redirect.headers.first(name: .location), "/news/first-story?x=1")
        let rewritten = try await get("/team")
        XCTAssertTrue(rewritten.body.string.contains("About us"))
        let value21 = try await get("/site.css").body.string
        XCTAssertEqual(value21, "body{}")
        let value22 = try await get("/.hidden").status
        XCTAssertEqual(value22, .notFound)
    }

    func testRateLimitPerClient() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend) { site in
            site.rateLimit = RateLimitConfig(requestsPerMinute: 60, burst: 2)
        })
        let value23 = try await get("/").status
        XCTAssertEqual(value23, .ok)
        let value24 = try await get("/").status
        XCTAssertEqual(value24, .ok)
        let limited = try await get("/")
        XCTAssertEqual(limited.status, .tooManyRequests)
        XCTAssertNotNil(limited.headers.first(name: .retryAfter))
        let value25 = try await get("/_edge/health/live").status
        XCTAssertEqual(value25, .ok, "health checks are not limited")
    }

    // MARK: Operations

    func testMetricsExposition() async throws {
        let backend = try await startBackends(["node-a"])
        _ = try await edge(TestConfig.make(nodes: backend))
        _ = try await get("/")
        let metrics = try await get("/_edge/metrics")
        XCTAssertEqual(metrics.status, .ok)
        let text = metrics.body.string
        XCTAssertTrue(text.contains("# TYPE edge_requests_total counter"))
        XCTAssertTrue(text.contains("edge_requests_total{cache=\"MISS\",site=\"demo\",status=\"2xx\"} 1"), text)
        XCTAssertTrue(text.contains("edge_request_duration_seconds_bucket{site=\"demo\",le=\"+Inf\"}"))
        XCTAssertTrue(text.contains("edge_info{version=\"\(EdgeVersion.current)\"} 1"))
    }

    func testConfigurationReloadSwapsWithoutRestart() async throws {
        let backend = try await startBackends(["node-a"])
        let directory = TestConfig.temporaryDirectory()
        let path = directory + "/edge.json"
        func write(_ name: String) throws {
            let json = """
            {"server":{"dataDirectory":"var","accessLog":false,"adminToken":"admin-secret"},
             "sites":[{"id":"demo","hosts":["*"],"backend":{"url":"\(backend[0].url)"},"branding":{"name":"\(name)"}}]}
            """
            try Data(json.utf8).write(to: URL(fileURLWithPath: path))
        }
        try write("First Name")
        let runtime = try await edge(try ConfigLoader.load(path: path), options: EdgeOptions(configPath: path, healthChecks: false))
        let value26 = try await get("/").body.string.contains("First Name")
        XCTAssertTrue(value26)
        try write("Second Name")
        let unauthorized = try await post("/_edge/admin/reload", body: Data())
        XCTAssertEqual(unauthorized.status, .unauthorized)
        let reload = try await post("/_edge/admin/reload", body: Data(), headers: ["Authorization": "Bearer admin-secret"])
        XCTAssertEqual(reload.status, .ok)
        await runtime.background.idle()
        _ = try await get("/")
        await runtime.background.idle()
        let value27 = try await get("/").body.string.contains("Second Name")
        XCTAssertTrue(value27)
        try Data("{not json".utf8).write(to: URL(fileURLWithPath: path))
        let value28 = try await post("/_edge/admin/reload", body: Data(), headers: ["Authorization": "Bearer admin-secret"]).status
        XCTAssertEqual(value28, .unprocessableEntity)
        let value29 = try await get("/").body.string.contains("Second Name")
        XCTAssertTrue(value29, "a broken file keeps the running configuration")
    }

    func testDevModeInjectsLiveReloadAndSkipsCaches() async throws {
        let backend = try await startBackends(["node-a"])
        let runtime = try await edge(TestConfig.make(nodes: backend), options: EdgeOptions(devMode: true, healthChecks: false))
        let page = try await get("/")
        XCTAssertTrue(page.body.string.contains("/_edge/dev/version"))
        XCTAssertEqual(page.headers.first(name: "X-Edge-Cache"), "BYPASS")
        XCTAssertNil(page.headers.first(name: "Content-Security-Policy"))
        let value30 = try await get("/_edge/dev/version").body.string
        XCTAssertEqual(value30, String(runtime.devVersion))
    }

    func testStaticBuildAndProjectTemplate() async throws {
        let backend = try await startBackends(["node-a"])
        let project = TestConfig.temporaryDirectory() + "/site"
        let files = try ProjectTemplate.create(.init(directory: project, siteID: "demo", backend: backend[0].url))
        XCTAssertTrue(files.contains("edge.json"))
        XCTAssertTrue(files.contains("sites/demo/templates/content/default.leaf"))
        var config = try ConfigLoader.load(path: project + "/edge.json")
        config.server.accessLog = false
        config.sites[0].routes = [RouteConfig(path: "/news/**", mode: .static, staticPaths: ["/news"], staticChildrenOf: 61), RouteConfig(path: "/**", mode: .ssr)]
        let runtime = try await edge(config)
        let report = await StaticBuilder(runtime: runtime).build(log: { _ in })
        XCTAssertEqual(report.failed.count, 0, "\(report.failed)")
        XCTAssertEqual(Set(report.rendered), ["demo /news", "demo /news/first-story"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.server.dataDirectory + "/static/demo/news/first-story/index.html"))
        let value31 = try await get("/news/first-story").headers.first(name: "X-Edge-Cache")
        XCTAssertEqual(value31, "STATIC")
        XCTAssertThrowsError(try ProjectTemplate.create(.init(directory: project)), "an existing project is not overwritten")
    }
}
