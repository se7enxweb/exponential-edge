// SPDX-License-Identifier: GPL-2.0-or-later

import EdgeKit
import Foundation
import Vapor

/// `exp-edge <command> [options]`. `serve` and `dev` hand the rest of the command line to Vapor's `serve`
/// (`--hostname`, `--port`, `--bind`); the configuration file is `--config` (default `edge.json`, or `EXP_EDGE_CONFIG`).
struct CommandLineArguments {
    var command: String
    var rest: [String]
    var options: [String: String] = [:]
    var flags: Set<String> = []
    var positional: [String] = []

    init(_ arguments: [String]) {
        var list = Array(arguments.dropFirst())
        command = list.first.map { $0.hasPrefix("-") ? "serve" : $0 } ?? "help"
        if let first = list.first, !first.hasPrefix("-") { list.removeFirst() }
        rest = []
        var index = 0
        let valued: Set<String> = ["--config", "--backend", "--site", "--host", "--name", "--target", "--to", "--reload-url", "--hostname", "--port", "--bind", "--env", "--log", "--project"]
        while index < list.count {
            let item = list[index]
            if item.hasPrefix("--"), let eq = item.firstIndex(of: "=") {
                options[String(item[..<eq])] = String(item[item.index(after: eq)...])
                rest.append(item)
            } else if valued.contains(item), index + 1 < list.count {
                options[item] = list[index + 1]
                rest.append(contentsOf: [item, list[index + 1]])
                index += 1
            } else if item.hasPrefix("-") {
                flags.insert(item)
                rest.append(item)
            } else {
                positional.append(item)
                rest.append(item)
            }
            index += 1
        }
    }

    var configPath: String {
        options["--config"] ?? ProcessInfo.processInfo.environment["EXP_EDGE_CONFIG"] ?? "edge.json"
    }

    /// The arguments Vapor's `serve` understands.
    var serveArguments: [String] {
        var out: [String] = []
        for key in ["--hostname", "--port", "--bind", "--env", "--log"] {
            if let value = options[key] { out += [key, value] }
        }
        return out
    }
}

let usage = """
exp-edge \(EdgeVersion.current): the Exponential Edge web front end

  exp-edge serve   [--config edge.json] [--hostname H] [--port P] [--watch-config]   run the server
  exp-edge dev     [--config edge.json] [--port P]                  run with live reload, no caches
  exp-edge init    <directory> [--backend URL] [--site ID] [--host NAME] [--name TITLE] [--force]
  exp-edge build   [--config edge.json] [--site ID] [--brotli]      pre-render the static routes
  exp-edge check   [--config edge.json]                             validate the configuration
  exp-edge deploy  --target rsync|docker|kubernetes --to DEST [--project DIR] [--reload-url URL] [--delete] [--dry-run]
  exp-edge version

Documentation: https://github.com/se7enxweb/exponential-edge/tree/main/docs
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let parsed = CommandLineArguments(CommandLine.arguments)

switch parsed.command {
case "help", "--help", "-h":
    print(usage)

case "version", "--version":
    print(EdgeVersion.current)

case "init":
    guard let directory = parsed.positional.first else { fail("exp-edge init <directory>") }
    var options = ProjectTemplate.Options(directory: directory, force: parsed.flags.contains("--force"))
    if let backend = parsed.options["--backend"] { options.backend = backend }
    if let site = parsed.options["--site"] { options.siteID = site }
    if let host = parsed.options["--host"] { options.hosts = [host] }
    if let name = parsed.options["--name"] { options.name = name }
    do {
        let files = try ProjectTemplate.create(options)
        print("created \(directory):")
        for file in files { print("  \(file)") }
        print("next: cd \(directory) && exp-edge dev")
    } catch {
        fail("init failed: \(error)")
    }

case "check":
    do {
        let config = try ConfigLoader.load(path: parsed.configPath)
        print("\(parsed.configPath): OK, \(config.sites.count) site(s)")
        for site in config.sites {
            print("  \(site.id): hosts \(site.hosts.joined(separator: ", ")); \(site.backend.nodes.count) backend node(s), \(site.backend.strategy.rawValue); \(site.routes.count) route(s)")
        }
    } catch {
        fail("\(error)")
    }

case "deploy":
    guard let targetName = parsed.options["--target"], let target = Deployer.Target(rawValue: targetName) else {
        fail("--target is one of: \(Deployer.Target.allCases.map(\.rawValue).joined(separator: ", "))")
    }
    guard let destination = parsed.options["--to"] else { fail("--to is needed (rsync destination, image name or kustomize directory)") }
    let options = Deployer.Options(target: target, projectDirectory: parsed.options["--project"] ?? ".", destination: destination, reloadURL: parsed.options["--reload-url"], delete: parsed.flags.contains("--delete"))
    let plan = Deployer.plan(options)
    if parsed.flags.contains("--dry-run") {
        for command in plan { print(command.joined(separator: " ")) }
    } else if !Deployer.execute(plan) {
        exit(1)
    }

case "build":
    do {
        let config = try ConfigLoader.load(path: parsed.configPath)
        var env = Environment(name: "production", arguments: ["exp-edge"])
        try LoggingSystem.bootstrap(from: &env)
        let app = try await Application.make(env)
        let runtime = try Edge.configure(app, config: config, options: EdgeOptions(configPath: parsed.configPath, healthChecks: false))
        let report = await StaticBuilder(runtime: runtime).build(siteID: parsed.options["--site"], brotli: parsed.flags.contains("--brotli"))
        print("built \(report.rendered.count) page(s)\(report.brotli > 0 ? ", \(report.brotli) Brotli copies" : "") into \(config.server.dataDirectory)/static; \(report.failed.count) failed")
        try await app.asyncShutdown()
        if !report.failed.isEmpty { exit(1) }
    } catch {
        fail("build failed: \(error)")
    }

case "serve", "dev":
    let config: EdgeConfig
    do {
        config = try ConfigLoader.load(path: parsed.configPath)
    } catch {
        fail("\(error)")
    }
    let dev = parsed.command == "dev"
    var env = try Environment.detect(arguments: ["exp-edge", "serve"] + parsed.serveArguments)
    if dev, !parsed.serveArguments.contains("--env") { env = Environment(name: "development", arguments: env.arguments) }
    try LoggingSystem.bootstrap(from: &env)
    let app = try await Application.make(env)
    do {
        let watch = parsed.flags.contains("--watch-config") || ProcessInfo.processInfo.environment["EXP_EDGE_WATCH_CONFIG"] == "1"
        try Edge.configure(app, config: config, options: EdgeOptions(configPath: parsed.configPath, devMode: dev, watchConfig: watch))
        if dev { app.logger.notice("dev mode: no response cache, templates read on every request, live reload on") }
        try await app.execute()
    } catch {
        app.logger.report(error: error)
        try? await app.asyncShutdown()
        exit(1)
    }
    try await app.asyncShutdown()

default:
    fail("unknown command \(parsed.command)\n\n" + usage)
}
