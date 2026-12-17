// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Vapor

/// The publish webhook: verifies the kernel's signature, purges the event's cache tags from the response cache and
/// re-renders the static pages that carry them (in the background, like on-demand ISR). Answers 204 once the purge is
/// done; a failure answers 500 so the kernel sends the event again.
struct WebhookController: Sendable {
    let runtime: EdgeRuntime

    func receive(_ req: Request, site: SiteRuntime) async -> Response {
        let id = site.config.id
        guard req.method == .POST else { return methodNotAllowed("POST") }
        guard let webhook = site.config.webhook, let secret = webhook.resolvedSecret else {
            return plain(.notFound, "Not found")
        }
        guard let buffer = req.body.data else {
            runtime.metrics.increment("edge_webhooks_total", ["site": id, "result": "empty"])
            return plain(.badRequest, "an event body is needed")
        }
        let body = Data(buffer.readableBytesView)
        let verdict = WebhookSignature.verify(
            secret: secret,
            timestamp: req.headers.first(name: "X-Exponential-Timestamp"),
            signature: req.headers.first(name: "X-Exponential-Signature"),
            body: body,
            tolerance: webhook.toleranceSeconds
        )
        guard verdict == .ok else {
            runtime.metrics.increment("edge_webhooks_total", ["site": id, "result": verdict.reason])
            return plain(.unauthorized, verdict.reason)
        }
        guard let event = ContentEvent.parse(body) else {
            runtime.metrics.increment("edge_webhooks_total", ["site": id, "result": "not_an_event"])
            return plain(.badRequest, "the body is not an event (the end point needs Payload=event)")
        }
        let delivery = req.headers.first(name: "X-Exponential-Delivery")
        if let delivery, await runtime.deliveries.contains(delivery) {
            runtime.metrics.increment("edge_webhooks_total", ["site": id, "result": "duplicate"])
            return plain(.ok, "duplicate")
        }
        let tags = CacheTags.forEvent(event)
        let purged = await runtime.purge(site: site, tags: tags, hard: webhook.purge == .hard)
        if let delivery { await runtime.deliveries.remember(delivery) }
        runtime.metrics.increment("edge_webhooks_total", ["site": id, "result": "ok"])
        runtime.logger.info("webhook \(event.event) for \(id): tags \(tags.joined(separator: " ")), \(purged.cached) cached response(s), \(purged.staticPages) static page(s)")
        let response = Response(status: .noContent)
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return response
    }
}

extension EdgeRuntime {
    /// Purges `tags` of a site: cached responses (soft: served once more while a new one is made; hard: dropped) and
    /// static pages (re-rendered in the background). `ez-all` purges everything of the site.
    @discardableResult
    public func purge(site: SiteRuntime, tags: [String], hard: Bool) async -> (cached: Int, staticPages: Int) {
        guard !tags.isEmpty else { return (0, 0) }
        let id = site.config.id
        var cached = 0
        var keys: [String]
        if tags.contains(CacheTags.all) {
            cached = await cache.invalidateAll(site: id, hard: hard)
            keys = await staticStore.keys(site: id)
            _ = await staticStore.invalidateAll(site: id, hard: false)
        } else {
            var set = Set(tags)
            // GraphQL answers that came without tags are kept under `graphql`; any content change ends them.
            if set.contains("dq") { set.insert("graphql") }
            cached = await cache.invalidate(site: id, tags: set, hard: hard)
            keys = await staticStore.keys(site: id, tags: set)
            _ = await staticStore.invalidate(site: id, tags: set, hard: false)
        }
        metrics.increment("edge_cache_events_total", ["site": id, "event": "purged"], by: Double(cached))
        if !keys.isEmpty {
            let pages = keys
            await background.spawn { [self] in
                for key in pages {
                    await self.regenerateStatic(site: site, key: key, trigger: "webhook")
                }
            }
        }
        return (cached, keys.count)
    }

    /// Renders one static page again and stores it; a failure leaves the old page (marked stale) in place.
    func regenerateStatic(site: SiteRuntime, key: String, trigger: String) async {
        guard let bar = key.firstIndex(of: "|") else { return }
        let path = String(key[key.index(after: bar)...])
        let (_, contentPath) = LanguageRouter.split(path: path, languages: site.config.languages)
        guard let route = site.routes.match(contentPath)?.config, route.mode == .static else { return }
        do {
            let page = try await renderPage(site: site, route: route, requestPath: path)
            if page.status == 200 {
                await staticStore.set(key, page)
                metrics.increment("edge_static_renders_total", ["site": site.config.id, "trigger": trigger])
            } else {
                await staticStore.remove(key)
            }
        } catch {
            logger.warning("static page \(path) of \(site.config.id) not rendered again: \(error)")
        }
    }
}
