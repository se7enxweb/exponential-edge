// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One site: the hosts it answers, the Exponential backend (one node or a cluster) it reads from, its branding,
/// languages, routes and the edge features around them.
public struct SiteConfig: Codable, Sendable, Equatable {
    public var id: String
    /// Host names (without port) this site answers; `*` answers every host no other site claims.
    public var hosts: [String]
    public var backend: BackendConfig
    public var branding: Branding
    /// Leaf templates of the site; the built-in templates fill in what is missing. Relative to the config file.
    public var templates: String?
    /// Files served as they are (CSS, JS, fonts) before any route; relative to the config file.
    public var publicDirectory: String?
    public var languages: [LanguageConfig]
    public var routes: [RouteConfig]
    public var redirects: [RedirectRule]
    public var rewrites: [RewriteRule]
    public var rateLimit: RateLimitConfig?
    public var security: SecurityConfig
    public var webhook: WebhookConfig?
    public var preview: PreviewConfig
    public var images: ImageConfig
    public var cache: CachePolicy
    /// Send `Cache-Tag` (comma separated, site-relative) so a CDN in front can purge by tag too.
    public var emitCacheTags: Bool
    /// Origins allowed to call the API (BFF) and GraphQL routes from a browser; empty: no CORS headers.
    public var corsOrigins: [String]

    public init(id: String, hosts: [String] = ["*"], backend: BackendConfig, routes: [RouteConfig] = RouteConfig.defaults) {
        self.id = id
        self.hosts = hosts
        self.backend = backend
        branding = Branding()
        templates = nil
        publicDirectory = nil
        languages = []
        self.routes = routes
        redirects = []
        rewrites = []
        rateLimit = nil
        security = SecurityConfig()
        webhook = nil
        preview = PreviewConfig()
        images = ImageConfig()
        cache = CachePolicy()
        emitCacheTags = false
        corsOrigins = []
    }

    enum CodingKeys: String, CodingKey {
        case id, hosts, backend, branding, templates, publicDirectory, languages, routes, redirects, rewrites, rateLimit
        case security, webhook, preview, images, cache, emitCacheTags, corsOrigins
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        hosts = try c.value(.hosts, ["*"])
        backend = try c.decode(BackendConfig.self, forKey: .backend)
        branding = try c.value(.branding, Branding(name: id))
        templates = try c.decodeIfPresent(String.self, forKey: .templates)
        publicDirectory = try c.decodeIfPresent(String.self, forKey: .publicDirectory)
        languages = try c.value(.languages, [])
        routes = try c.value(.routes, RouteConfig.defaults)
        redirects = try c.value(.redirects, [])
        rewrites = try c.value(.rewrites, [])
        rateLimit = try c.decodeIfPresent(RateLimitConfig.self, forKey: .rateLimit)
        security = try c.value(.security, SecurityConfig())
        webhook = try c.decodeIfPresent(WebhookConfig.self, forKey: .webhook)
        preview = try c.value(.preview, PreviewConfig())
        images = try c.value(.images, ImageConfig())
        cache = try c.value(.cache, CachePolicy())
        emitCacheTags = try c.value(.emitCacheTags, false)
        corsOrigins = try c.value(.corsOrigins, [])
    }
}

/// The Exponential installation behind a site: one URL, or several nodes of a cluster.
public struct BackendConfig: Codable, Sendable, Equatable {
    public var nodes: [BackendNodeConfig]
    /// `weighted` (random by weight), `leastLatency` (the fastest healthy node first) or `roundRobin`.
    public var strategy: RoutingStrategy
    public var healthCheck: HealthCheckConfig
    /// Time allowed for one backend request, seconds.
    public var timeoutSeconds: Double
    /// How many nodes one request may try (a failed node is skipped for the next one).
    public var maxAttempts: Int
    public var contentPath: String
    public var graphqlPath: String
    /// A personal or public read API key, sent as `Authorization: Bearer`; `apiKeyEnv` names an environment variable.
    public var apiKey: String?
    public var apiKeyEnv: String?
    /// The siteaccess asked for (`X-Siteaccess`) unless a language names its own.
    public var siteaccess: String?

    public init(nodes: [BackendNodeConfig], strategy: RoutingStrategy = .weighted) {
        self.nodes = nodes
        self.strategy = strategy
        healthCheck = HealthCheckConfig()
        timeoutSeconds = 10
        maxAttempts = 3
        contentPath = "/api/content/v1"
        graphqlPath = "/api/graphql"
        apiKey = nil
        apiKeyEnv = nil
        siteaccess = nil
    }

    enum CodingKeys: String, CodingKey {
        case url, nodes, strategy, healthCheck, timeoutSeconds, maxAttempts, contentPath, graphqlPath, apiKey, apiKeyEnv, siteaccess
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var nodes = try c.value(.nodes, [BackendNodeConfig]())
        if let url = try c.decodeIfPresent(String.self, forKey: .url) {
            nodes.insert(BackendNodeConfig(url: url), at: 0)
        }
        guard !nodes.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .nodes, in: c, debugDescription: "a backend needs `url` or at least one entry in `nodes`")
        }
        self.nodes = nodes
        strategy = try c.value(.strategy, .weighted)
        healthCheck = try c.value(.healthCheck, HealthCheckConfig())
        timeoutSeconds = try c.value(.timeoutSeconds, 10)
        maxAttempts = try c.value(.maxAttempts, 3)
        contentPath = try c.value(.contentPath, "/api/content/v1")
        graphqlPath = try c.value(.graphqlPath, "/api/graphql")
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey)
        apiKeyEnv = try c.decodeIfPresent(String.self, forKey: .apiKeyEnv)
        siteaccess = try c.decodeIfPresent(String.self, forKey: .siteaccess)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(nodes, forKey: .nodes)
        try c.encode(strategy, forKey: .strategy)
        try c.encode(healthCheck, forKey: .healthCheck)
        try c.encode(timeoutSeconds, forKey: .timeoutSeconds)
        try c.encode(maxAttempts, forKey: .maxAttempts)
        try c.encode(contentPath, forKey: .contentPath)
        try c.encode(graphqlPath, forKey: .graphqlPath)
        try c.encodeIfPresent(apiKey, forKey: .apiKey)
        try c.encodeIfPresent(apiKeyEnv, forKey: .apiKeyEnv)
        try c.encodeIfPresent(siteaccess, forKey: .siteaccess)
    }

    public var resolvedAPIKey: String? {
        if let apiKey, !apiKey.isEmpty { return apiKey }
        if let name = apiKeyEnv, let value = ProcessInfo.processInfo.environment[name], !value.isEmpty { return value }
        return nil
    }
}

public enum RoutingStrategy: String, Codable, Sendable, Equatable {
    case weighted
    case leastLatency
    case roundRobin
}

public struct BackendNodeConfig: Codable, Sendable, Equatable {
    /// The address of the installation (`https://cms1.internal`), without the API path.
    public var url: String
    public var weight: Int

    public init(url: String, weight: Int = 1) {
        self.url = url
        self.weight = weight
    }

    enum CodingKeys: String, CodingKey { case url, weight }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(String.self, forKey: .url)
        weight = max(0, try c.value(.weight, 1))
    }

    /// The URL without a trailing slash.
    public var base: String {
        var u = url
        while u.hasSuffix("/") { u.removeLast() }
        return u
    }
}

public struct HealthCheckConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// The kernel's readiness probe (feature set `health`); `/api/content/v1/version` works on every installation.
    public var path: String
    public var intervalSeconds: Double
    public var timeoutSeconds: Double
    /// Consecutive failures (probes or requests) before a node is taken out, successful probes before it is back.
    public var unhealthyThreshold: Int
    public var healthyThreshold: Int

    public init() {
        enabled = true
        path = "/api/content/v1/health/ready"
        intervalSeconds = 10
        timeoutSeconds = 2
        unhealthyThreshold = 2
        healthyThreshold = 2
    }

    enum CodingKeys: String, CodingKey { case enabled, path, intervalSeconds, timeoutSeconds, unhealthyThreshold, healthyThreshold }

    public init(from decoder: any Decoder) throws {
        let d = HealthCheckConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.value(.enabled, d.enabled)
        path = try c.value(.path, d.path)
        intervalSeconds = try c.value(.intervalSeconds, d.intervalSeconds)
        timeoutSeconds = try c.value(.timeoutSeconds, d.timeoutSeconds)
        unhealthyThreshold = max(1, try c.value(.unhealthyThreshold, d.unhealthyThreshold))
        healthyThreshold = max(1, try c.value(.healthyThreshold, d.healthyThreshold))
    }
}

/// White-label branding, available to every template as `site`.
public struct Branding: Codable, Sendable, Equatable {
    public var name: String
    public var tagline: String?
    public var logoURL: String?
    public var primaryColor: String
    public var footer: String?
    /// Anything else a template wants (`site.extra.twitter`).
    public var extra: [String: String]

    public init(name: String = "Exponential Edge", tagline: String? = nil, logoURL: String? = nil, primaryColor: String = "#1f4fbf", footer: String? = nil, extra: [String: String] = [:]) {
        self.name = name
        self.tagline = tagline
        self.logoURL = logoURL
        self.primaryColor = primaryColor
        self.footer = footer
        self.extra = extra
    }

    enum CodingKeys: String, CodingKey { case name, tagline, logoURL, primaryColor, footer, extra }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.value(.name, "Exponential Edge")
        tagline = try c.decodeIfPresent(String.self, forKey: .tagline)
        logoURL = try c.decodeIfPresent(String.self, forKey: .logoURL)
        primaryColor = try c.value(.primaryColor, "#1f4fbf")
        footer = try c.decodeIfPresent(String.self, forKey: .footer)
        extra = try c.value(.extra, [:])
    }
}

/// A language of the site: requests under `prefix` read the backend in `lang`, through `siteaccess` when given.
public struct LanguageConfig: Codable, Sendable, Equatable {
    /// `/de`, or `""` for the default language at the root.
    public var prefix: String
    /// The Exponential locale (`ger-DE`).
    public var lang: String
    public var siteaccess: String?
    public var label: String?

    public init(prefix: String, lang: String, siteaccess: String? = nil, label: String? = nil) {
        self.prefix = prefix
        self.lang = lang
        self.siteaccess = siteaccess
        self.label = label
    }
}

public enum RenderMode: String, Codable, Sendable, Equatable {
    /// Rendered with Leaf on request, kept in the response cache (`cache` policy, stale-while-revalidate).
    case ssr
    /// Rendered once (at build time or on first request), kept on disk and replaced when the publish webhook names it.
    case `static`
    /// JSON for apps (backend for frontend): an operation of the content REST API.
    case api
    /// GraphQL pass-through; anonymous queries are cached.
    case graphql
    /// GET pass-through of backend files (`/var/`, `/design/`).
    case proxy
}

public struct RouteConfig: Codable, Sendable, Equatable {
    /// `/`, `/about`, `/news/*` (one segment) or `/blog/**` (the prefix and everything under it).
    public var path: String
    public var mode: RenderMode
    /// A template (`content/article`); default: `content/<class identifier>`, else `content/default`.
    public var template: String?
    /// Load the children of the content for listings (`children` in the template).
    public var children: ChildrenOptions?
    public var cache: CachePolicy?
    public var api: APIRouteConfig?
    /// Paths a static route pre-renders on `exp-edge build`; `staticChildrenOf` adds the children of a location.
    public var staticPaths: [String]
    public var staticChildrenOf: Int?
    /// For static routes: also re-render after this many seconds (like a time-based ISR `revalidate`); default never.
    public var revalidateSeconds: Double?
    /// For `proxy` and `graphql` routes: the backend path the request goes to (default the same path).
    public var backendPath: String?

    public init(path: String, mode: RenderMode, template: String? = nil, children: ChildrenOptions? = nil, cache: CachePolicy? = nil, api: APIRouteConfig? = nil, staticPaths: [String] = [], staticChildrenOf: Int? = nil, revalidateSeconds: Double? = nil, backendPath: String? = nil) {
        self.path = path
        self.mode = mode
        self.template = template
        self.children = children
        self.cache = cache
        self.api = api
        self.staticPaths = staticPaths
        self.staticChildrenOf = staticChildrenOf
        self.revalidateSeconds = revalidateSeconds
        self.backendPath = backendPath
    }

    enum CodingKeys: String, CodingKey {
        case path, mode, template, children, cache, api, staticPaths, staticChildrenOf, revalidateSeconds, backendPath
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        mode = try c.value(.mode, .ssr)
        template = try c.decodeIfPresent(String.self, forKey: .template)
        children = try c.decodeIfPresent(ChildrenOptions.self, forKey: .children)
        cache = try c.decodeIfPresent(CachePolicy.self, forKey: .cache)
        api = try c.decodeIfPresent(APIRouteConfig.self, forKey: .api)
        staticPaths = try c.value(.staticPaths, [])
        staticChildrenOf = try c.decodeIfPresent(Int.self, forKey: .staticChildrenOf)
        revalidateSeconds = try c.decodeIfPresent(Double.self, forKey: .revalidateSeconds)
        backendPath = try c.decodeIfPresent(String.self, forKey: .backendPath)
    }

    /// GraphQL pass-through at `/api/graphql`, backend files under `/var/`, every other page rendered on request.
    public static let defaults: [RouteConfig] = [
        RouteConfig(path: "/api/graphql", mode: .graphql, cache: CachePolicy(ttl: 30, staleWhileRevalidate: 60, staleIfError: 600)),
        RouteConfig(path: "/var/**", mode: .proxy, cache: CachePolicy(ttl: 3600, staleWhileRevalidate: 86_400, staleIfError: 86_400, browserMaxAge: 3600)),
        RouteConfig(path: "/**", mode: .ssr, children: ChildrenOptions()),
    ]
}

public struct ChildrenOptions: Codable, Sendable, Equatable {
    public var limit: Int
    public var classes: String?

    public init(limit: Int = 20, classes: String? = nil) {
        self.limit = limit
        self.classes = classes
    }

    enum CodingKeys: String, CodingKey { case limit, classes }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        limit = try c.value(.limit, 20)
        classes = try c.decodeIfPresent(String.self, forKey: .classes)
    }
}

/// An API (BFF) route: one operation of the content REST API, its answer reduced to the keys apps need.
public struct APIRouteConfig: Codable, Sendable, Equatable {
    public enum Operation: String, Codable, Sendable, Equatable {
        /// `?path=` (or the rest of the request path after the route prefix).
        case resolve
        /// `locationId`, or `?id=`.
        case location
        /// Children of `locationId` (or `?id=`), `?limit=&offset=`.
        case children
        /// `?q=`, `?class=`, `?limit=&offset=`.
        case search
    }

    public var operation: Operation
    public var locationId: Int?
    /// Keep only these keys of each content item (`["id", "name", "url"]`); empty keeps everything.
    public var pick: [String]
    public var imageAliases: String?

    public init(operation: Operation, locationId: Int? = nil, pick: [String] = [], imageAliases: String? = nil) {
        self.operation = operation
        self.locationId = locationId
        self.pick = pick
        self.imageAliases = imageAliases
    }

    enum CodingKeys: String, CodingKey { case operation, locationId, pick, imageAliases }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        operation = try c.decode(Operation.self, forKey: .operation)
        locationId = try c.decodeIfPresent(Int.self, forKey: .locationId)
        pick = try c.value(.pick, [])
        imageAliases = try c.decodeIfPresent(String.self, forKey: .imageAliases)
    }
}

/// A redirect: `from` is a path, or a prefix ending in `/*` whose rest is appended to `to` (also ending in `/*`).
public struct RedirectRule: Codable, Sendable, Equatable {
    public var from: String
    public var to: String
    public var status: Int

    public init(from: String, to: String, status: Int = 301) {
        self.from = from
        self.to = to
        self.status = status
    }

    enum CodingKeys: String, CodingKey { case from, to, status }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        from = try c.decode(String.self, forKey: .from)
        to = try c.decode(String.self, forKey: .to)
        status = try c.value(.status, 301)
    }
}

/// A rewrite: served as if `to` had been asked; same matching as redirects. The browser's address does not change.
public struct RewriteRule: Codable, Sendable, Equatable {
    public var from: String
    public var to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

/// A token bucket per client address: `requestsPerMinute` on average, `burst` at once.
public struct RateLimitConfig: Codable, Sendable, Equatable {
    public var requestsPerMinute: Double
    public var burst: Double

    public init(requestsPerMinute: Double, burst: Double? = nil) {
        self.requestsPerMinute = requestsPerMinute
        self.burst = burst ?? requestsPerMinute
    }

    enum CodingKeys: String, CodingKey { case requestsPerMinute, burst }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestsPerMinute = try c.decode(Double.self, forKey: .requestsPerMinute)
        burst = try c.value(.burst, requestsPerMinute)
    }
}

public struct SecurityConfig: Codable, Sendable, Equatable {
    /// The Content-Security-Policy; `null` sends none. In `exp-edge dev` it is not sent (the live reload script is inline).
    public var contentSecurityPolicy: String?
    /// Strict-Transport-Security, sent on HTTPS requests.
    public var hsts: String?
    public var frameOptions: String?
    public var referrerPolicy: String?
    public var permissionsPolicy: String?
    /// More headers, sent as given.
    public var headers: [String: String]

    public init() {
        contentSecurityPolicy = "default-src 'self'; img-src 'self' https: data:; style-src 'self' 'unsafe-inline'; script-src 'self'; frame-ancestors 'self'; base-uri 'self'; form-action 'self'"
        hsts = "max-age=31536000; includeSubDomains"
        frameOptions = "SAMEORIGIN"
        referrerPolicy = "strict-origin-when-cross-origin"
        permissionsPolicy = "camera=(), microphone=(), geolocation=()"
        headers = [:]
    }

    enum CodingKeys: String, CodingKey { case contentSecurityPolicy, hsts, frameOptions, referrerPolicy, permissionsPolicy, headers }

    public init(from decoder: any Decoder) throws {
        let d = SecurityConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A key given as null turns the header off; a missing key keeps the default.
        contentSecurityPolicy = try c.contains(.contentSecurityPolicy) ? c.decodeIfPresent(String.self, forKey: .contentSecurityPolicy) : d.contentSecurityPolicy
        hsts = try c.contains(.hsts) ? c.decodeIfPresent(String.self, forKey: .hsts) : d.hsts
        frameOptions = try c.contains(.frameOptions) ? c.decodeIfPresent(String.self, forKey: .frameOptions) : d.frameOptions
        referrerPolicy = try c.contains(.referrerPolicy) ? c.decodeIfPresent(String.self, forKey: .referrerPolicy) : d.referrerPolicy
        permissionsPolicy = try c.contains(.permissionsPolicy) ? c.decodeIfPresent(String.self, forKey: .permissionsPolicy) : d.permissionsPolicy
        headers = try c.value(.headers, [:])
    }
}

/// The receiving end of the kernel's signed webhooks (`exp:graphql:webhooks`).
public struct WebhookConfig: Codable, Sendable, Equatable {
    /// The signing secret `--apply` printed; `secretEnv` names an environment variable to read it from instead.
    public var secret: String?
    public var secretEnv: String?
    public var path: String
    public var toleranceSeconds: Double
    /// `soft` marks cached pages stale (served once more while a new one is made); `hard` drops them.
    public var purge: PurgeMode

    public enum PurgeMode: String, Codable, Sendable, Equatable { case soft, hard }

    public init(secret: String? = nil, secretEnv: String? = nil, path: String = "/_edge/revalidate", toleranceSeconds: Double = 300, purge: PurgeMode = .soft) {
        self.secret = secret
        self.secretEnv = secretEnv
        self.path = path
        self.toleranceSeconds = toleranceSeconds
        self.purge = purge
    }

    enum CodingKeys: String, CodingKey { case secret, secretEnv, path, toleranceSeconds, purge }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        secret = try c.decodeIfPresent(String.self, forKey: .secret)
        secretEnv = try c.decodeIfPresent(String.self, forKey: .secretEnv)
        path = try c.value(.path, "/_edge/revalidate")
        toleranceSeconds = try c.value(.toleranceSeconds, 300)
        purge = try c.value(.purge, .soft)
    }

    public var resolvedSecret: String? {
        if let secret, !secret.isEmpty { return secret }
        if let name = secretEnv, let value = ProcessInfo.processInfo.environment[name], !value.isEmpty { return value }
        return nil
    }
}

/// Draft preview with the kernel's preview tokens (`createPreviewToken`).
public struct PreviewConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var path: String
    public var cookieName: String
    public var maxAgeSeconds: Int
    /// GraphQL selected on the previewed content besides the common fields, e.g.
    /// `... on article { title intro { html } body { html } }`; it reaches templates as `content.preview`.
    public var fragment: String

    public init() {
        enabled = true
        path = "/_edge/preview"
        cookieName = "exp_preview"
        maxAgeSeconds = 3600
        fragment = ""
    }

    enum CodingKeys: String, CodingKey { case enabled, path, cookieName, maxAgeSeconds, fragment }

    public init(from decoder: any Decoder) throws {
        let d = PreviewConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.value(.enabled, d.enabled)
        path = try c.value(.path, d.path)
        cookieName = try c.value(.cookieName, d.cookieName)
        maxAgeSeconds = try c.value(.maxAgeSeconds, d.maxAgeSeconds)
        fragment = try c.value(.fragment, d.fragment)
    }
}

/// Images through the kernel's image aliases: `/_edge/image/<contentId>/<field>/<alias>`.
public struct ImageConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var path: String
    /// The aliases that may be asked for; empty allows every alias the site has.
    public var aliases: [String]
    /// The alias templates get as `image.src`; `image.srcset` lists `srcsetAliases`.
    public var defaultAlias: String
    public var srcsetAliases: [String]
    public var maxAgeSeconds: Int

    public init() {
        enabled = true
        path = "/_edge/image"
        aliases = []
        defaultAlias = "large"
        srcsetAliases = ["small", "medium", "large"]
        maxAgeSeconds = 86_400
    }

    enum CodingKeys: String, CodingKey { case enabled, path, aliases, defaultAlias, srcsetAliases, maxAgeSeconds }

    public init(from decoder: any Decoder) throws {
        let d = ImageConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.value(.enabled, d.enabled)
        path = try c.value(.path, d.path)
        aliases = try c.value(.aliases, d.aliases)
        defaultAlias = try c.value(.defaultAlias, d.defaultAlias)
        srcsetAliases = try c.value(.srcsetAliases, d.srcsetAliases)
        maxAgeSeconds = try c.value(.maxAgeSeconds, d.maxAgeSeconds)
    }
}
