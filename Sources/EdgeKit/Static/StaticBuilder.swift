// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// `exp-edge build`: renders the paths of every static route into the static store, the way a publish webhook later
/// renders them again.
public struct StaticBuilder: Sendable {
    public struct Report: Sendable {
        public var rendered: [String] = []
        public var failed: [(path: String, error: String)] = []
        public var brotli = 0
    }

    let runtime: EdgeRuntime

    public init(runtime: EdgeRuntime) {
        self.runtime = runtime
    }

    /// The request paths a site's static routes pre-render: `staticPaths`, and for `staticChildrenOf` the children
    /// of that location in every language of the site.
    public func paths(site: SiteRuntime) async throws -> [String] {
        var paths: [String] = []
        func add(_ path: String) { if !paths.contains(path) { paths.append(path) } }
        for route in site.config.routes where route.mode == .static {
            route.staticPaths.forEach(add)
            if let location = route.staticChildrenOf {
                let languages: [LanguageConfig?] = site.config.languages.isEmpty ? [nil] : site.config.languages.map { $0 }
                for language in languages {
                    var offset = 0
                    while true {
                        let page = try await site.gateway.children(of: location, language: language, limit: 100, offset: offset, imageAliases: nil)
                        let builder = ViewBuilder(site: site.config, language: language)
                        for item in page.items {
                            add(builder.href(urlAlias: item.location.urlAlias, url: item.url))
                        }
                        offset += page.items.count
                        if page.items.isEmpty || offset >= page.total { break }
                    }
                }
            }
        }
        return paths
    }

    public func build(siteID: String? = nil, brotli: Bool = false, log: @Sendable (String) -> Void = { print($0) }) async -> Report {
        var report = Report()
        let brotliBinary = brotli ? StaticBuilder.findExecutable("brotli") : nil
        if brotli, brotliBinary == nil { log("brotli is not installed: pages are written without .br copies") }
        for site in runtime.snapshot.sites where siteID == nil || site.config.id == siteID {
            let paths: [String]
            do {
                paths = try await self.paths(site: site)
            } catch {
                report.failed.append(("(paths of \(site.config.id))", String(describing: error)))
                continue
            }
            for path in paths {
                let (_, contentPath) = LanguageRouter.split(path: path, languages: site.config.languages)
                guard let route = site.routes.match(contentPath)?.config, route.mode == .static else {
                    log("skip \(site.config.id) \(path): no static route matches it")
                    continue
                }
                let key = site.config.id + "|" + path
                do {
                    let page = try await runtime.renderPage(site: site, route: route, requestPath: path)
                    guard page.status == 200 else {
                        report.failed.append((path, "status \(page.status)"))
                        continue
                    }
                    await runtime.staticStore.set(key, page)
                    runtime.metrics.increment("edge_static_renders_total", ["site": site.config.id, "trigger": "build"])
                    report.rendered.append(site.config.id + " " + path)
                    log("rendered \(site.config.id) \(path) (\(page.body.count) bytes)")
                    if let binary = brotliBinary, let file = runtime.staticStore.file(for: StaticStore.normalize(key)), StaticBuilder.run(binary, ["-f", "-q", "11", "-k", "-o", file + ".br", file]) {
                        report.brotli += 1
                    }
                } catch {
                    report.failed.append((path, String(describing: error)))
                    log("failed \(site.config.id) \(path): \(error)")
                }
            }
        }
        return report
    }

    static func findExecutable(_ name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        for directory in path.split(separator: ":") {
            let candidate = String(directory) + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
