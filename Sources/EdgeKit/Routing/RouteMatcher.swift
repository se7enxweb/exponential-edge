// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A route path pattern: `/about` (exactly), `/news/*` (one segment in place of `*`), `/blog/**` (the prefix itself
/// and everything below it). Trailing slashes do not matter.
public struct PathPattern: Sendable, Equatable {
    public let raw: String
    let segments: [String]

    public init(_ raw: String) {
        self.raw = raw
        segments = PathPattern.split(raw)
    }

    static func split(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    public func matches(_ path: String) -> Bool {
        matches(segments: PathPattern.split(path))
    }

    func matches(segments given: [String]) -> Bool {
        var i = 0
        for (index, part) in segments.enumerated() {
            if part == "**" {
                return index == segments.count - 1 ? true : false
            }
            guard i < given.count else { return false }
            if part != "*", part != given[i] { return false }
            i += 1
        }
        return i == given.count
    }

    /// For `/prefix/**`: what follows the prefix (`/blog/**` and `/blog/a/b` give `a/b`).
    public func remainder(of path: String) -> String {
        let given = PathPattern.split(path)
        let fixed = segments.prefix { $0 != "**" }.count
        guard given.count >= fixed else { return "" }
        return given.dropFirst(fixed).joined(separator: "/")
    }

    /// Exact patterns sort before patterns with `*`, and longer before shorter, so the most specific one wins.
    var specificity: (Int, Int) {
        let wild = segments.filter { $0 == "*" || $0 == "**" }.count
        return (segments.contains("**") ? 0 : 1, segments.count * 10 - wild)
    }
}

/// The routes of a site, most specific first.
public struct RouteTable: Sendable {
    public let routes: [(pattern: PathPattern, config: RouteConfig)]

    public init(_ configs: [RouteConfig]) {
        routes = configs.enumerated()
            .map { (PathPattern($0.element.path), $0.element, $0.offset) }
            .sorted { a, b in
                if a.0.specificity != b.0.specificity { return a.0.specificity > b.0.specificity }
                return a.2 < b.2
            }
            .map { ($0.0, $0.1) }
    }

    public func match(_ path: String) -> (pattern: PathPattern, config: RouteConfig)? {
        let segments = PathPattern.split(path)
        return routes.first { $0.pattern.matches(segments: segments) }
    }
}

/// Redirects and rewrites: `from` is a path, or a prefix ending in `/*` whose rest replaces the `*` of `to`.
public enum PathRule {
    public static func apply(from: String, to: String, path: String) -> String? {
        if from.hasSuffix("/*") {
            let prefix = String(from.dropLast(2))
            guard path == prefix || path.hasPrefix(prefix + "/") else { return nil }
            let rest = String(path.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if to.hasSuffix("/*") {
                let target = String(to.dropLast(2))
                return rest.isEmpty ? (target.isEmpty ? "/" : target) : target + "/" + rest
            }
            return to
        }
        return normalize(path) == normalize(from) ? to : nil
    }

    static func normalize(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }
}

/// Which language a request path is in, and the path without the language prefix.
public enum LanguageRouter {
    public static func split(path: String, languages: [LanguageConfig]) -> (language: LanguageConfig?, path: String) {
        let prefixed = languages.filter { !$0.prefix.isEmpty }.sorted { $0.prefix.count > $1.prefix.count }
        for language in prefixed {
            if path == language.prefix || path.hasPrefix(language.prefix + "/") {
                let rest = String(path.dropFirst(language.prefix.count))
                return (language, rest.isEmpty ? "/" : rest)
            }
        }
        return (languages.first { $0.prefix.isEmpty }, path)
    }
}
