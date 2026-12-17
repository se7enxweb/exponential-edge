// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Vapor

struct SiteKey: StorageKey {
    typealias Value = SiteRuntime
}

extension Request {
    /// The site the `Host` header chose (set by `EdgeMiddleware`).
    public var edgeSite: SiteRuntime? {
        get { storage[SiteKey.self] }
        set { storage[SiteKey.self] = newValue }
    }
}

/// A page that is not there (the backend's 404 or a missing route).
struct PageNotFound: Error {}

/// Every request below the Edge's own `/_edge/` routes: the site's special paths (webhook, preview, images), its
/// redirects, rewrites and public files, then its routes by mode.
public struct EdgeResponder: Sendable {
    let runtime: EdgeRuntime

    public init(runtime: EdgeRuntime) {
        self.runtime = runtime
    }

    public func handle(_ req: Request) async throws -> Response {
        guard let site = req.edgeSite else {
            return plain(.notFound, "No site answers this host name.")
        }
        var path = req.url.path.isEmpty ? "/" : req.url.path
        if !path.hasPrefix("/") { path = "/" + path }
        let config = site.config

        if let webhook = config.webhook, path == webhook.path {
            return await WebhookController(runtime: runtime).receive(req, site: site)
        }
        if config.preview.enabled {
            if path == config.preview.path {
                return await PreviewController(runtime: runtime).enter(req, site: site)
            }
            if path == config.preview.path + "/exit" {
                return PreviewController(runtime: runtime).exit(req, site: site)
            }
        }
        if config.images.enabled, path.hasPrefix(config.images.path + "/") {
            return await PassThrough(runtime: runtime).image(req, site: site, rest: String(path.dropFirst(config.images.path.count + 1)))
        }

        for rule in config.redirects {
            if let target = PathRule.apply(from: rule.from, to: rule.to, path: path) {
                var location = target
                if let query = req.url.query, !query.isEmpty, !target.contains("?") { location += "?" + query }
                let response = Response(status: HTTPResponseStatus(statusCode: rule.status))
                response.headers.replaceOrAdd(name: .location, value: location)
                response.headers.replaceOrAdd(name: .cacheControl, value: "public, max-age=3600")
                return response
            }
        }
        for rule in config.rewrites {
            if let target = PathRule.apply(from: rule.from, to: rule.to, path: path) {
                path = target
                break
            }
        }

        if req.method == .GET || req.method == .HEAD, let file = publicFile(site: site, path: path) {
            let response = try await req.fileio.asyncStreamFile(at: file)
            response.headers.replaceOrAdd(name: .cacheControl, value: "public, max-age=3600")
            return response
        }

        let (language, contentPath) = LanguageRouter.split(path: path, languages: config.languages)
        guard let match = site.routes.match(contentPath) else {
            return await errorPage(site: site, status: .notFound, title: "Page not found", detail: nil, path: path)
        }
        let route = match.config
        switch route.mode {
        case .ssr, .static:
            guard req.method == .GET || req.method == .HEAD else { return methodNotAllowed("GET, HEAD") }
            return await page(req, site: site, route: route, path: path)
        case .api:
            return await PassThrough(runtime: runtime).api(req, site: site, route: route, pattern: match.pattern, contentPath: contentPath, language: language)
        case .graphql:
            return await PassThrough(runtime: runtime).graphql(req, site: site, route: route, language: language)
        case .proxy:
            guard req.method == .GET || req.method == .HEAD else { return methodNotAllowed("GET, HEAD") }
            return await PassThrough(runtime: runtime).proxy(req, site: site, route: route, path: path)
        }
    }

    /// A file of the site's public directory, if the path names one (no dot files, no way out of the directory).
    func publicFile(site: SiteRuntime, path: String) -> String? {
        guard let root = site.config.publicDirectory, path != "/" else { return nil }
        let segments = path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        guard !segments.isEmpty, !segments.contains(where: { $0.hasPrefix(".") || $0.contains("/") || $0.contains("\\") || $0.isEmpty }) else { return nil }
        let file = ([root] + segments).joined(separator: "/")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return file
    }

    // MARK: - Pages

    func page(_ req: Request, site: SiteRuntime, route: RouteConfig, path: String) async -> Response {
        if site.config.preview.enabled, let token = PreviewController.token(req, cookie: site.config.preview.cookieName) {
            return await PreviewController(runtime: runtime).page(req, site: site, route: route, path: path, token: token)
        }
        let isStatic = route.mode == .static
        let store: any ResponseStore = isStatic ? runtime.staticStore : runtime.cache
        var key = site.config.id + "|" + path
        if !isStatic, let query = req.url.query, !query.isEmpty {
            key += "?" + EdgeResponder.sortedQuery(query)
        }
        let runtime = self.runtime
        return await serveCached(req, site: site, key: key, store: store, brotli: isStatic) {
            try await runtime.renderPage(site: site, route: route, requestPath: path)
        }
    }

    static func sortedQuery(_ query: String) -> String {
        query.split(separator: "&").map(String.init).sorted().joined(separator: "&")
    }

    /// The cache flow every cacheable route shares: fresh entries are served, stale ones are served while a new one is
    /// made in the background, expired ones are made again first (and stand in if that fails within
    /// `staleIfError`). Requests for a key that is being made wait for that render instead of starting their own.
    func serveCached(_ req: Request, site: SiteRuntime, key: String, store: any ResponseStore, brotli: Bool = false, render: @escaping @Sendable () async throws -> CachedResponse) async -> Response {
        let runtime = self.runtime
        let useCache = !runtime.options.devMode
        let id = site.config.id
        let maxBody = runtime.snapshot.config.cache.maxBodyBytes
        @Sendable func renderAndStore() async throws -> CachedResponse {
            try await runtime.inflight.run(key) {
                let fresh = try await render()
                if useCache, EdgeResponder.isCacheable(fresh, maxBody: maxBody, staticStore: store is StaticStore) {
                    await store.set(key, fresh)
                    runtime.metrics.increment("edge_cache_events_total", ["site": id, "event": "store"])
                }
                return fresh
            }
        }

        if useCache, let entry = await store.get(key) {
            switch entry.freshness() {
            case .fresh:
                return await respond(req, site: site, entry: entry, cacheStatus: brotli ? "STATIC" : "HIT", key: key, store: store, brotli: brotli)
            case .stale:
                if !(await runtime.inflight.isRunning(key)) {
                    await runtime.background.spawn {
                        do {
                            _ = try await renderAndStore()
                            runtime.metrics.increment("edge_cache_events_total", ["site": id, "event": "revalidated"])
                        } catch {
                            runtime.logger.warning("background revalidation of \(key) failed: \(error)")
                        }
                    }
                }
                return await respond(req, site: site, entry: entry, cacheStatus: "STALE", key: key, store: store, brotli: brotli)
            case .expired:
                do {
                    let fresh = try await renderAndStore()
                    return await respond(req, site: site, entry: fresh, cacheStatus: "EXPIRED", key: key, store: store, brotli: false)
                } catch {
                    if entry.usableOnError() {
                        return await respond(req, site: site, entry: entry, cacheStatus: "STALE-IF-ERROR", key: key, store: store, brotli: brotli)
                    }
                    return await failure(error, site: site, path: req.url.path)
                }
            }
        }
        do {
            let fresh = try await renderAndStore()
            return await respond(req, site: site, entry: fresh, cacheStatus: useCache ? "MISS" : "BYPASS", key: key, store: store, brotli: false)
        } catch {
            return await failure(error, site: site, path: req.url.path)
        }
    }

    static func isCacheable(_ entry: CachedResponse, maxBody: Int, staticStore: Bool) -> Bool {
        guard entry.body.count <= maxBody else { return false }
        if let ttl = entry.ttl, ttl <= 0, (entry.staleWhileRevalidate ?? 0) <= 0, (entry.staleIfError ?? 0) <= 0 { return false }
        if staticStore { return entry.status == 200 }
        return [200, 203, 204, 300, 301, 404, 410].contains(entry.status) && !entry.headers.contains { $0.name.lowercased() == "set-cookie" }
    }

    /// The response of a cache entry, with validators, cache headers, and 304 for a matching `If-None-Match`.
    func respond(_ req: Request, site: SiteRuntime, entry: CachedResponse, cacheStatus: String, key: String, store: any ResponseStore, brotli: Bool, privateResponse: Bool = false) async -> Response {
        var headers = HTTPHeaders()
        for field in entry.headers { headers.add(name: field.name, value: field.value) }
        headers.replaceOrAdd(name: .eTag, value: entry.etag)
        headers.replaceOrAdd(name: "X-Edge-Cache", value: cacheStatus)
        headers.replaceOrAdd(name: .vary, value: "Accept-Encoding")
        if privateResponse || runtime.options.devMode {
            headers.replaceOrAdd(name: .cacheControl, value: "private, no-store")
        } else if entry.status >= 500 {
            headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        } else {
            var value = "public, max-age=\(entry.browserMaxAge)"
            if let swr = entry.staleWhileRevalidate { value += ", stale-while-revalidate=\(Int(swr))" }
            headers.replaceOrAdd(name: .cacheControl, value: value)
            let age = max(0, Int(Date().timeIntervalSince(entry.storedAt)))
            headers.replaceOrAdd(name: .age, value: String(age))
        }
        if site.config.emitCacheTags, !entry.tags.isEmpty {
            headers.replaceOrAdd(name: "Cache-Tag", value: entry.tags.joined(separator: ","))
        }
        if let match = req.headers.first(name: .ifNoneMatch), EdgeResponder.etagMatches(match, entry.etag), entry.status == 200 {
            let response = Response(status: .notModified, headers: headers)
            response.headers.remove(name: .contentType)
            return response
        }
        var body = entry.body
        if brotli, let accept = req.headers.first(name: .acceptEncoding), accept.lowercased().contains("br"),
           let staticStore = store as? StaticStore, let compressed = await staticStore.brotli(key) {
            body = compressed
            headers.replaceOrAdd(name: .contentEncoding, value: "br")
            headers.responseCompression = .disable
        }
        if runtime.options.devMode, headers.first(name: .contentType)?.hasPrefix("text/html") == true {
            body = EdgeResponder.injectLiveReload(body)
        }
        return Response(status: HTTPResponseStatus(statusCode: entry.status), headers: headers, body: .init(data: body))
    }

    static func etagMatches(_ header: String, _ etag: String) -> Bool {
        if header.trimmingCharacters(in: .whitespaces) == "*" { return true }
        return header.split(separator: ",").contains { candidate in
            var value = candidate.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("W/") { value.removeFirst(2) }
            return value == etag
        }
    }

    static let liveReload = """
    <script>(function(){var v=null;setInterval(function(){fetch('/_edge/dev/version',{cache:'no-store'}).then(function(r){return r.text()}).then(function(t){if(v!==null&&t!==v){location.reload()}v=t}).catch(function(){})},1000)})();</script>
    """

    static func injectLiveReload(_ body: Data) -> Data {
        guard var html = String(data: body, encoding: .utf8) else { return body }
        if let range = html.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
            html.insert(contentsOf: liveReload, at: range.lowerBound)
        } else {
            html += liveReload
        }
        return Data(html.utf8)
    }

    // MARK: - Errors

    /// The answer when nothing could be served: 503 when the backend is down, 404, else 500; never cached.
    func failure(_ error: any Error, site: SiteRuntime, path: String) async -> Response {
        if error is PageNotFound {
            return await errorPage(site: site, status: .notFound, title: "Page not found", detail: nil, path: path)
        }
        if error is BackendUnavailableError || error is BackendTimeoutError {
            runtime.logger.error("\(error)")
            let response = await errorPage(site: site, status: .serviceUnavailable, title: "Temporarily unavailable", detail: "The site could not be reached. Please try again in a moment.", path: path)
            response.headers.replaceOrAdd(name: .retryAfter, value: "10")
            return response
        }
        if let abort = error as? any AbortError {
            return plain(abort.status, abort.reason)
        }
        runtime.logger.error("request for \(path) failed: \(error)")
        return await errorPage(site: site, status: .internalServerError, title: "Something went wrong", detail: nil, path: path)
    }

    func errorPage(site: SiteRuntime, status: HTTPResponseStatus, title: String, detail: String?, path: String) async -> Response {
        do {
            let body = try await runtime.renderError(site: site, status: Int(status.code), title: title, detail: detail, requestPath: path)
            var headers = HTTPHeaders()
            headers.contentType = .html
            headers.replaceOrAdd(name: .cacheControl, value: "no-store")
            var data = body
            if runtime.options.devMode { data = EdgeResponder.injectLiveReload(data) }
            return Response(status: status, headers: headers, body: .init(data: data))
        } catch {
            runtime.logger.error("error template failed: \(error)")
            return plain(status, title)
        }
    }
}

func plain(_ status: HTTPResponseStatus, _ text: String) -> Response {
    var headers = HTTPHeaders()
    headers.contentType = .plainText
    headers.replaceOrAdd(name: .cacheControl, value: "no-store")
    return Response(status: status, headers: headers, body: .init(string: text))
}

func methodNotAllowed(_ allow: String) -> Response {
    let response = plain(.methodNotAllowed, "Method not allowed")
    response.headers.replaceOrAdd(name: .allow, value: allow)
    return response
}

extension EdgeRuntime {
    /// The cache policy of a route: its own, else the site's; static routes keep pages until the webhook (or their
    /// `revalidateSeconds`).
    func policy(site: SiteRuntime, route: RouteConfig) -> CachePolicy {
        if route.mode == .static {
            var policy = CachePolicy.staticPage
            if let seconds = route.revalidateSeconds {
                policy.ttl = seconds
                policy.staleWhileRevalidate = .infinity
            }
            policy.browserMaxAge = route.cache?.browserMaxAge ?? 0
            return policy
        }
        return route.cache ?? site.config.cache
    }

    /// Renders the page at a request path (with its language prefix): the content the path resolves to, its children
    /// when the route lists them, through the site's templates. A path the backend does not know gives a 404 page
    /// tagged `dq`, so the next content change clears it.
    public func renderPage(site: SiteRuntime, route: RouteConfig, requestPath: String) async throws -> CachedResponse {
        let (language, contentPath) = LanguageRouter.split(path: requestPath, languages: site.config.languages)
        let builder = ViewBuilder(site: site.config, language: language)
        let policy = policy(site: site, route: route)
        guard let content = try await site.gateway.resolveIfExists(path: contentPath, language: language, imageAliases: builder.imageAliases) else {
            let body = try await renderError(site: site, status: 404, title: "Page not found", detail: nil, requestPath: requestPath)
            var notFound = policy
            if notFound.ttl.isFinite { notFound.ttl = min(notFound.ttl, 60) } else { notFound.ttl = 60 }
            notFound.staleWhileRevalidate = 0
            return CachedResponse(status: 404, headers: [HeaderField("Content-Type", "text/html; charset=utf-8")], body: body, tags: ["dq"], policy: notFound)
        }
        let view = builder.content(content)
        var children: [ContentView] = []
        var total = 0
        if let options = route.children {
            let page = try await site.gateway.children(of: content.location.id, language: language, limit: options.limit, classes: options.classes, imageAliases: builder.imageAliases)
            children = page.items.map { builder.content($0) }
            total = page.total
        }
        let context = PageContext(
            site: builder.siteView(path: requestPath),
            page: PageView(path: requestPath, mode: route.mode.rawValue, preview: false, generatedAt: ISO8601DateFormatter().string(from: Date()), edgeVersion: EdgeVersion.current),
            content: view,
            children: children,
            childrenTotal: total,
            error: nil
        )
        let template = site.renderer.template(route: route, content: view)
        let buffer = try await site.renderer.render(template, context: context, on: eventLoopGroup.any())
        let tags = CacheTags.forPage(contentId: content.id, locationId: content.location.id, pathString: content.location.pathString, listing: route.children != nil)
        return CachedResponse(status: 200, headers: [HeaderField("Content-Type", "text/html; charset=utf-8")], body: Data(buffer.readableBytesView), tags: tags, policy: policy)
    }

    /// The `error` template of a site.
    public func renderError(site: SiteRuntime, status: Int, title: String, detail: String?, requestPath: String) async throws -> Data {
        let (language, _) = LanguageRouter.split(path: requestPath, languages: site.config.languages)
        let builder = ViewBuilder(site: site.config, language: language)
        let context = PageContext(
            site: builder.siteView(path: requestPath),
            page: PageView(path: requestPath, mode: "error", preview: false, generatedAt: ISO8601DateFormatter().string(from: Date()), edgeVersion: EdgeVersion.current),
            content: nil,
            children: [],
            childrenTotal: 0,
            error: ErrorView(status: status, title: title, detail: detail)
        )
        let buffer = try await site.renderer.render("error", context: context, on: eventLoopGroup.any())
        return Data(buffer.readableBytesView)
    }
}
