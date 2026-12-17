# The exp-edge command

```text
exp-edge serve   [--config edge.json] [--hostname H] [--port P] [--watch-config]
exp-edge dev     [--config edge.json] [--port P]
exp-edge init    <directory> [--backend URL] [--site ID] [--host NAME] [--name TITLE] [--force]
exp-edge build   [--config edge.json] [--site ID] [--brotli]
exp-edge check   [--config edge.json]
exp-edge deploy  --target rsync|docker|kubernetes --to DEST [--project DIR] [--reload-url URL] [--delete] [--dry-run]
exp-edge version
```

The configuration file is `--config`, else the variable `EXP_EDGE_CONFIG`, else `edge.json` in the current directory.
Relative paths inside it (templates, public files, the data directory) are relative to the file.

## serve

Runs the server. `--hostname` and `--port` override `server.hostname` and `server.port`. `--watch-config` (or
`EXP_EDGE_WATCH_CONFIG=1`) reloads the configuration when the file changes, checked every five seconds; SIGHUP and
`POST /_edge/admin/reload` reload it at any time. Logging follows Vapor: `--log debug`, or `LOG_LEVEL`.

## dev

`serve` for development: no response cache, templates read on every request, no Content-Security-Policy header, and
a small script in every HTML page that reloads the browser when `edge.json`, a template or a public file changes
(polled once a second). Point the configuration at a remote backend; nothing needs to run locally but the Edge.

## init

Writes a new project (see [getting started](getting-started.md)). An existing `edge.json` is kept unless `--force`.

## build

Renders every path of every `static` route into `<dataDirectory>/static/<site>/<path>/index.html`, with the
metadata next to it. Paths come from `staticPaths` and, for `staticChildrenOf`, from the children of that location in
every language of the site. `--site` limits it to one site. `--brotli` also writes `index.html.br` with the `brotli`
program, served to browsers that accept Brotli. The command exits non-zero when a page failed.

## check

Loads and validates the configuration and prints a summary: sites, hosts, backend nodes and routes.

## deploy

Prints (`--dry-run`) or runs the commands that ship a project:

| Target | `--to` | Commands |
|---|---|---|
| `rsync` | `user@host:/srv/edge` | `rsync -az` of the project (without `.git` and `.build`; `--delete` removes files gone locally) |
| `docker` | an image name | `docker build` of the project directory and `docker push` |
| `kubernetes` | a kustomize directory | `kubectl apply -k` and `kubectl rollout status` |

`--reload-url https://www.example.com/_edge/admin/reload` adds a reload call with the token in
`EXP_EDGE_ADMIN_TOKEN`. The command stops at the first failing step.
