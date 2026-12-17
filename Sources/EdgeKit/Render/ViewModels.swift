// SPDX-License-Identifier: GPL-2.0-or-later

import ExponentialClient
import Foundation

/// What every template gets.
public struct PageContext: Encodable, Sendable {
    public var site: SiteView
    public var page: PageView
    public var content: ContentView?
    public var children: [ContentView]
    public var childrenTotal: Int
    public var error: ErrorView?
}

public struct SiteView: Encodable, Sendable {
    public var id: String
    public var name: String
    public var tagline: String?
    public var logoURL: String?
    public var primaryColor: String
    public var footer: String?
    public var extra: [String: String]
    public var lang: String?
    public var htmlLang: String
    public var home: String
    public var languages: [LanguageView]
}

public struct LanguageView: Encodable, Sendable {
    public var prefix: String
    public var lang: String
    public var label: String
    public var current: Bool
    public var href: String
}

public struct PageView: Encodable, Sendable {
    public var path: String
    public var mode: String
    public var preview: Bool
    public var generatedAt: String
    public var edgeVersion: String
}

public struct ErrorView: Encodable, Sendable {
    public var status: Int
    public var title: String
    public var detail: String?
}

public struct ContentView: Encodable, Sendable {
    public var id: Int
    public var locationId: Int?
    public var parentLocationId: Int?
    public var name: String
    public var classIdentifier: String
    public var className: String?
    public var language: String?
    public var url: String
    public var published: String?
    public var modified: String?
    /// Every field in order, for generic templates.
    public var fields: [FieldView]
    /// The same fields by identifier, for class templates: `#(content.field.title.text)`.
    public var field: [String: FieldView]
    /// The extra GraphQL selection of a draft preview, as JSON values.
    public var preview: JSONValue?
}

public struct FieldView: Encodable, Sendable {
    /// `text`, `html`, `image`, `number`, `bool`, `list`, `json` or `empty`.
    public var kind: String
    public var identifier: String
    public var text: String?
    public var html: String?
    public var image: ImageView?
    /// The field as the API sent it.
    public var value: JSONValue
}

public struct ImageView: Encodable, Sendable {
    public var src: String
    public var srcset: String?
    public var alt: String
    public var width: Int?
    public var height: Int?
}

/// Builds the template view of content read from the REST API or a GraphQL preview.
public struct ViewBuilder: Sendable {
    public let site: SiteConfig
    public let language: LanguageConfig?

    public init(site: SiteConfig, language: LanguageConfig?) {
        self.site = site
        self.language = language
    }

    static let iso: @Sendable (Date) -> String = { date in
        let formatter = ISO8601DateFormatter()
        return formatter.string(from: date)
    }

    /// The aliases asked for with every content read, so image fields carry their variations.
    public var imageAliases: String? {
        guard site.images.enabled else { return nil }
        var aliases = [site.images.defaultAlias]
        for alias in site.images.srcsetAliases where !aliases.contains(alias) { aliases.append(alias) }
        return aliases.joined(separator: ",")
    }

    /// The Edge address of a location: its URL alias under the language prefix.
    public func href(urlAlias: String?, url: String?) -> String {
        var path: String
        if let urlAlias, !urlAlias.isEmpty {
            path = urlAlias.hasPrefix("/") ? urlAlias : "/" + urlAlias
        } else if let url, let parsed = URLComponents(string: url), !parsed.path.isEmpty {
            path = parsed.path
        } else {
            path = "/"
        }
        if path == "/" { path = "" }
        let prefix = language?.prefix ?? ""
        let joined = prefix + path
        return joined.isEmpty ? "/" : joined
    }

    public func content(_ item: ExponentialClient.Content) -> ContentView {
        let fields = item.fields.keys.sorted().map { field(identifier: $0, value: item.fields[$0]!, contentId: item.id) }
        return ContentView(
            id: item.id,
            locationId: item.location.id,
            parentLocationId: item.location.parentId,
            name: item.name,
            classIdentifier: item.classIdentifier,
            className: item.className,
            language: item.language,
            url: href(urlAlias: item.location.urlAlias, url: item.url),
            published: ViewBuilder.iso(item.published),
            modified: ViewBuilder.iso(item.modified),
            fields: fields,
            field: Dictionary(uniqueKeysWithValues: fields.map { ($0.identifier, $0) }),
            preview: nil
        )
    }

    /// A draft from the JSON object `preview(token:)` answered.
    public func preview(json: Data) -> ContentView? {
        guard let value = try? JSONDecoder().decode([String: JSONValue].self, from: json) else { return nil }
        return preview(value)
    }

    /// A draft from `preview(token:)`: the common fields, the rest of the selection under `preview`.
    public func preview(_ value: [String: JSONValue]) -> ContentView? {
        guard case let .int(id)? = value["id"] else { return nil }
        func string(_ key: String) -> String? {
            if case let .string(text)? = value[key] { return text }
            return nil
        }
        var location: [String: JSONValue] = [:]
        if case let .dictionary(found)? = value["location"] { location = found }
        var locationId: Int?
        if case let .int(lid)? = location["id"] { locationId = lid }
        var parentId: Int?
        if case let .int(pid)? = location["parentId"] { parentId = pid }
        let common: Set<String> = ["id", "remoteId", "name", "classIdentifier", "className", "language", "url", "urlAlias", "location", "published", "modified"]
        var rest = value.filter { !common.contains($0.key) }
        rest = rest.filter { $0.value != .null }
        let fields = rest.keys.sorted().map { field(identifier: $0, value: rest[$0]!, contentId: id) }
        var urlAlias: String?
        if case let .string(alias)? = location["urlAlias"] { urlAlias = alias }
        return ContentView(
            id: id,
            locationId: locationId,
            parentLocationId: parentId,
            name: string("name") ?? "",
            classIdentifier: string("classIdentifier") ?? "",
            className: string("className"),
            language: string("language"),
            url: href(urlAlias: urlAlias ?? string("urlAlias"), url: string("url")),
            published: string("published"),
            modified: string("modified"),
            fields: fields,
            field: Dictionary(uniqueKeysWithValues: fields.map { ($0.identifier, $0) }),
            preview: .dictionary(rest)
        )
    }

    public func field(identifier: String, value: JSONValue, contentId: Int) -> FieldView {
        switch value {
        case let .string(text):
            return FieldView(kind: "text", identifier: identifier, text: text, html: nil, image: nil, value: value)
        case let .int(number):
            return FieldView(kind: "number", identifier: identifier, text: String(number), html: nil, image: nil, value: value)
        case let .double(number):
            return FieldView(kind: "number", identifier: identifier, text: String(number), html: nil, image: nil, value: value)
        case let .bool(flag):
            return FieldView(kind: "bool", identifier: identifier, text: flag ? "true" : "false", html: nil, image: nil, value: value)
        case .null:
            return FieldView(kind: "empty", identifier: identifier, text: nil, html: nil, image: nil, value: value)
        case let .array(items):
            let texts = items.compactMap { item -> String? in
                if case let .string(text) = item { return text }
                if case let .dictionary(entry) = item, case let .string(text)? = entry["name"] ?? entry["text"] ?? entry["value"] { return text }
                return nil
            }
            return FieldView(kind: texts.isEmpty ? "json" : "list", identifier: identifier, text: texts.isEmpty ? nil : texts.joined(separator: ", "), html: nil, image: nil, value: value)
        case let .dictionary(entry):
            if case let .string(html)? = entry["html"] {
                var text: String?
                if case let .string(plain)? = entry["text"] { text = plain }
                return FieldView(kind: "html", identifier: identifier, text: text, html: html, image: nil, value: value)
            }
            if let image = image(entry, field: identifier, contentId: contentId) {
                return FieldView(kind: "image", identifier: identifier, text: image.alt, html: nil, image: image, value: value)
            }
            if case let .string(text)? = entry["text"] ?? entry["name"] ?? entry["value"] {
                return FieldView(kind: "text", identifier: identifier, text: text, html: nil, image: nil, value: value)
            }
            return FieldView(kind: "json", identifier: identifier, text: nil, html: nil, image: nil, value: value)
        }
    }

    /// An image field (`url`, `width`, `height`, `variations`): `src` and `srcset` through the Edge's image route.
    func image(_ entry: [String: JSONValue], field: String, contentId: Int) -> ImageView? {
        var variations: [String: (url: String, width: Int?, height: Int?)] = [:]
        if case let .array(list)? = entry["variations"] {
            for item in list {
                guard case let .dictionary(variation) = item, case let .string(alias)? = variation["alias"], case let .string(url)? = variation["url"] else { continue }
                var width: Int?
                var height: Int?
                if case let .int(w)? = variation["width"] { width = w }
                if case let .int(h)? = variation["height"] { height = h }
                variations[alias] = (url, width, height)
            }
        }
        var original: String?
        if case let .string(url)? = entry["url"] { original = url }
        guard !variations.isEmpty || original != nil else { return nil }
        guard entry["variations"] != nil || entry["width"] != nil || entry["mimeType"] != nil else { return nil }
        var alt = ""
        if case let .string(text)? = entry["alt"] ?? entry["alternativeText"] { alt = text }
        let images = site.images
        func src(_ alias: String, _ direct: String) -> String {
            images.enabled ? "\(images.path)/\(contentId)/\(field)/\(alias)" : direct
        }
        let chosen = variations[images.defaultAlias]
        let source: String
        if let chosen {
            source = src(images.defaultAlias, chosen.url)
        } else if let original {
            source = original
        } else if let first = variations.sorted(by: { $0.key < $1.key }).first {
            source = src(first.key, first.value.url)
        } else {
            return nil
        }
        let srcset = images.srcsetAliases.compactMap { alias -> String? in
            guard let variation = variations[alias], let width = variation.width else { return nil }
            return "\(src(alias, variation.url)) \(width)w"
        }
        var width: Int?
        var height: Int?
        if let chosen {
            width = chosen.width
            height = chosen.height
        } else {
            if case let .int(w)? = entry["width"] { width = w }
            if case let .int(h)? = entry["height"] { height = h }
        }
        return ImageView(src: source, srcset: srcset.isEmpty ? nil : srcset.joined(separator: ", "), alt: alt, width: width, height: height)
    }

    public func siteView(path: String) -> SiteView {
        let branding = site.branding
        let languages = site.languages.map { entry in
            LanguageView(prefix: entry.prefix, lang: entry.lang, label: entry.label ?? entry.lang, current: entry == language, href: entry.prefix.isEmpty ? "/" : entry.prefix + "/")
        }
        let code = language?.lang ?? site.languages.first?.lang
        return SiteView(
            id: site.id,
            name: branding.name,
            tagline: branding.tagline,
            logoURL: branding.logoURL,
            primaryColor: branding.primaryColor,
            footer: branding.footer,
            extra: branding.extra,
            lang: code,
            htmlLang: code.map(ViewBuilder.htmlLang) ?? "en",
            home: (language?.prefix ?? "").isEmpty ? "/" : language!.prefix + "/",
            languages: languages
        )
    }

    /// `ger-DE` becomes `de-DE`, `eng-GB` `en-GB`: the Exponential locale as a BCP 47 tag.
    static func htmlLang(_ locale: String) -> String {
        let map = ["eng": "en", "ger": "de", "fre": "fr", "nor": "no", "nno": "nn", "nob": "nb", "swe": "sv", "dan": "da", "spa": "es", "ita": "it", "dut": "nl", "por": "pt", "pol": "pl", "rus": "ru", "jpn": "ja", "chi": "zh", "fin": "fi", "cze": "cs", "hun": "hu", "tur": "tr", "gre": "el", "ukr": "uk", "kor": "ko", "ara": "ar", "heb": "he", "srp": "sr", "ser": "sr", "cro": "hr", "slk": "sk", "slo": "sl", "esl": "es"]
        let parts = locale.split(separator: "-", maxSplits: 1).map(String.init)
        guard let first = parts.first else { return "en" }
        let language = map[first.lowercased()] ?? String(first.prefix(2)).lowercased()
        return parts.count > 1 ? language + "-" + parts[1] : language
    }
}
