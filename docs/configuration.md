# Configuration reference

One JSON file, `edge.json`. Every key has a default except `sites`, each site's `id` and `backend`. Relative paths
are relative to the file. `exp-edge check` validates it; a reload that fails validation keeps the running
configuration. Secrets are best given through environment variables (`...Env` keys).

## Top level

| Key | Default | |
|---|---|---|
| `server` | | see below |
| `cache` | | see below |
| `metrics` | | see below |
| `sites` | required | one entry per site |

## server

| Key | Default | |
|---|---|---|
| `hostname` | `0.0.0.0` | address to listen on (`serve --hostname` wins) |
| `port` | `8080` | (`serve --port` wins) |
| `tlsCertificate`, `tlsPrivateKey` | none | PEM files; with both the server speaks TLS |
| `http2` | `true` | HTTP/2 (with TLS, negotiated by ALPN) next to HTTP/1.1 |
| `compression` | `true` | gzip/deflate of compressible responses |
| `accessLog` | `true` | one log line per request |
| `dataDirectory` | `var` | static pre-renders live in `<dataDirectory>/static` |
| `trustForwardedHeaders` | `false` | use `X-Forwarded-For` / `X-Forwarded-Proto` (only behind your own proxy) |
| `adminToken`, `adminTokenEnv` | none | bearer token of `POST /_edge/admin/reload`; the route is off without one |

Address, port, TLS and the data directory change only on a restart; everything else reloads.

## cache

| Key | Default | |
|---|---|---|
| `memoryMaxEntries` | `10000` | in-memory responses, least recently used dropped first |
| `memoryMaxBytes` | `268435456` | 256 MiB |
| `redisURL`, `redisURLEnv` | env `EXP_EDGE_REDIS_URL` | Valkey or Redis (`redis://host:6379`), shared by every instance |
| `redisKeyPrefix` | `exp-edge:` | |
| `maxBodyBytes` | `8388608` | larger responses are served but not cached |

## metrics

| Key | Default | |
|---|---|---|
| `enabled` | `true` | |
| `path` | `/_edge/metrics` | Prometheus text format |
| `token` | none | require `Authorization: Bearer <token>` |

## sites[]

| Key | Default | |
|---|---|---|
| `id` | required | lowercase letters, digits, `-`, `_` |
| `hosts` | `["*"]` | host names; `*` takes every host no other site claims |
| `backend` | required | see below |
| `branding` | `{ "name": <id> }` | `name`, `tagline`, `logoURL`, `primaryColor`, `footer`, `extra` (any strings) |
| `templates` | `sites/<id>/templates` | Leaf templates; the built-in ones fill in |
| `publicDirectory` | none | files served as they are, before any route |
| `languages` | `[]` | `{ "prefix": "/de", "lang": "ger-DE", "siteaccess": "ger", "label": "Deutsch" }`; `prefix: ""` is the root language |
| `routes` | see [rendering](rendering.md#default-routes) | first the most specific match |
| `redirects` | `[]` | `{ "from": "/old/*", "to": "/new/*", "status": 301 }` |
| `rewrites` | `[]` | `{ "from": "/team", "to": "/about" }` (served as if `to` had been asked) |
| `rateLimit` | none | `{ "requestsPerMinute": 600, "burst": 100 }` per client address |
| `security` | see below | |
| `webhook` | none | `{ "secret" or "secretEnv", "path": "/_edge/revalidate", "toleranceSeconds": 300, "purge": "soft" \| "hard" }` |
| `preview` | on | `{ "enabled", "path": "/_edge/preview", "cookieName": "exp_preview", "maxAgeSeconds": 3600, "fragment": "" }` |
| `images` | on | `{ "enabled", "path": "/_edge/image", "aliases": [], "defaultAlias": "large", "srcsetAliases": ["small","medium","large"], "maxAgeSeconds": 86400 }` |
| `cache` | `{ "ttl": 60, "staleWhileRevalidate": 300, "staleIfError": 86400, "browserMaxAge": 0 }` | default policy of `ssr`, `api` and `proxy` routes |
| `emitCacheTags` | `false` | send `Cache-Tag` for a CDN in front |
| `corsOrigins` | `[]` | origins allowed to call `api` and `graphql` routes from a browser (`*` for any) |

### backend

| Key | Default | |
|---|---|---|
| `url` | | shorthand for one node |
| `nodes` | | `[{ "url": "http://cms1:8080", "weight": 1 }]`; weight 0 takes a node out |
| `strategy` | `weighted` | `weighted`, `leastLatency` or `roundRobin` ([clusters](clusters.md)) |
| `healthCheck` | | `{ "enabled": true, "path": "/api/content/v1/health/ready", "intervalSeconds": 10, "timeoutSeconds": 2, "unhealthyThreshold": 2, "healthyThreshold": 2 }` |
| `timeoutSeconds` | `10` | per backend request |
| `maxAttempts` | `3` | nodes one request may try |
| `contentPath` | `/api/content/v1` | |
| `graphqlPath` | `/api/graphql` | |
| `apiKey`, `apiKeyEnv` | none | sent as `Authorization: Bearer` (a public read key; never a key with write scopes) |
| `siteaccess` | none | sent as `X-Siteaccess` unless a language names its own |

### security

| Key | Default |
|---|---|
| `contentSecurityPolicy` | `default-src 'self'; img-src 'self' https: data:; style-src 'self' 'unsafe-inline'; script-src 'self'; frame-ancestors 'self'; base-uri 'self'; form-action 'self'` |
| `hsts` | `max-age=31536000; includeSubDomains` (HTTPS requests only) |
| `frameOptions` | `SAMEORIGIN` |
| `referrerPolicy` | `strict-origin-when-cross-origin` |
| `permissionsPolicy` | `camera=(), microphone=(), geolocation=()` |
| `headers` | `{}`: more headers |

A key set to `null` sends no such header. `X-Content-Type-Options: nosniff` is always sent. Headers a response
already has are kept.

### routes[]

| Key | Default | |
|---|---|---|
| `path` | required | `/about`, `/news/*` (one segment), `/blog/**` (the prefix and everything below) |
| `mode` | `ssr` | `ssr`, `static`, `api`, `graphql`, `proxy` |
| `template` | `content/<class>`, else `content/default` | |
| `children` | none | `{ "limit": 20, "classes": "article,blog_post" }`: children for listings |
| `cache` | the site's | a cache policy |
| `api` | | for `api` routes: `{ "operation": "resolve" \| "location" \| "children" \| "search", "locationId", "pick": [], "imageAliases" }` |
| `staticPaths` | `[]` | paths `exp-edge build` pre-renders |
| `staticChildrenOf` | none | also pre-render the children of this location |
| `revalidateSeconds` | none | static pages are also renewed after this time (time-based ISR) |
| `backendPath` | the request path | for `proxy` and `graphql` |
