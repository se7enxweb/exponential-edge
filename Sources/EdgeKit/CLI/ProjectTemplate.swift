// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// `exp-edge init`: the layout of a new Edge project.
///
/// ```
/// edge.json                      the configuration (sites, backends, routes)
/// sites/<site>/templates/        Leaf templates (base, content/<class>, error, partials)
/// sites/<site>/public/           files served as they are (CSS, images, robots.txt)
/// var/                           static pre-renders and other data (not in version control)
/// ```
public enum ProjectTemplate {
    public struct Options: Sendable {
        public var directory: String
        public var siteID: String
        public var backend: String
        public var hosts: [String]
        public var name: String
        public var force: Bool

        public init(directory: String, siteID: String = "site", backend: String = "https://demo.exponential.earth", hosts: [String] = ["*"], name: String? = nil, force: Bool = false) {
            self.directory = directory
            self.siteID = siteID
            self.backend = backend
            self.hosts = hosts
            self.name = name ?? "Exponential Edge"
            self.force = force
        }
    }

    /// Writes the project; returns the files written. Refuses an existing `edge.json` unless `force`.
    @discardableResult
    public static func create(_ options: Options) throws -> [String] {
        let fm = FileManager.default
        let root = options.directory
        let configPath = root + "/edge.json"
        if fm.fileExists(atPath: configPath), !options.force {
            throw ConfigError("\(configPath) exists; pass --force to write over it")
        }
        var written: [String] = []
        func write(_ relative: String, _ text: String) throws {
            let path = root + "/" + relative
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if fm.fileExists(atPath: path), !options.force, relative != "edge.json" { return }
            try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            written.append(relative)
        }
        try write("edge.json", config(options))
        let templates = "sites/\(options.siteID)/templates"
        try DefaultTemplates.write(to: root + "/" + templates, overwrite: options.force)
        written += DefaultTemplates.files.keys.sorted().map { templates + "/" + $0 }
        try write("sites/\(options.siteID)/public/robots.txt", "User-agent: *\nAllow: /\n")
        try write(".gitignore", "var/\n.build/\n")
        try write("README.md", readme(options))
        return written
    }

    static func config(_ options: Options) -> String {
        let hosts = options.hosts.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        {
          "server": { "port": 8080, "dataDirectory": "var" },
          "cache": { "memoryMaxEntries": 10000 },
          "sites": [
            {
              "id": "\(options.siteID)",
              "hosts": [\(hosts)],
              "backend": {
                "nodes": [ { "url": "\(options.backend)", "weight": 1 } ],
                "strategy": "weighted",
                "healthCheck": { "path": "/api/content/v1/version", "intervalSeconds": 10 }
              },
              "branding": { "name": "\(options.name)", "primaryColor": "#1f4fbf" },
              "templates": "sites/\(options.siteID)/templates",
              "publicDirectory": "sites/\(options.siteID)/public",
              "routes": [
                { "path": "/api/graphql", "mode": "graphql" },
                { "path": "/api/menu", "mode": "api", "api": { "operation": "children", "locationId": 2, "pick": ["id", "name", "url", "classIdentifier"] } },
                { "path": "/var/**", "mode": "proxy" },
                { "path": "/", "mode": "static", "staticPaths": ["/"], "children": { "limit": 20 } },
                { "path": "/**", "mode": "ssr", "children": { "limit": 20 } }
              ],
              "cache": { "ttl": 60, "staleWhileRevalidate": 300, "staleIfError": 86400 }
            }
          ]
        }

        """
    }

    static func readme(_ options: Options) -> String {
        """
        # \(options.name)

        An [Exponential Edge](https://github.com/se7enxweb/exponential-edge) project: a fast front end for the
        Exponential site at \(options.backend).

        ```bash
        exp-edge dev                 # http://localhost:8080, live reload, no caches
        exp-edge build               # pre-render the static routes into var/static
        exp-edge serve               # production
        exp-edge check               # validate edge.json
        ```

        - `edge.json`: sites, backends (one URL or a cluster), routes and their rendering modes, cache policies.
        - `sites/\(options.siteID)/templates`: Leaf templates. `content/<class identifier>.leaf` renders a content class;
          `content/default.leaf` everything else.
        - `sites/\(options.siteID)/public`: files served as they are.

        Documentation: https://github.com/se7enxweb/exponential-edge/tree/main/docs

        """
    }
}

/// `exp-edge deploy`: the commands that ship a project, printed with `--dry-run` and run otherwise.
public enum Deployer {
    public enum Target: String, Sendable, CaseIterable {
        case rsync
        case docker
        case kubernetes
    }

    public struct Options: Sendable {
        public var target: Target
        public var projectDirectory: String
        /// rsync: `user@host:/srv/edge`; docker: the image (`ghcr.io/you/site:1`); kubernetes: the kustomize directory.
        public var destination: String
        public var reloadURL: String?
        public var delete: Bool

        public init(target: Target, projectDirectory: String, destination: String, reloadURL: String? = nil, delete: Bool = false) {
            self.target = target
            self.projectDirectory = projectDirectory
            self.destination = destination
            self.reloadURL = reloadURL
            self.delete = delete
        }
    }

    public static func plan(_ options: Options) -> [[String]] {
        var commands: [[String]] = []
        let dir = options.projectDirectory.hasSuffix("/") ? options.projectDirectory : options.projectDirectory + "/"
        switch options.target {
        case .rsync:
            var rsync = ["rsync", "-az", "--exclude", ".git", "--exclude", ".build"]
            if options.delete { rsync.append("--delete-after") }
            commands.append(rsync + [dir, options.destination])
        case .docker:
            commands.append(["docker", "build", "-t", options.destination, dir])
            commands.append(["docker", "push", options.destination])
        case .kubernetes:
            commands.append(["kubectl", "apply", "-k", options.destination])
            commands.append(["kubectl", "rollout", "status", "deployment/exponential-edge", "--timeout=120s"])
        }
        if let url = options.reloadURL {
            commands.append(["curl", "-fsS", "-X", "POST", "-H", "Authorization: Bearer ${EXP_EDGE_ADMIN_TOKEN}", url])
        }
        return commands
    }

    /// Runs the plan, stopping at the first failure. `${EXP_EDGE_ADMIN_TOKEN}` is filled from the environment.
    public static func execute(_ commands: [[String]], log: (String) -> Void = { print($0) }) -> Bool {
        let token = ProcessInfo.processInfo.environment["EXP_EDGE_ADMIN_TOKEN"] ?? ""
        for command in commands {
            guard let program = StaticBuilder.findExecutable(command[0]) else {
                log("not installed: \(command[0])")
                return false
            }
            log("$ " + command.joined(separator: " "))
            let arguments = command.dropFirst().map { $0.replacingOccurrences(of: "${EXP_EDGE_ADMIN_TOKEN}", with: token) }
            guard StaticBuilder.run(program, Array(arguments)) else {
                log("failed: \(command[0])")
                return false
            }
        }
        return true
    }
}
