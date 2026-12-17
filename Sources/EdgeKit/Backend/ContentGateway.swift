// SPDX-License-Identifier: GPL-2.0-or-later

import ExponentialClient
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What the generated client's errors mean to the Edge.
public enum ExponentialErrors {
    /// The HTTP status of a client error (negative for no answer at all), or nil for another error.
    public static func status(of error: any Error) -> Int? {
        if case let .error(status, _, _, _) = error as? ErrorResponse {
            return status
        }
        return nil
    }

    public static func isNotFound(_ error: any Error) -> Bool {
        if let status = status(of: error) { return status == 404 || status == 410 }
        return false
    }
}

/// The content REST API of a site's backend through the Swift client (`exponentialcms-client-swift`), with
/// failover across the cluster's nodes: each attempt gets a client configuration for one node, in the language and
/// siteaccess of the request.
public struct ContentGateway: Sendable {
    public let site: SiteConfig
    public let cluster: BackendCluster
    public let metrics: EdgeMetrics?

    /// The client calls back on this queue (the generated default is the main queue, which a server does not drain).
    static let responseQueue = DispatchQueue(label: "exponential-edge.client", attributes: .concurrent)

    public init(site: SiteConfig, cluster: BackendCluster, metrics: EdgeMetrics?) {
        self.site = site
        self.cluster = cluster
        self.metrics = metrics
    }

    /// The headers every backend request of this site carries.
    public func backendHeaders(language: LanguageConfig?) -> [String: String] {
        var headers = ["User-Agent": "exponential-edge/\(EdgeVersion.current)"]
        if let siteaccess = language?.siteaccess ?? site.backend.siteaccess {
            headers["X-Siteaccess"] = siteaccess
        }
        if let key = site.backend.resolvedAPIKey {
            headers["Authorization"] = "Bearer \(key)"
        }
        return headers
    }

    func configuration(node: String, language: LanguageConfig?) -> ExponentialClientAPIConfiguration {
        ExponentialClientAPIConfiguration(
            basePath: node + site.backend.contentPath,
            customHeaders: backendHeaders(language: language),
            apiResponseQueue: ContentGateway.responseQueue
        )
    }

    /// The content at a site path (`/about/team`).
    public func resolve(path: String, language: LanguageConfig?, imageAliases: String?) async throws -> Content {
        try await cluster.execute(metrics: metrics) { node in
            try await ContentAPI.resolvePath(path: path, lang: language?.lang, imageAliases: imageAliases, apiConfiguration: configuration(node: node, language: language))
        }
    }

    /// `resolve`, with nil for a path the site does not have.
    public func resolveIfExists(path: String, language: LanguageConfig?, imageAliases: String?) async throws -> Content? {
        do {
            return try await resolve(path: path, language: language, imageAliases: imageAliases)
        } catch let error where ExponentialErrors.isNotFound(error) {
            return nil
        }
    }

    public func location(id: Int, language: LanguageConfig?, imageAliases: String?) async throws -> Content {
        try await cluster.execute(metrics: metrics) { node in
            try await ContentAPI.getLocation(locationId: id, lang: language?.lang, imageAliases: imageAliases, apiConfiguration: configuration(node: node, language: language))
        }
    }

    public func children(of locationId: Int, language: LanguageConfig?, limit: Int, offset: Int = 0, classes: String? = nil, imageAliases: String?) async throws -> ContentPage {
        try await cluster.execute(metrics: metrics) { node in
            try await ContentAPI.listChildren(locationId: locationId, lang: language?.lang, imageAliases: imageAliases, limit: limit, offset: offset, _class: classes, apiConfiguration: configuration(node: node, language: language))
        }
    }

    public func search(query: String, classes: String?, parentLocationId: Int?, language: LanguageConfig?, limit: Int, offset: Int, imageAliases: String?) async throws -> ContentPage {
        try await cluster.execute(metrics: metrics) { node in
            try await ContentAPI.search(q: query, _class: classes, parentLocationId: parentLocationId, lang: language?.lang, imageAliases: imageAliases, limit: limit, offset: offset, apiConfiguration: configuration(node: node, language: language))
        }
    }

    public func version() async throws -> Version {
        try await cluster.execute(metrics: metrics) { node in
            try await ContractAPI.getVersion(apiConfiguration: configuration(node: node, language: nil))
        }
    }
}
