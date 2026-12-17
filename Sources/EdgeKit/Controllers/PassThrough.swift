// SPDX-License-Identifier: GPL-2.0-or-later

import Crypto
import Foundation
import Vapor

extension EdgeRuntime {
    /// A request to the backend through the cluster: failover on no answer, timeouts, 5xx and 429; `attempts: 1` for
    /// requests that must not be repeated.
    public func backendSend(site: SiteRuntime, method: HTTPMethod, path: String, headers: HTTPHeaders, body: ByteBuffer? = nil, attempts: Int? = nil) async throws -> ClientResponse {
        let client = self.client
        let timeout = site.config.backend.timeoutSeconds
        return try await site.cluster.execute(attempts: attempts, metrics: metrics) { node in
            var built = ClientRequest(method: method, url: URI(string: node + path), headers: headers, body: body)
            built.timeout = .milliseconds(Int64(timeout * 1000))
            let request = built
            let response = try await client.send(request).get()
            let status = Int(response.status.code)
            if status >= 500 || status == 429 {
                throw BackendHTTPError(status: status, body: response.body.map { Data($0.readableBytesView) } ?? Data(), headers: response.headers.map { ($0.name, $0.value) })
            }
            return response
        }
    }

    /// The headers of a backend request on behalf of a visitor: language and siteaccess, and the configured key unless
    /// the visitor sent credentials of their own.
    func backendHeaders(site: SiteRuntime, language: LanguageConfig?, from req: Request?, forward: [HTTPHeaders.Name] = [.accept]) -> HTTPHeaders {
        var headers = HTTPHeaders()
        for (name, value) in site.gateway.backendHeaders(language: language) {
            headers.replaceOrAdd(name: name, value: value)
        }
        if let req {
            for name in forward {
                for value in req.headers[name] { headers.add(name: name, value: value) }
            }
            if let authorization = req.headers.first(name: .authorization) {
                headers.replaceOrAdd(name: .authorization, value: authorization)
            }
        }
        return headers
    }
}

/// The routes that pass through to the backend: API (BFF), GraphQL, files and images.
struct PassThrough: Sendable {
    let runtime: EdgeRuntime

    var responder: EdgeResponder { EdgeResponder(runtime: runtime) }

    // MARK: CORS

    func corsHeaders(_ req: Request, site: SiteRuntime) -> HTTPHeaders {
        var headers = HTTPHeaders()
        guard let origin = req.headers.first(name: .origin), !site.config.corsOrigins.isEmpty else { return headers }
        if site.config.corsOrigins.contains("*") {
            headers.replaceOrAdd(name: .accessControlAllowOrigin, value: "*")
        } else if site.config.corsOrigins.contains(origin) {
            headers.replaceOrAdd(name: .accessControlAllowOrigin, value: origin)
            headers.replaceOrAdd(name: .vary, value: "Origin")
        }
        return headers
    }

    func preflight(_ req: Request, site: SiteRuntime) -> Response {
        var headers = corsHeaders(req, site: site)
        headers.replaceOrAdd(name: .accessControlAllowMethods, value: "GET, POST, OPTIONS")
        headers.replaceOrAdd(name: .accessControlAllowHeaders, value: "Content-Type, Authorization, X-Siteaccess")
        headers.replaceOrAdd(name: .accessControlMaxAge, value: "600")
        return Response(status: .noContent, headers: headers)
    }

    func withCORS(_ response: Response, _ req: Request, site: SiteRuntime) -> Response {
        for (name, value) in corsHeaders(req, site: site) {
            response.headers.replaceOrAdd(name: name, value: value)
        }
        return response
    }

    // MARK: API (backend for frontend)

    func api(_ req: Request, site: SiteRuntime, route: RouteConfig, pattern: PathPattern, contentPath: String, language: LanguageConfig?) async -> Response {
        if req.method == .OPTIONS { return preflight(req, site: site) }
        guard req.method == .GET || req.method == .HEAD else { return methodNotAllowed("GET, HEAD, OPTIONS") }
        guard let api = route.api else { return plain(.internalServerError, "API route without operation") }
        let query = req.url.query.map(EdgeResponder.sortedQuery) ?? ""
        let key = "\(site.config.id)|api|\(language?.lang ?? "")|\(req.url.path)?\(query)"
        let policy = route.cache ?? site.config.cache
        let gateway = site.gateway
        let params = APIParameters(
            path: req.query[String.self, at: "path"],
            id: req.query[Int.self, at: "id"],
            q: req.query[String.self, at: "q"],
            classes: req.query[String.self, at: "class"],
            limit: req.query[Int.self, at: "limit"],
            offset: req.query[Int.self, at: "offset"],
            remainder: pattern.remainder(of: contentPath)
        )
        let builder = ViewBuilder(site: site.config, language: language)
        let aliases = api.imageAliases ?? builder.imageAliases
        let response = await responder.serveCached(req, site: site, key: key, store: runtime.cache) {
            try await PassThrough.runAPI(api: api, params: params, gateway: gateway, language: language, aliases: aliases, policy: policy)
        }
        return withCORS(response, req, site: site)
    }

    struct APIParameters: Sendable {
        var path: String?
        var id: Int?
        var q: String?
        var classes: String?
        var limit: Int?
        var offset: Int?
        var remainder: String
    }

    static func runAPI(api: APIRouteConfig, params: APIParameters, gateway: ContentGateway, language: LanguageConfig?, aliases: String?, policy: CachePolicy) async throws -> CachedResponse {
        let encoder = JSONEncoder.edge
        let json = [HeaderField("Content-Type", "application/json; charset=utf-8")]
        func problem(_ status: Int, _ detail: String) -> CachedResponse {
            let body = (try? JSONSerialization.data(withJSONObject: ["type": "about:blank", "title": detail, "status": status], options: [.sortedKeys])) ?? Data()
            return CachedResponse(status: status, headers: [HeaderField("Content-Type", "application/problem+json")], body: body, tags: [], policy: CachePolicy(ttl: 0, staleWhileRevalidate: 0, staleIfError: 0))
        }
        let limit = min(max(params.limit ?? 20, 1), 100)
        let offset = max(params.offset ?? 0, 0)
        do {
            switch api.operation {
            case .resolve:
                let path = params.path ?? ("/" + params.remainder)
                guard let content = try await gateway.resolveIfExists(path: path, language: language, imageAliases: aliases) else {
                    return problem(404, "Not found")
                }
                let body = try pick(encoder.encode(content), keys: api.pick, page: false)
                return CachedResponse(status: 200, headers: json, body: body, tags: CacheTags.forPage(contentId: content.id, locationId: content.location.id, pathString: content.location.pathString, listing: false), policy: policy)
            case .location:
                guard let id = api.locationId ?? params.id else { return problem(400, "id is required") }
                let content = try await gateway.location(id: id, language: language, imageAliases: aliases)
                let body = try pick(encoder.encode(content), keys: api.pick, page: false)
                return CachedResponse(status: 200, headers: json, body: body, tags: CacheTags.forPage(contentId: content.id, locationId: content.location.id, pathString: content.location.pathString, listing: false), policy: policy)
            case .children:
                guard let id = api.locationId ?? params.id else { return problem(400, "id is required") }
                let page = try await gateway.children(of: id, language: language, limit: limit, offset: offset, classes: params.classes, imageAliases: aliases)
                let body = try pick(encoder.encode(page), keys: api.pick, page: true)
                return CachedResponse(status: 200, headers: json, body: body, tags: ["pl\(id)", "l\(id)"] + page.items.map { "c\($0.id)" }, policy: policy)
            case .search:
                guard let q = params.q, !q.isEmpty else { return problem(400, "q is required") }
                let page = try await gateway.search(query: q, classes: params.classes, parentLocationId: params.id, language: language, limit: limit, offset: offset, imageAliases: aliases)
                let body = try pick(encoder.encode(page), keys: api.pick, page: true)
                return CachedResponse(status: 200, headers: json, body: body, tags: ["dq"], policy: policy)
            }
        } catch let error where ExponentialErrors.isNotFound(error) {
            return problem(404, "Not found")
        } catch let error where (ExponentialErrors.status(of: error) ?? 0) >= 400 && (ExponentialErrors.status(of: error) ?? 0) < 500 {
            return problem(ExponentialErrors.status(of: error) ?? 400, "The backend refused the request")
        }
    }

    /// Keeps only `keys` of a content item, or of each item of a page.
    static func pick(_ data: Data, keys: [String], page: Bool) throws -> Data {
        guard !keys.isEmpty else { return data }
        let wanted = Set(keys)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        if page, let items = object["items"] as? [[String: Any]] {
            object["items"] = items.map { $0.filter { wanted.contains($0.key) } }
        } else if !page {
            object = object.filter { wanted.contains($0.key) }
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    // MARK: GraphQL

    func graphql(_ req: Request, site: SiteRuntime, route: RouteConfig, language: LanguageConfig?) async -> Response {
        if req.method == .OPTIONS { return preflight(req, site: site) }
        guard req.method == .GET || req.method == .POST else { return methodNotAllowed("GET, POST, OPTIONS") }
        let backendPath = route.backendPath ?? site.config.backend.graphqlPath
        let body = req.body.data
        let bodyData = body.map { Data($0.readableBytesView) } ?? Data()
        var document: String?
        if req.method == .POST {
            if let object = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                document = object["query"] as? String
            }
        } else {
            document = req.query[String.self, at: "query"]
        }
        let anonymous = req.headers.first(name: .authorization) == nil && !PassThrough.hasSession(req, previewCookie: site.config.preview.cookieName)
        // A document without `query` (a persisted query by hash) is a read too.
        let isRead = document.map(GraphQLText.isRead) ?? true
        var headers = runtime.backendHeaders(site: site, language: language, from: req, forward: [.accept, .contentType])
        if !anonymous, let cookie = req.headers.first(name: .cookie) {
            headers.replaceOrAdd(name: .cookie, value: cookie)
        }
        let path = backendPath + (req.url.query.map { "?" + $0 } ?? "")
        let method = req.method
        let runtime = self.runtime
        let policy = route.cache ?? CachePolicy(ttl: 30, staleWhileRevalidate: 60, staleIfError: 600)
        let sendHeaders = headers
        let render: @Sendable () async throws -> CachedResponse = {
            let response = try await runtime.backendSend(site: site, method: method, path: path, headers: sendHeaders, body: body, attempts: isRead ? nil : 1)
            let data = response.body.map { Data($0.readableBytesView) } ?? Data()
            var tags = CacheTags.parseHeader(response.headers.first(name: "X-Exponential-Cache-Tags"))
            if tags.isEmpty { tags = ["graphql"] }
            var fields = [HeaderField("Content-Type", response.headers.first(name: .contentType) ?? "application/json")]
            if let schema = response.headers.first(name: "X-Exponential-Schema") { fields.append(HeaderField("X-Exponential-Schema", schema)) }
            var entryPolicy = policy
            // An answer with errors is passed on but not kept.
            if data.range(of: Data("\"errors\"".utf8)) != nil { entryPolicy = CachePolicy(ttl: 0, staleWhileRevalidate: 0, staleIfError: 0) }
            let entry = CachedResponse(status: Int(response.status.code), headers: fields, body: data, tags: tags, policy: entryPolicy)
            return entry
        }
        if anonymous, isRead, !runtime.options.devMode {
            let digest = SHA256.hash(data: Data((String(describing: method) + "\n" + path + "\n" + (language?.lang ?? "") + "\n").utf8) + bodyData)
            let key = "\(site.config.id)|gql|" + digest.map { String(format: "%02x", $0) }.joined()
            let response = await responder.serveCached(req, site: site, key: key, store: runtime.cache, render: render)
            response.headers.remove(name: .setCookie)
            return withCORS(response, req, site: site)
        }
        do {
            let entry = try await render()
            var out = HTTPHeaders()
            for field in entry.headers where field.name.lowercased() != "set-cookie" { out.add(name: field.name, value: field.value) }
            out.replaceOrAdd(name: .cacheControl, value: "private, no-store")
            out.replaceOrAdd(name: "X-Edge-Cache", value: "BYPASS")
            return withCORS(Response(status: HTTPResponseStatus(statusCode: entry.status), headers: out, body: .init(data: entry.body)), req, site: site)
        } catch {
            return withCORS(graphQLFailure(error), req, site: site)
        }
    }

    func graphQLFailure(_ error: any Error) -> Response {
        runtime.logger.error("GraphQL pass-through failed: \(error)")
        let body = #"{"errors":[{"message":"The site could not be reached. Please try again in a moment.","extensions":{"code":"UNAVAILABLE"}}]}"#
        var headers = HTTPHeaders()
        headers.contentType = .json
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        headers.replaceOrAdd(name: .retryAfter, value: "10")
        return Response(status: .serviceUnavailable, headers: headers, body: .init(string: body))
    }

    /// A visitor with a session (any cookie but the preview cookie) is not anonymous.
    static func hasSession(_ req: Request, previewCookie: String) -> Bool {
        guard let cookies = req.headers.first(name: .cookie) else { return false }
        return cookies.split(separator: ";").contains { part in
            let name = part.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return !name.isEmpty && name != previewCookie && (name.lowercased().contains("sess") || name.hasPrefix("ez") || name.hasPrefix("exp"))
        }
    }

    // MARK: Files

    func proxy(_ req: Request, site: SiteRuntime, route: RouteConfig, path: String) async -> Response {
        let target = (route.backendPath ?? path) + (req.url.query.map { "?" + $0 } ?? "")
        let key = "\(site.config.id)|proxy|\(target)"
        let headers = runtime.backendHeaders(site: site, language: nil, from: nil)
        let runtime = self.runtime
        let policy = route.cache ?? site.config.cache
        return await responder.serveCached(req, site: site, key: key, store: runtime.cache) {
            let response = try await runtime.backendSend(site: site, method: .GET, path: target, headers: headers)
            var fields: [HeaderField] = []
            for name in ["Content-Type", "Last-Modified", "Content-Disposition", "Set-Cookie"] {
                if let value = response.headers.first(name: name) { fields.append(HeaderField(name, value)) }
            }
            let status = Int(response.status.code)
            if status == 404 {
                var gone = policy
                gone.ttl = min(gone.ttl, 30)
                return CachedResponse(status: 404, headers: fields, body: response.body.map { Data($0.readableBytesView) } ?? Data(), tags: ["dq"], policy: gone)
            }
            return CachedResponse(status: status, headers: fields, body: response.body.map { Data($0.readableBytesView) } ?? Data(), tags: ["proxy"], policy: policy)
        }
    }

    // MARK: Images

    /// `/_edge/image/<contentId>/<field>/<alias>`: the variation the kernel makes for that image alias, fetched from
    /// the backend (by its path, never from another host) and cached with the content's tag.
    func image(_ req: Request, site: SiteRuntime, rest: String) async -> Response {
        guard req.method == .GET || req.method == .HEAD else { return methodNotAllowed("GET, HEAD") }
        let parts = rest.split(separator: "/").map(String.init)
        guard parts.count == 3, let contentId = Int(parts[0]), contentId > 0,
              parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
              parts[2].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return plain(.notFound, "Not found")
        }
        let field = parts[1]
        let alias = parts[2]
        let images = site.config.images
        if !images.aliases.isEmpty, !images.aliases.contains(alias) {
            return plain(.notFound, "This image alias is not served here.")
        }
        let language = site.config.languages.first { $0.lang == req.query[String.self, at: "language"] }
        let lang = language?.lang ?? ""
        let key = "\(site.config.id)|img|\(contentId)/\(field)/\(alias)|\(lang)"
        let headers = runtime.backendHeaders(site: site, language: language, from: nil)
        let runtime = self.runtime
        let contentPath = site.config.backend.contentPath
        let maxAge = Double(images.maxAgeSeconds)
        let policy = CachePolicy(ttl: maxAge, staleWhileRevalidate: maxAge, staleIfError: 7 * 86_400, browserMaxAge: images.maxAgeSeconds)
        return await responder.serveCached(req, site: site, key: key, store: runtime.cache) {
            var describe = "\(contentPath)/media/images/\(contentId)/\(field)?aliases=\(alias)"
            if !lang.isEmpty { describe += "&language=\(lang)" }
            let meta = try await runtime.backendSend(site: site, method: .GET, path: describe, headers: headers)
            guard meta.status == .ok, let data = meta.body.map({ Data($0.readableBytesView) }),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let variations = object["variations"] as? [[String: Any]],
                  let variation = variations.first(where: { ($0["alias"] as? String) == alias }),
                  let address = variation["url"] as? String,
                  let target = PassThrough.backendPath(of: address) else {
                return CachedResponse(status: 404, headers: [HeaderField("Content-Type", "text/plain; charset=utf-8")], body: Data("Not found".utf8), tags: ["c\(contentId)"], policy: CachePolicy(ttl: 30, staleWhileRevalidate: 0, staleIfError: 0))
            }
            let file = try await runtime.backendSend(site: site, method: .GET, path: target, headers: headers)
            guard file.status == .ok else {
                return CachedResponse(status: 404, headers: [HeaderField("Content-Type", "text/plain; charset=utf-8")], body: Data("Not found".utf8), tags: ["c\(contentId)"], policy: CachePolicy(ttl: 30, staleWhileRevalidate: 0, staleIfError: 0))
            }
            let type = file.headers.first(name: .contentType) ?? (variation["mimeType"] as? String) ?? "application/octet-stream"
            return CachedResponse(status: 200, headers: [HeaderField("Content-Type", type)], body: file.body.map { Data($0.readableBytesView) } ?? Data(), tags: ["c\(contentId)"], policy: policy)
        }
    }

    /// The path and query of an address the kernel gave (absolute or relative); nil for anything but http(s).
    static func backendPath(of address: String) -> String? {
        if address.hasPrefix("/"), !address.hasPrefix("//") { return address }
        guard let components = URLComponents(string: address), let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery { path += "?" + query }
        return path
    }
}

/// GraphQL documents that only read.
enum GraphQLText {
    /// No `mutation` and no `subscription` anywhere outside comments (a field of that name only costs caching).
    static func isRead(_ document: String) -> Bool {
        var cleaned = ""
        var inComment = false
        for character in document {
            if character == "#" { inComment = true }
            if character == "\n" || character == "\r" { inComment = false }
            if !inComment { cleaned.append(character) }
        }
        let words = cleaned.split { !($0.isLetter || $0.isNumber || $0 == "_") }
        return !words.contains { $0 == "mutation" || $0 == "subscription" }
    }
}

extension CacheTags {
    /// The tags of an `X-Exponential-Cache-Tags` header.
    public static func parseHeader(_ value: String?) -> [String] {
        guard let value else { return [] }
        var tags: [String] = []
        for part in value.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" }) {
            let tag = String(part)
            if isValid(tag), !tags.contains(tag) { tags.append(tag) }
        }
        return tags
    }
}
