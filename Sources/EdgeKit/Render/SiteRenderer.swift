// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Leaf
import LeafKit
import Vapor

/// The Leaf templates of one site: its own directory first, the built-in templates after it. Compiled templates are
/// cached per site (not in `exp-edge dev`, where every request reads the files).
public final class SiteRenderer: @unchecked Sendable {
    public let directories: [String]
    let sources: LeafSources
    let cache: DefaultLeafCache
    let configuration: LeafConfiguration

    public init(siteTemplates: String?, defaultTemplates: String, fileio: NonBlockingFileIO, cacheEnabled: Bool) throws {
        directories = [siteTemplates, defaultTemplates].compactMap { $0 }
        sources = LeafSources()
        for (index, directory) in directories.enumerated() {
            let files = NIOLeafFiles(fileio: fileio, limits: [.toSandbox, .requireExtensions], sandboxDirectory: directory, viewDirectory: directory)
            try sources.register(source: "s\(index)", using: files, searchable: true)
        }
        cache = DefaultLeafCache()
        cache.isEnabled = cacheEnabled
        configuration = LeafConfiguration(rootDirectory: directories.last ?? "/")
    }

    /// Whether a template exists in one of the directories.
    public func exists(_ name: String) -> Bool {
        guard SiteRenderer.isSafe(name) else { return false }
        return directories.contains { FileManager.default.fileExists(atPath: $0 + "/" + name + ".leaf") }
    }

    /// Template names are paths below the template directories: letters, digits, `_`, `-`, `/`.
    static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("..") && !name.hasPrefix("/") && name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" || $0 == "/"
        }
    }

    /// The template of a page: the route's, else `content/<class>`, else `content/default`.
    public func template(route: RouteConfig, content: ContentView?) -> String {
        if let name = route.template, exists(name) { return name }
        if let identifier = content?.classIdentifier, exists("content/" + identifier) { return "content/" + identifier }
        return "content/default"
    }

    public func render(_ name: String, context: PageContext, on eventLoop: any EventLoop) async throws -> ByteBuffer {
        let renderer = LeafRenderer(configuration: configuration, cache: cache, sources: sources, eventLoop: eventLoop)
        return try await renderer.render(path: name, context: context).get()
    }
}
