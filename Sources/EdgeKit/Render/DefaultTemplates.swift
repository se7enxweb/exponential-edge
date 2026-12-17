// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The built-in Leaf templates: what `exp-edge init` writes into a new project, and what a site falls back to for a
/// template it does not have.
public enum DefaultTemplates {
    public static let files: [String: String] = [
        "base.leaf": base,
        "content/default.leaf": contentDefault,
        "content/folder.leaf": folder,
        "error.leaf": error,
        "partials/children.leaf": children,
    ]

    /// Writes the templates into `directory` (existing files are kept unless `overwrite`).
    public static func write(to directory: String, overwrite: Bool = false) throws {
        let fm = FileManager.default
        for (name, text) in files {
            let path = directory + "/" + name
            if !overwrite, fm.fileExists(atPath: path) { continue }
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    /// A directory holding the built-in templates of this version, made once per process.
    public static func materialized() throws -> String {
        let directory = NSTemporaryDirectory() + "exp-edge-templates-\(EdgeVersion.current)-\(ProcessInfo.processInfo.processIdentifier)"
        try write(to: directory, overwrite: true)
        return directory
    }

    static let base = #"""
    <!doctype html>
    <html lang="#(site.htmlLang)">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>#import("title") | #(site.name)</title>
    <meta name="generator" content="Exponential Edge #(page.edgeVersion)">
    <style>
    :root { --brand: #(site.primaryColor); --ink: rgb(29 35 43); --muted: rgb(91 100 112); --line: rgb(227 230 234); --paper: rgb(255 255 255); }
    @media (prefers-color-scheme: dark) { :root { --ink: rgb(232 235 239); --muted: rgb(163 172 184); --line: rgb(44 51 60); --paper: rgb(18 22 27); } }
    * { box-sizing: border-box; }
    body { margin: 0; font: 17px/1.6 system-ui, -apple-system, "Segoe UI", sans-serif; color: var(--ink); background: var(--paper); }
    header, main, footer { max-width: 60rem; margin: 0 auto; padding: 1rem 1.25rem; }
    header { display: flex; gap: 1rem; align-items: center; justify-content: space-between; border-bottom: 1px solid var(--line); }
    header a.brand { font-weight: 700; color: var(--ink); text-decoration: none; display: flex; gap: .6rem; align-items: center; }
    header img { height: 2rem; }
    nav.languages a { margin-left: .75rem; color: var(--muted); }
    nav.languages a.current { color: var(--brand); font-weight: 600; }
    a { color: var(--brand); }
    img { max-width: 100%; height: auto; }
    .edge-preview { background: rgb(180 83 9); color: white; padding: .5rem 1.25rem; text-align: center; }
    .edge-preview a { color: white; font-weight: 600; }
    ul.children { list-style: none; padding: 0; display: grid; gap: .75rem; grid-template-columns: repeat(auto-fill, minmax(16rem, 1fr)); }
    ul.children li { border: 1px solid var(--line); border-radius: .5rem; padding: .75rem 1rem; }
    footer { color: var(--muted); border-top: 1px solid var(--line); font-size: .9rem; }
    </style>
    </head>
    <body>
    #if(page.preview):<div class="edge-preview">Preview of a draft. <a href="/_edge/preview/exit?to=#(page.path)">Leave preview</a></div>#endif
    <header>
    <a class="brand" href="#(site.home)">#if(site.logoURL):<img src="#(site.logoURL)" alt="">#endif<span>#(site.name)</span></a>
    #if(count(site.languages) > 1):<nav class="languages">#for(language in site.languages):<a href="#(language.href)" class="#if(language.current):current#endif" hreflang="#(language.lang)">#(language.label)</a>#endfor</nav>#endif
    </header>
    <main>
    #import("body")
    </main>
    <footer>#if(site.footer):#(site.footer)#else:#(site.name)#if(site.tagline): | #(site.tagline)#endif#endif</footer>
    </body>
    </html>
    """#

    static let contentDefault = #"""
    #extend("base"):
    #export("title"):#(content.name)#endexport
    #export("body"):
    <article class="content content-#(content.classIdentifier)">
    <h1>#(content.name)</h1>
    #for(field in content.fields):
    #if(field.kind == "html"):<div class="field field-#(field.identifier)">#unsafeHTML(field.html)</div>
    #elseif(field.kind == "image"):<figure class="field field-#(field.identifier)"><img src="#(field.image.src)"#if(field.image.srcset): srcset="#(field.image.srcset)" sizes="(min-width: 60rem) 60rem, 100vw"#endif alt="#(field.image.alt)" loading="lazy"></figure>
    #elseif(field.kind == "text"):#if(field.identifier != "name" && field.identifier != "title" && field.identifier != "short_name"):<p class="field field-#(field.identifier)">#(field.text)</p>#endif
    #elseif(field.kind == "list"):<p class="field field-#(field.identifier)">#(field.text)</p>
    #endif
    #endfor
    </article>
    #extend("partials/children")
    #endexport
    #endextend
    """#

    static let folder = #"""
    #extend("base"):
    #export("title"):#(content.name)#endexport
    #export("body"):
    <h1>#(content.name)</h1>
    #for(field in content.fields):#if(field.kind == "html"):<div class="field field-#(field.identifier)">#unsafeHTML(field.html)</div>#endif#endfor
    #extend("partials/children")
    #endexport
    #endextend
    """#

    static let children = #"""
    #if(count(children) > 0):
    <ul class="children">
    #for(child in children):<li><a href="#(child.url)">#(child.name)</a></li>
    #endfor
    </ul>
    #endif
    """#

    static let error = #"""
    #extend("base"):
    #export("title"):#(error.title)#endexport
    #export("body"):
    <h1>#(error.title)</h1>
    #if(error.detail):<p>#(error.detail)</p>#endif
    <p><a href="/">Home</a></p>
    #endexport
    #endextend
    """#
}
