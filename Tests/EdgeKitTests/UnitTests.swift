// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import EdgeKit

@Suite("Webhook signatures")
struct WebhookSignatureTests {
    let body = Data(#"{"data":{"contentEvent":{"id":"e1","event":"publish","objectId":58,"nodeIds":[60]}}}"#.utf8)

    @Test func signedBodyVerifies() {
        let now = Date()
        let timestamp = String(Int(now.timeIntervalSince1970))
        let signature = WebhookSignature.sign(secret: "s3cret", timestamp: timestamp, body: body)
        #expect(signature.hasPrefix("sha256="))
        #expect(WebhookSignature.verify(secret: "s3cret", timestamp: timestamp, signature: signature, body: body, now: now) == .ok)
    }

    @Test func rotationHeaderWithTwoSignatures() {
        let now = Date()
        let timestamp = String(Int(now.timeIntervalSince1970))
        let old = WebhookSignature.sign(secret: "old", timestamp: timestamp, body: body)
        let new = WebhookSignature.sign(secret: "new", timestamp: timestamp, body: body)
        #expect(WebhookSignature.verify(secret: "old", timestamp: timestamp, signature: "\(new), \(old)", body: body, now: now) == .ok)
    }

    @Test func refusals() {
        let now = Date()
        let timestamp = String(Int(now.timeIntervalSince1970))
        let signature = WebhookSignature.sign(secret: "s3cret", timestamp: timestamp, body: body)
        #expect(WebhookSignature.verify(secret: "other", timestamp: timestamp, signature: signature, body: body, now: now) == .badSignature)
        #expect(WebhookSignature.verify(secret: "s3cret", timestamp: nil, signature: signature, body: body, now: now) == .missing)
        #expect(WebhookSignature.verify(secret: "s3cret", timestamp: "12x", signature: signature, body: body, now: now) == .staleTimestamp)
        let old = String(Int(now.timeIntervalSince1970) - 600)
        #expect(WebhookSignature.verify(secret: "s3cret", timestamp: old, signature: WebhookSignature.sign(secret: "s3cret", timestamp: old, body: body), body: body, now: now) == .staleTimestamp)
        var tampered = body
        tampered.append(0x20)
        #expect(WebhookSignature.verify(secret: "s3cret", timestamp: timestamp, signature: signature, body: tampered, now: now) == .badSignature)
    }

    @Test func eventParses() throws {
        let event = try #require(ContentEvent.parse(body))
        #expect(event.event == "publish")
        #expect(event.objectId == 58)
        #expect(ContentEvent.parse(Data("{}".utf8)) == nil)
    }
}

@Suite("Cache tags")
struct CacheTagTests {
    @Test func publishEvent() {
        var event = ContentEvent(id: "1", event: "publish", objectId: 58, nodeIds: [60], parentNodeIds: [2], pathStrings: ["/1/2/60/"])
        event.purgeTags = ["custom-tag", "Bad Tag"]
        let tags = CacheTags.forEvent(event)
        #expect(tags.contains("c58"))
        #expect(tags.contains("l60"))
        #expect(tags.contains("pl2"))
        #expect(tags.contains("p60"))
        #expect(tags.contains("dq"))
        #expect(tags.contains("custom-tag"))
        #expect(!tags.contains("Bad Tag"))
        #expect(!tags.contains("p1"))
    }

    @Test func clearAndPing() {
        #expect(CacheTags.forEvent(ContentEvent(id: "1", event: "clear")) == ["ez-all"])
        #expect(CacheTags.forEvent(ContentEvent(id: "2", event: "ping")).isEmpty)
    }

    @Test func pageTags() {
        #expect(CacheTags.forPage(contentId: 63, locationId: 62, pathString: "/1/2/61/62/", listing: true) == ["c63", "l62", "p2", "p61", "p62", "pl62"])
    }

    @Test func headerParsing() {
        #expect(CacheTags.parseHeader("c57 l2, dq  NOPE") == ["c57", "l2", "dq"])
        #expect(CacheTags.parseHeader(nil).isEmpty)
    }
}

@Suite("Routing")
struct RoutingTests {
    @Test func patterns() {
        #expect(PathPattern("/").matches("/"))
        #expect(PathPattern("/about").matches("/about/"))
        #expect(!PathPattern("/about").matches("/about/team"))
        #expect(PathPattern("/news/*").matches("/news/one"))
        #expect(!PathPattern("/news/*").matches("/news/one/two"))
        #expect(PathPattern("/blog/**").matches("/blog"))
        #expect(PathPattern("/blog/**").matches("/blog/a/b"))
        #expect(PathPattern("/**").matches("/anything/at/all"))
        #expect(PathPattern("/blog/**").remainder(of: "/blog/a/b") == "a/b")
    }

    @Test func mostSpecificRouteWins() {
        let table = RouteTable([
            RouteConfig(path: "/**", mode: .ssr),
            RouteConfig(path: "/news/**", mode: .static),
            RouteConfig(path: "/news/archive", mode: .proxy),
        ])
        #expect(table.match("/news/archive")?.config.mode == .proxy)
        #expect(table.match("/news/2026")?.config.mode == .static)
        #expect(table.match("/about")?.config.mode == .ssr)
    }

    @Test func redirectRules() {
        #expect(PathRule.apply(from: "/old", to: "/new", path: "/old/") == "/new")
        #expect(PathRule.apply(from: "/old/*", to: "/new/*", path: "/old/a/b") == "/new/a/b")
        #expect(PathRule.apply(from: "/old/*", to: "/new/*", path: "/old") == "/new")
        #expect(PathRule.apply(from: "/old/*", to: "/landing", path: "/old/x") == "/landing")
        #expect(PathRule.apply(from: "/old/*", to: "/new/*", path: "/older") == nil)
    }

    @Test func languages() {
        let languages = [LanguageConfig(prefix: "", lang: "eng-GB"), LanguageConfig(prefix: "/de", lang: "ger-DE", siteaccess: "ger")]
        let german = LanguageRouter.split(path: "/de/about", languages: languages)
        #expect(german.language?.lang == "ger-DE")
        #expect(german.path == "/about")
        #expect(LanguageRouter.split(path: "/de", languages: languages).path == "/")
        #expect(LanguageRouter.split(path: "/design", languages: languages).language?.lang == "eng-GB")
        #expect(ViewBuilder.htmlLang("ger-DE") == "de-DE")
        #expect(ViewBuilder.htmlLang("eng-GB") == "en-GB")
    }
}

@Suite("Cache entries")
struct CacheEntryTests {
    @Test func freshness() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let entry = CachedResponse(status: 200, headers: [], body: Data("x".utf8), tags: [], policy: CachePolicy(ttl: 10, staleWhileRevalidate: 20, staleIfError: 100), storedAt: start)
        #expect(entry.freshness(now: start.addingTimeInterval(5)) == .fresh)
        #expect(entry.freshness(now: start.addingTimeInterval(15)) == .stale)
        #expect(entry.freshness(now: start.addingTimeInterval(40)) == .expired)
        #expect(entry.usableOnError(now: start.addingTimeInterval(50)))
        #expect(!entry.usableOnError(now: start.addingTimeInterval(200)))
        var purged = entry
        purged.invalidated = true
        #expect(purged.freshness(now: start.addingTimeInterval(1)) == .stale)
        let forever = CachedResponse(status: 200, headers: [], body: Data(), tags: [], policy: .staticPage, storedAt: start)
        #expect(forever.freshness(now: start.addingTimeInterval(1e9)) == .fresh)
        #expect(forever.ttl == nil)
    }

    @Test func memoryStoreEvictsAndPurgesByTag() async {
        let store = MemoryResponseStore(maxEntries: 3, maxBytes: 1 << 20)
        for index in 0 ..< 5 {
            await store.set("a|/\(index)", CachedResponse(status: 200, headers: [], body: Data("\(index)".utf8), tags: ["c\(index)"], policy: CachePolicy()))
        }
        #expect(await store.count <= 3)
        #expect(await store.get("a|/4") != nil)
        await store.set("b|/x", CachedResponse(status: 200, headers: [], body: Data(), tags: ["c4"], policy: CachePolicy()))
        #expect(await store.invalidate(site: "a", tags: ["c4"], hard: false) == 1)
        #expect(await store.get("a|/4")?.invalidated == true)
        #expect(await store.get("b|/x")?.invalidated == false)
        #expect(await store.invalidate(site: "a", tags: ["c4"], hard: true) == 1)
        #expect(await store.get("a|/4") == nil)
    }

    @Test func etagIsStable() {
        #expect(CachedResponse.etag(for: Data("hello".utf8)) == CachedResponse.etag(for: Data("hello".utf8)))
        #expect(CachedResponse.etag(for: Data("hello".utf8)) != CachedResponse.etag(for: Data("hello!".utf8)))
        #expect(EdgeResponder.etagMatches("W/\"abc\", \"def\"", "\"abc\""))
        #expect(EdgeResponder.etagMatches("*", "\"x\""))
    }
}

@Suite("Backend cluster")
struct ClusterTests {
    func cluster(_ strategy: RoutingStrategy, weights: [Int] = [1, 1, 1]) -> BackendCluster {
        var config = BackendConfig(nodes: weights.enumerated().map { BackendNodeConfig(url: "http://n\($0.offset)", weight: $0.element) }, strategy: strategy)
        config.healthCheck.unhealthyThreshold = 2
        config.healthCheck.healthyThreshold = 2
        return BackendCluster(siteID: "t", config: config)
    }

    @Test func weightedOrderFollowsWeights() {
        let c = cluster(.weighted, weights: [10, 0, 1])
        var first: [String: Int] = [:]
        for _ in 0 ..< 400 { first[c.plan()[0], default: 0] += 1 }
        #expect((first["http://n0"] ?? 0) > (first["http://n2"] ?? 0) * 3)
        #expect(first["http://n1"] == nil)
        #expect(c.plan().count == 2)
    }

    @Test func roundRobinRotates() {
        let c = cluster(.roundRobin)
        #expect(c.plan()[0] == "http://n0")
        #expect(c.plan()[0] == "http://n1")
        #expect(c.plan()[0] == "http://n2")
    }

    @Test func leastLatencyPrefersFastNodes() {
        let c = cluster(.leastLatency)
        c.record(node: "http://n0", success: true, latencyMs: 80)
        c.record(node: "http://n1", success: true, latencyMs: 5)
        c.record(node: "http://n2", success: true, latencyMs: 40)
        #expect(c.plan() == ["http://n1", "http://n2", "http://n0"])
    }

    @Test func failuresTakeANodeOutAndProbesBringItBack() {
        let c = cluster(.roundRobin)
        c.record(node: "http://n0", success: false, latencyMs: nil)
        #expect(c.status[0].healthy)
        c.record(node: "http://n0", success: false, latencyMs: nil)
        #expect(!c.status[0].healthy)
        #expect(c.plan().last == "http://n0")
        c.recordProbe(node: "http://n0", success: true, latencyMs: 3)
        #expect(!c.status[0].healthy)
        c.recordProbe(node: "http://n0", success: true, latencyMs: 3)
        #expect(c.status[0].healthy)
    }

    @Test func executeFailsOverAndStopsOnFinalErrors() async throws {
        let c = cluster(.roundRobin)
        let answer = try await c.execute { node -> String in
            if node == "http://n0" { throw BackendHTTPError(status: 503, body: Data(), headers: []) }
            return node
        }
        #expect(answer == "http://n1")
        await #expect(throws: BackendHTTPError.self) {
            _ = try await c.execute { _ -> String in throw BackendHTTPError(status: 404, body: Data(), headers: []) }
        }
        await #expect(throws: BackendUnavailableError.self) {
            _ = try await c.execute { _ -> String in throw BackendHTTPError(status: 502, body: Data(), headers: []) }
        }
    }

    @Test func rateLimiterRefillsOverTime() {
        let limiter = RateLimiter(config: RateLimitConfig(requestsPerMinute: 60, burst: 2))
        let now = Date()
        #expect(limiter.take(client: "a", now: now).allowed)
        #expect(limiter.take(client: "a", now: now).allowed)
        let refused = limiter.take(client: "a", now: now)
        #expect(!refused.allowed)
        #expect(refused.retryAfter == 1)
        #expect(limiter.take(client: "b", now: now).allowed)
        #expect(limiter.take(client: "a", now: now.addingTimeInterval(1.1)).allowed)
    }
}

@Suite("Configuration")
struct ConfigurationTests {
    @Test func defaultsFillIn() throws {
        let json = #"{"sites":[{"id":"main","backend":{"url":"https://cms.example"}}]}"#
        let config = try ConfigLoader.decode(Data(json.utf8), baseDirectory: "/srv/edge")
        let site = try #require(config.sites.first)
        #expect(config.server.port == 8080)
        #expect(config.server.dataDirectory == "/srv/edge/var")
        #expect(site.hosts == ["*"])
        #expect(site.backend.nodes.count == 1)
        #expect(site.backend.strategy == .weighted)
        #expect(site.routes == RouteConfig.defaults)
        #expect(site.templates == "/srv/edge/sites/main/templates")
        #expect(site.security.contentSecurityPolicy != nil)
    }

    @Test func nullTurnsAHeaderOff() throws {
        let json = #"{"sites":[{"id":"main","backend":{"url":"https://cms.example"},"security":{"contentSecurityPolicy":null}}]}"#
        let config = try ConfigLoader.decode(Data(json.utf8), baseDirectory: "/")
        #expect(config.sites[0].security.contentSecurityPolicy == nil)
        #expect(config.sites[0].security.frameOptions == "SAMEORIGIN")
    }

    @Test func invalidConfigurationsAreRefused() {
        let cases = [
            #"{"sites":[]}"#,
            #"{"sites":[{"id":"Bad Id","backend":{"url":"https://cms.example"}}]}"#,
            #"{"sites":[{"id":"a","backend":{"url":"ftp://cms.example"}}]}"#,
            #"{"sites":[{"id":"a","backend":{"nodes":[]}}]}"#,
            #"{"sites":[{"id":"a","backend":{"url":"https://x"},"routes":[{"path":"/m","mode":"api"}]}]}"#,
            #"{"sites":[{"id":"a","backend":{"url":"https://x"},"webhook":{}}]}"#,
            #"{"sites":[{"id":"a","hosts":["x"],"backend":{"url":"https://x"}},{"id":"b","hosts":["x"],"backend":{"url":"https://y"}}]}"#,
        ]
        for json in cases {
            #expect(throws: ConfigError.self) { try ConfigLoader.decode(Data(json.utf8), baseDirectory: "/") }
        }
    }

    @Test func graphQLReadDetection() {
        #expect(GraphQLText.isRead("{ content(id: 1) { name } }"))
        #expect(GraphQLText.isRead("query Q { search(q: \"x\") { totalCount } } # mutation in a comment"))
        #expect(!GraphQLText.isRead("mutation { publishDraft(id: 1) { status } }"))
        #expect(!GraphQLText.isRead("subscription { contentEvents { id } }"))
    }

    @Test func deployPlans() {
        let rsync = Deployer.plan(.init(target: .rsync, projectDirectory: "/p", destination: "edge@host:/srv/edge", reloadURL: "https://e/_edge/admin/reload"))
        #expect(rsync.first == ["rsync", "-az", "--exclude", ".git", "--exclude", ".build", "/p/", "edge@host:/srv/edge"])
        #expect(rsync.last?.first == "curl")
        let docker = Deployer.plan(.init(target: .docker, projectDirectory: ".", destination: "ghcr.io/x/site:1"))
        #expect(docker.map { $0[1] } == ["build", "push"])
    }

    @Test func templateNamesAreSafe() {
        #expect(SiteRenderer.isSafe("content/article"))
        #expect(!SiteRenderer.isSafe("../etc/passwd"))
        #expect(!SiteRenderer.isSafe("/abs"))
        #expect(!SiteRenderer.isSafe("a b"))
        #expect(PreviewController.safePath("//evil.example") == "/")
        #expect(PreviewController.safePath("https://evil.example") == "/")
        #expect(PreviewController.safePath("/about?x=1") == "/about?x=1")
        #expect(PassThrough.backendPath(of: "https://public.example/var/a.jpg?v=1") == "/var/a.jpg?v=1")
        #expect(PassThrough.backendPath(of: "javascript:alert(1)") == nil)
    }
}
