// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Vapor

/// The outermost layer of every request: picks the site by `Host`, applies its rate limit, adds its security headers,
/// writes the access log line and counts the request for metrics.
public struct EdgeMiddleware: AsyncMiddleware {
    let runtime: EdgeRuntime

    public init(runtime: EdgeRuntime) {
        self.runtime = runtime
    }

    public func respond(to req: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let started = DispatchTime.now().uptimeNanoseconds
        let snapshot = runtime.snapshot
        let site = snapshot.site(host: req.headers.first(name: .host))
        req.edgeSite = site
        let path = req.url.path
        let isInternal = path.hasPrefix("/_edge/health") || path == snapshot.config.metrics.path
        let client = EdgeMiddleware.clientAddress(req, trustForwarded: snapshot.config.server.trustForwardedHeaders)

        var limited: Int?
        if let site, !isInternal, let limiter = site.limiter {
            let verdict = limiter.take(client: client)
            if !verdict.allowed { limited = verdict.retryAfter }
        }
        var response: Response
        if let retry = limited {
            response = plain(.tooManyRequests, "Too many requests. Please slow down.")
            response.headers.replaceOrAdd(name: .retryAfter, value: String(retry))
            runtime.metrics.increment("edge_rate_limited_total", ["site": site?.config.id ?? "-"])
        } else {
            do {
                response = try await next.respond(to: req)
            } catch {
                let status = (error as? any AbortError)?.status ?? .internalServerError
                response = plain(status, status == .internalServerError ? "Something went wrong" : ((error as? any AbortError)?.reason ?? status.reasonPhrase))
            }
        }

        if let site {
            EdgeMiddleware.secure(response, site: site.config, req: req, snapshot: snapshot, devMode: runtime.options.devMode)
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
        let siteID = site?.config.id ?? "-"
        let status = Int(response.status.code)
        let cacheStatus = response.headers.first(name: "X-Edge-Cache") ?? "-"
        if !isInternal {
            runtime.metrics.increment("edge_requests_total", ["site": siteID, "status": "\(status / 100)xx", "cache": cacheStatus])
            runtime.metrics.observe(site: siteID, seconds: seconds)
        }
        if snapshot.config.server.accessLog {
            let bytes = response.body.count
            let agent = req.headers.first(name: .userAgent) ?? "-"
            runtime.logger.info("\(client) \(siteID) \"\(req.method) \(req.url.string)\" \(status) \(bytes) \(String(format: "%.1f", seconds * 1000))ms cache=\(cacheStatus) \"\(agent)\"")
        }
        return response
    }

    /// The visitor's address: the first `X-Forwarded-For` entry behind a trusted proxy, else the peer.
    static func clientAddress(_ req: Request, trustForwarded: Bool) -> String {
        if trustForwarded, let forwarded = req.headers.first(name: .xForwardedFor)?.split(separator: ",").first {
            return forwarded.trimmingCharacters(in: .whitespaces)
        }
        return req.remoteAddress?.ipAddress ?? "-"
    }

    static func isHTTPS(_ req: Request, snapshot: EdgeSnapshot) -> Bool {
        if snapshot.config.server.tlsCertificate != nil { return true }
        return snapshot.config.server.trustForwardedHeaders && req.headers.first(name: "X-Forwarded-Proto")?.lowercased() == "https"
    }

    /// The site's security headers, unless the response set its own.
    static func secure(_ response: Response, site: SiteConfig, req: Request, snapshot: EdgeSnapshot, devMode: Bool) {
        let security = site.security
        func set(_ name: String, _ value: String?) {
            guard let value, !value.isEmpty, !response.headers.contains(name: name) else { return }
            response.headers.replaceOrAdd(name: name, value: value)
        }
        if !devMode { set("Content-Security-Policy", security.contentSecurityPolicy) }
        if isHTTPS(req, snapshot: snapshot) { set("Strict-Transport-Security", security.hsts) }
        set("X-Frame-Options", security.frameOptions)
        set("Referrer-Policy", security.referrerPolicy)
        set("Permissions-Policy", security.permissionsPolicy)
        set("X-Content-Type-Options", "nosniff")
        for (name, value) in security.headers.sorted(by: { $0.key < $1.key }) { set(name, value) }
    }
}
