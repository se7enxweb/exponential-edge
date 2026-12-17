# Exponential Edge

[![CI](https://github.com/se7enxweb/exponential-edge/actions/workflows/ci.yml/badge.svg)](https://github.com/se7enxweb/exponential-edge/actions/workflows/ci.yml) [![License: GPL-2.0-or-later](https://img.shields.io/badge/license-GPL--2.0--or--later-blue)](LICENSE)

- Documentation: [doc.exponential.earth](https://doc.exponential.earth)
- Knowledge base: [eZpedia](https://ezpedia.exponential.earth/en/exp/headless)
- Project: [exponential.earth](https://exponential.earth)

A web front end platform for [Exponential](https://github.com/se7enxweb/exponential) sites, written in Swift 6 on
Vapor 4. One Edge instance serves many sites; each site reads from an Exponential backend, either one installation or
a cluster of backend nodes, and is served fast: rendered on the server with Leaf, pre-rendered at publish time and
renewed by the kernel's publish webhook, cached in memory and in Valkey or Redis, with JSON and GraphQL routes for
apps.

It is the Exponential answer to "a Next.js app on Vercel": the same jobs (server rendering, incremental static
regeneration, API routes, image variants, draft preview, edge caching), done by one self-contained server you run
yourself or have run for you at a fixed price. [What maps to what, and what does not](docs/nextjs-vercel-comparison.md).

## What it does

| Area | Features |
|---|---|
| Sites | Many sites per instance, chosen by host name; white-label branding; per-site templates and public files |
| Backends | One URL or a cluster: weighted, least-latency or round-robin routing, active health checks, passive failure detection, failover to the next node, no session affinity needed |
| Rendering | Per route: `ssr` (Leaf on request), `static` (pre-rendered at build or first request, renewed by the publish webhook, ISR-like), `api` (JSON for apps), `graphql` (pass-through, anonymous queries cached), `proxy` (backend files) |
| Content | Read through [exponentialcms-client-swift](https://github.com/se7enxweb/exponentialcms-client-swift) (the content REST API); images through the kernel's image aliases; languages by path prefix and siteaccess |
| Caching | Memory LRU and Valkey/Redis, cache tags as the kernel names them, soft or hard purge by webhook, stale-while-revalidate, stale-if-error, request coalescing, ETag and 304, gzip and pre-compressed Brotli |
| Editorial | Draft preview with the kernel's preview tokens, in an HttpOnly cookie, never cached |
| Edge | Redirects and rewrites, per-site rate limits, security headers and CSP, CORS for API routes, HTTP/2 with TLS |
| Operations | Access log, Prometheus metrics, `/_edge/health/live` and `/_edge/health/ready`, configuration reload without a restart (SIGHUP, admin route, file watching) |
| Tooling | `exp-edge init`, `dev` (live reload against a remote backend), `build`, `check`, `deploy` |
| Deployment | Dockerfile, Compose (Edge, Valkey, an Exponential 6 backend), Kubernetes manifests, Helm chart, systemd unit |

## Quick start

With Docker, the Edge, Valkey and an Exponential 6 backend:

```bash
git clone https://github.com/se7enxweb/exponential-edge.git && cd exponential-edge
docker compose up -d
# after the backend's first start (a minute or two):
docker compose exec exponential php bin/php/console exp:graphql:enable --siteaccess=site --apply
open http://localhost:8080
```

With the image only, in front of a site you already have:

```bash
docker run -p 8080:8080 -v "$PWD/edge.json:/config/edge.json:ro" ghcr.io/se7enxweb/exponential-edge:0.1.0
```

From source (Swift 6 on Linux or macOS):

```bash
swift build -c release --product exp-edge
.build/release/exp-edge init my-site --backend https://www.example.com --site main
cd my-site && ../.build/release/exp-edge dev     # http://localhost:8080, live reload
```

Linux binaries for amd64 and arm64 are attached to each [release](https://github.com/se7enxweb/exponential-edge/releases).

## A site in `edge.json`

```json
{
  "sites": [
    {
      "id": "main",
      "hosts": ["www.example.com"],
      "backend": {
        "nodes": [
          { "url": "http://cms1.internal:8080", "weight": 2 },
          { "url": "http://cms2.internal:8080", "weight": 1 }
        ],
        "strategy": "leastLatency"
      },
      "branding": { "name": "Example", "primaryColor": "#0b6e4f" },
      "languages": [ { "prefix": "", "lang": "eng-GB" }, { "prefix": "/de", "lang": "ger-DE", "siteaccess": "ger" } ],
      "webhook": { "secretEnv": "EXP_EDGE_WEBHOOK_SECRET" },
      "routes": [
        { "path": "/api/graphql", "mode": "graphql" },
        { "path": "/api/menu", "mode": "api", "api": { "operation": "children", "locationId": 2, "pick": ["id", "name", "url"] } },
        { "path": "/news/**", "mode": "static", "staticChildrenOf": 61 },
        { "path": "/**", "mode": "ssr", "children": { "limit": 20 } }
      ]
    }
  ]
}
```

Register the Edge's webhook on the CMS so publishing renews its pages:

```bash
./console exp:graphql:webhooks --add=edge --url=https://www.example.com/_edge/revalidate \
    --events=publish,update,move,hide,reveal,trash,delete,clear --siteaccess=site --apply
```

## Documentation

- [Getting started](docs/getting-started.md): a project from `exp-edge init` to production
- [Configuration reference](docs/configuration.md): every key of `edge.json`
- [Rendering modes and routes](docs/rendering.md): SSR, static, API, GraphQL, proxy, images, preview, languages
- [Templates](docs/templates.md): the Leaf context and the built-in templates
- [Caching and revalidation](docs/caching.md): tags, webhooks, stale-while-revalidate, Valkey
- [Backends and clusters](docs/clusters.md): routing strategies, health checks, failover
- [Operations](docs/operations.md): metrics, health, logs, reload, security headers, rate limits, TLS and HTTP/2
- [Deployment](docs/deployment.md): Docker, Compose, Kubernetes, Helm, systemd
- [The exp-edge command](docs/cli.md)
- [Compared with Next.js and Vercel](docs/nextjs-vercel-comparison.md)

## Fixed price services

Exponential Edge is open source and complete: everything on this page runs on your own servers, under the GPL, with
no license fee and no usage meter. If you would rather not run it, [7x](https://se7enx.com) hosts Exponential Edge and
the Exponential backends behind it as a service at a fixed price agreed in advance: no bills that grow with requests,
bandwidth, function invocations or build minutes. The deployment model is the same either way (the Docker image, the
Helm chart or the systemd unit in this repository), so a site can move between self-hosting and hosting in both
directions. See [deployment](docs/deployment.md#fixed-price-services) and ask 7x at [se7enx.com](https://se7enx.com)
for a quote.

## Requirements

- An Exponential 6.0.15 or later backend with the content REST API (`/api/content/v1`); the GraphQL API for the
  `graphql` routes and draft preview; signed webhooks for revalidation.
- Swift 6.0 or later to build (Linux or macOS 13+), or the Docker image.
- Valkey 7+ or Redis 6.2+ for a cache shared by several Edge instances (optional).

## Related

- [exponentialcms-client-swift](https://github.com/se7enxweb/exponentialcms-client-swift): the Swift client the Edge
  reads content with.
- [@exponentialcms/edge](https://github.com/se7enxweb/exponentialcms-edge): the same caching and webhook ideas as a
  TypeScript library for Cloudflare Workers, Vercel and Netlify edge functions and Deno Deploy.
- [create-exponentialcms](https://github.com/se7enxweb/create-exponentialcms): Exponential 6 in a container and front
  end starters.

## Versions

The current version is `0.1.0`; the changes are in [CHANGELOG.md](CHANGELOG.md). Versions are tags `v<version>` on
`main`; a published version is never changed or replaced. The image is `ghcr.io/se7enxweb/exponential-edge:<version>`.

## License

GPL-2.0-or-later. See [LICENSE](LICENSE).
