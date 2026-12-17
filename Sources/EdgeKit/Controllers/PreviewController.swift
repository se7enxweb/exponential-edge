// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Vapor

struct PreviewTokenInvalid: Error {}

/// Draft preview with the kernel's preview tokens (GraphQL `createPreviewToken`, read with `preview(token:)`, no
/// sign-in needed). `GET <preview.path>?token=...&to=/path` checks the token, keeps it in an HttpOnly cookie and
/// redirects; pages then render uncached, and the page of the previewed content shows the draft.
struct PreviewController: Sendable {
    let runtime: EdgeRuntime

    /// The token of the preview cookie, if well formed.
    static func token(_ req: Request, cookie: String) -> String? {
        guard let value = req.cookies[cookie]?.string, isWellFormed(value) else { return nil }
        return value
    }

    static func isWellFormed(_ token: String) -> Bool {
        !token.isEmpty && token.count <= 4096 && token.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) || $0 == "_" || $0 == "." || $0 == "-"
        }
    }

    /// A path of this site to go to: starts with one `/`, no scheme, no backslash.
    static func safePath(_ value: String?) -> String {
        guard let value, value.hasPrefix("/"), !value.hasPrefix("//"), !value.contains("\\"), !value.contains("://") else { return "/" }
        return value
    }

    func enter(_ req: Request, site: SiteRuntime) async -> Response {
        guard req.method == .GET else { return methodNotAllowed("GET") }
        let preview = site.config.preview
        guard let token = req.query[String.self, at: "token"], PreviewController.isWellFormed(token) else {
            return plain(.badRequest, "a preview token is needed")
        }
        do {
            _ = try await runtime.previewContent(site: site, language: nil, token: token)
        } catch is PreviewTokenInvalid {
            return plain(.unauthorized, "the preview token is not valid or has expired")
        } catch {
            runtime.logger.warning("preview token check failed: \(error)")
            return plain(.serviceUnavailable, "the site could not check the preview token, try again")
        }
        let response = Response(status: .temporaryRedirect)
        response.headers.replaceOrAdd(name: .location, value: PreviewController.safePath(req.query[String.self, at: "to"]))
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        response.cookies[preview.cookieName] = HTTPCookies.Value(string: token, maxAge: preview.maxAgeSeconds, path: "/", isSecure: PreviewController.isSecure(req, runtime: runtime), isHTTPOnly: true, sameSite: .lax)
        return response
    }

    func exit(_ req: Request, site: SiteRuntime) -> Response {
        let response = Response(status: .temporaryRedirect)
        response.headers.replaceOrAdd(name: .location, value: PreviewController.safePath(req.query[String.self, at: "to"]))
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        response.cookies[site.config.preview.cookieName] = HTTPCookies.Value(string: "", expires: Date(timeIntervalSince1970: 0), maxAge: 0, path: "/", isSecure: PreviewController.isSecure(req, runtime: runtime), isHTTPOnly: true, sameSite: .lax)
        return response
    }

    static func isSecure(_ req: Request, runtime: EdgeRuntime) -> Bool {
        let server = runtime.snapshot.config.server
        if server.tlsCertificate != nil { return true }
        return server.trustForwardedHeaders && req.headers.first(name: "X-Forwarded-Proto")?.lowercased() == "https"
    }

    /// A page in preview mode: the draft when the token names this page's content, else the published page; never
    /// cached either way.
    func page(_ req: Request, site: SiteRuntime, route: RouteConfig, path: String, token: String) async -> Response {
        let responder = EdgeResponder(runtime: runtime)
        let (language, _) = LanguageRouter.split(path: path, languages: site.config.languages)
        do {
            let draft = try await runtime.previewContent(site: site, language: language, token: token)
            let entry: CachedResponse
            if PathRule.normalize(draft.view.url) == PathRule.normalize(path) {
                entry = try await runtime.renderPreview(site: site, route: route, requestPath: path, draft: draft.view)
            } else {
                entry = try await runtime.renderPage(site: site, route: route, requestPath: path)
            }
            return await responder.respond(req, site: site, entry: entry, cacheStatus: "PREVIEW", key: "", store: runtime.cache, brotli: false, privateResponse: true)
        } catch is PreviewTokenInvalid {
            // An expired token: show the published page and drop the cookie.
            do {
                let entry = try await runtime.renderPage(site: site, route: route, requestPath: path)
                let response = await responder.respond(req, site: site, entry: entry, cacheStatus: "BYPASS", key: "", store: runtime.cache, brotli: false, privateResponse: true)
                response.cookies[site.config.preview.cookieName] = HTTPCookies.Value(string: "", expires: Date(timeIntervalSince1970: 0), maxAge: 0, path: "/", isHTTPOnly: true, sameSite: .lax)
                return response
            } catch {
                return await responder.failure(error, site: site, path: path)
            }
        } catch {
            return await responder.failure(error, site: site, path: path)
        }
    }
}

struct PreviewDraft: Sendable {
    let view: ContentView
}

extension EdgeRuntime {
    /// Reads the version a preview token names through the backend's GraphQL end point.
    func previewContent(site: SiteRuntime, language: LanguageConfig?, token: String) async throws -> PreviewDraft {
        let selection = "id remoteId name classIdentifier className language url urlAlias location { id parentId depth pathString urlAlias } " + site.config.preview.fragment
        let payload: [String: Any] = [
            "query": "query ExponentialEdgePreview($token: String!) { preview(token: $token) { \(selection) } }",
            "variables": ["token": token],
            "operationName": "ExponentialEdgePreview",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        var headers = backendHeaders(site: site, language: language, from: nil)
        headers.replaceOrAdd(name: .contentType, value: "application/json")
        headers.replaceOrAdd(name: .accept, value: "application/json")
        let response = try await backendSend(site: site, method: .POST, path: site.config.backend.graphqlPath, headers: headers, body: ByteBuffer(bytes: data))
        guard let body = response.body, let object = try? JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any] else {
            throw PreviewTokenInvalid()
        }
        guard let dataPart = object["data"] as? [String: Any], let preview = dataPart["preview"] as? [String: Any] else {
            throw PreviewTokenInvalid()
        }
        let json = try JSONSerialization.data(withJSONObject: preview)
        guard let draft = ViewBuilder(site: site.config, language: language).preview(json: json) else { throw PreviewTokenInvalid() }
        return PreviewDraft(view: draft)
    }

    func renderPreview(site: SiteRuntime, route: RouteConfig, requestPath: String, draft: ContentView) async throws -> CachedResponse {
        let (language, _) = LanguageRouter.split(path: requestPath, languages: site.config.languages)
        let builder = ViewBuilder(site: site.config, language: language)
        let context = PageContext(
            site: builder.siteView(path: requestPath),
            page: PageView(path: requestPath, mode: route.mode.rawValue, preview: true, generatedAt: ISO8601DateFormatter().string(from: Date()), edgeVersion: EdgeVersion.current),
            content: draft,
            children: [],
            childrenTotal: 0,
            error: nil
        )
        let buffer = try await site.renderer.render(site.renderer.template(route: route, content: draft), context: context, on: eventLoopGroup.any())
        var headers = [HeaderField("Content-Type", "text/html; charset=utf-8")]
        headers.append(HeaderField("X-Edge-Preview", "1"))
        return CachedResponse(status: 200, headers: headers, body: Data(buffer.readableBytesView), tags: [], policy: CachePolicy(ttl: 0, staleWhileRevalidate: 0, staleIfError: 0))
    }
}
