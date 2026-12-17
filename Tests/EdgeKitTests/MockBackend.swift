// SPDX-License-Identifier: GPL-2.0-or-later

import EdgeKit
import Foundation
import Vapor

/// A piece of content the mock installation serves.
struct MockItem: Sendable {
    var id: Int
    var locationId: Int
    var parentId: Int
    var name: String
    var classIdentifier: String = "article"
    var urlAlias: String
    var body: String = "<p>Body</p>"
    var children: [Int] = []
    var pathString: String = "/1/2/"

    func json(lang: String?, node: String) -> [String: Any] {
        [
            "id": id,
            "remoteId": "remote-\(id)",
            "classIdentifier": classIdentifier,
            "className": classIdentifier.capitalized,
            "name": lang == "ger-DE" ? "\(name) (de)" : name,
            "language": lang ?? "eng-GB",
            "languages": ["eng-GB", "ger-DE"],
            "mainLanguage": "eng-GB",
            "published": "2026-01-02T03:04:05.000Z",
            "modified": "2026-01-02T03:04:05.000Z",
            "ownerId": 14,
            "sectionId": 1,
            "mainLocationId": locationId,
            "url": "https://backend.example/\(urlAlias)",
            "location": [
                "id": locationId,
                "remoteId": "loc-\(locationId)",
                "parentId": parentId,
                "contentId": id,
                "depth": pathString.split(separator: "/").count - 1,
                "pathString": pathString,
                "priority": 0,
                "hidden": false,
                "invisible": false,
                "urlAlias": urlAlias,
                "href": "/api/content/v1/locations/\(locationId)",
                "childrenHref": "/api/content/v1/locations/\(locationId)/children",
            ] as [String: Any],
            "href": "/api/content/v1/content/\(id)",
            "fields": [
                "title": name,
                "body": ["html": body, "text": "Body", "xml": "<section/>", "links": [] as [Any]] as [String: Any],
                "image": ["alt": "A picture", "url": "/var/storage/images/\(id)/original.jpg", "width": 800, "height": 600, "mimeType": "image/jpeg",
                          "variations": [["alias": "large", "url": "/var/storage/images/\(id)/large.jpg", "width": 640, "height": 480, "mimeType": "image/jpeg"]]] as [String: Any],
                "served_by": node,
            ] as [String: Any],
        ]
    }
}

/// The mutable state of a mock installation, shared with the tests.
final class MockState: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [Int: MockItem] = [:]
    private var _hits: [String: Int] = [:]
    private var _failing = false
    private var _healthy = true
    private var _headers: [String: String] = [:]

    func with<T>(_ body: (MockState) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(self)
    }

    var items: [Int: MockItem] {
        get { lock.lock(); defer { lock.unlock() }; return _items }
        set { lock.lock(); _items = newValue; lock.unlock() }
    }

    var failing: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failing }
        set { lock.lock(); _failing = newValue; lock.unlock() }
    }

    var healthy: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _healthy }
        set { lock.lock(); _healthy = newValue; lock.unlock() }
    }

    var lastHeaders: [String: String] {
        lock.lock(); defer { lock.unlock() }
        return _headers
    }

    func hit(_ key: String, headers: HTTPHeaders) {
        lock.lock(); defer { lock.unlock() }
        _hits[key, default: 0] += 1
        _hits["*", default: 0] += 1
        var seen: [String: String] = [:]
        for (name, value) in headers { seen[name.lowercased()] = value }
        _headers = seen
    }

    func hits(_ key: String = "*") -> Int {
        lock.lock(); defer { lock.unlock() }
        return _hits[key] ?? 0
    }

    func rename(location: Int, to name: String) {
        lock.lock(); defer { lock.unlock() }
        if let key = _items.first(where: { $0.value.locationId == location })?.key {
            _items[key]?.name = name
        }
    }

    static func sample() -> [Int: MockItem] {
        let home = MockItem(id: 57, locationId: 2, parentId: 1, name: "Home", classIdentifier: "folder", urlAlias: "", children: [60, 61], pathString: "/1/2/")
        let about = MockItem(id: 58, locationId: 60, parentId: 2, name: "About us", urlAlias: "about", pathString: "/1/2/60/")
        let news = MockItem(id: 59, locationId: 61, parentId: 2, name: "News", classIdentifier: "folder", urlAlias: "news", children: [62], pathString: "/1/2/61/")
        let story = MockItem(id: 63, locationId: 62, parentId: 61, name: "First story", urlAlias: "news/first-story", pathString: "/1/2/61/62/")
        return [57: home, 58: about, 59: news, 63: story]
    }
}

/// A stand-in for an Exponential installation, on a real port: the content REST API (resolve, locations, children,
/// search, media images), GraphQL (preview tokens and a plain query) and a health probe.
final class MockBackend: @unchecked Sendable {
    let app: Application
    let state: MockState
    let name: String
    private(set) var port = 0

    var url: String { "http://127.0.0.1:\(port)" }

    private init(app: Application, state: MockState, name: String) {
        self.app = app
        self.state = state
        self.name = name
    }

    static func start(name: String, state: MockState = MockState()) async throws -> MockBackend {
        if state.items.isEmpty { state.items = MockState.sample() }
        let app = try await Application.make(.testing)
        app.logger.logLevel = .error
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = 0
        let backend = MockBackend(app: app, state: state, name: name)
        backend.routes()
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        backend.port = app.http.server.shared.localAddress?.port ?? 0
        return backend
    }

    func stop() async throws {
        await app.server.shutdown()
        try await app.asyncShutdown()
    }

    static func json(_ object: Any, status: HTTPResponseStatus = .ok, headers extra: [String: String] = [:]) -> Response {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        var headers = HTTPHeaders()
        headers.contentType = .json
        for (name, value) in extra { headers.replaceOrAdd(name: name, value: value) }
        return Response(status: status, headers: headers, body: .init(data: data))
    }

    static func problem(_ status: Int, _ code: String) -> Response {
        json(["type": "about:blank", "title": code, "status": status, "code": code] as [String: Any], status: HTTPResponseStatus(statusCode: status))
    }

    func item(location: Int) -> MockItem? {
        state.items.values.first { $0.locationId == location }
    }

    private func routes() {
        let state = self.state
        let name = self.name
        let backend = self
        app.middleware.use(FailingMiddleware(state: state))
        let api = app.grouped("api", "content", "v1")
        api.get("health", "ready") { req -> Response in
            state.hit("health", headers: req.headers)
            return state.healthy ? MockBackend.json(["status": "ok"]) : MockBackend.json(["status": "fail"], status: .serviceUnavailable)
        }
        api.get("resolve") { req -> Response in
            state.hit("resolve", headers: req.headers)
            let path = (req.query[String.self, at: "path"] ?? "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let item = state.items.values.first(where: { $0.urlAlias == path }) else { return MockBackend.problem(404, "not_found") }
            return MockBackend.json(item.json(lang: req.query[String.self, at: "lang"], node: name))
        }
        api.get("locations", ":id") { req -> Response in
            state.hit("location", headers: req.headers)
            guard let id = req.parameters.get("id", as: Int.self), let item = backend.item(location: id) else { return MockBackend.problem(404, "not_found") }
            return MockBackend.json(item.json(lang: req.query[String.self, at: "lang"], node: name))
        }
        api.get("locations", ":id", "children") { req -> Response in
            state.hit("children", headers: req.headers)
            guard let id = req.parameters.get("id", as: Int.self), let parent = backend.item(location: id) else { return MockBackend.problem(404, "not_found") }
            let lang = req.query[String.self, at: "lang"]
            let items = parent.children.compactMap { backend.item(location: $0)?.json(lang: lang, node: name) }
            return MockBackend.json(["items": items, "total": items.count, "limit": 20, "offset": 0, "links": ["self": "/api/content/v1/locations/\(id)/children"]] as [String: Any])
        }
        api.get("search") { req -> Response in
            state.hit("search", headers: req.headers)
            let q = (req.query[String.self, at: "q"] ?? "").lowercased()
            let items = state.items.values.filter { $0.name.lowercased().contains(q) }.sorted { $0.id < $1.id }.map { $0.json(lang: nil, node: name) }
            return MockBackend.json(["items": items, "total": items.count, "limit": 20, "offset": 0, "links": ["self": "/api/content/v1/search"]] as [String: Any])
        }
        api.get("media", "images", ":id", ":field") { req -> Response in
            state.hit("media", headers: req.headers)
            let id = req.parameters.get("id") ?? "0"
            let alias = req.query[String.self, at: "aliases"] ?? "large"
            return MockBackend.json(["variations": [["alias": alias, "url": "https://public.example/var/storage/images/\(id)/\(alias).jpg?v=1", "width": 640, "height": 480, "mimeType": "image/jpeg"] as [String: Any]]])
        }
        app.get("var", "**") { req -> Response in
            state.hit("file", headers: req.headers)
            var headers = HTTPHeaders()
            headers.replaceOrAdd(name: .contentType, value: "image/jpeg")
            return Response(status: .ok, headers: headers, body: .init(string: "JPEG:\(req.url.path)"))
        }
        app.on(.POST, "api", "graphql", body: .collect(maxSize: "1mb")) { req -> Response in
            state.hit("graphql", headers: req.headers)
            let body = req.body.string ?? ""
            if body.contains("preview(") {
                if body.contains("\"good-token\"") {
                    return MockBackend.json(["data": ["preview": [
                        "id": 58, "remoteId": "remote-58", "name": "About us (draft)", "classIdentifier": "article", "className": "Article",
                        "language": "eng-GB", "url": "https://backend.example/about", "urlAlias": "/about",
                        "location": ["id": 60, "parentId": 2, "depth": 2, "pathString": "/1/2/60/", "urlAlias": "/about"] as [String: Any],
                        "intro": "Draft intro",
                    ] as [String: Any]]])
                }
                return MockBackend.json(["data": ["preview": NSNull()], "errors": [["message": "The preview token is not valid or has expired.", "extensions": ["code": "FORBIDDEN"]] as [String: Any]]] as [String: Any])
            }
            if body.contains("mutation") {
                return MockBackend.json(["data": ["publishDraft": ["status": "PUBLISHED"]]])
            }
            return MockBackend.json(["data": ["node": name]], headers: ["X-Exponential-Cache-Tags": "c57 l2 dq"])
        }
    }
}

/// While `failing` is set, every request answers 503 (a node that is up but broken).
struct FailingMiddleware: AsyncMiddleware {
    let state: MockState

    func respond(to req: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        if state.failing {
            state.hit("failed", headers: req.headers)
            return Response(status: .serviceUnavailable, body: .init(string: "down"))
        }
        return try await next.respond(to: req)
    }
}

enum TestConfig {
    /// A one-site configuration on the given backends; `adjust` changes it for one test.
    static func make(nodes: [MockBackend], weights: [Int]? = nil, dataDirectory: String = TestConfig.temporaryDirectory(), adjust: (inout SiteConfig) -> Void = { _ in }) -> EdgeConfig {
        var backend = BackendConfig(nodes: nodes.enumerated().map { BackendNodeConfig(url: $0.element.url, weight: weights?[$0.offset] ?? 1) })
        backend.timeoutSeconds = 3
        backend.healthCheck.intervalSeconds = 0.2
        var site = SiteConfig(id: "demo", hosts: ["demo.test", "*"], backend: backend)
        site.branding = Branding(name: "Demo Site")
        site.templates = nil
        adjust(&site)
        var server = ServerConfig()
        server.dataDirectory = dataDirectory
        server.accessLog = false
        return EdgeConfig(server: server, sites: [site])
    }

    static func temporaryDirectory() -> String {
        let path = NSTemporaryDirectory() + "exp-edge-test-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}
