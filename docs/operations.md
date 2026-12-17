# Operations

## Health routes

| Route | Answers |
|---|---|
| `GET /_edge/health/live` | 200 `ok` while the process serves requests: the liveness and readiness probe of a load balancer |
| `GET /_edge/health/ready` | JSON with every site's nodes (healthy, latency, failures); 503 when a site has no healthy backend node: alert on it |

Keep the load balancer on `live`: the Edge still serves cached and static pages while a backend is down, and taking
it out of rotation would turn a backend outage into a site outage.

## Metrics

`GET /_edge/metrics` (`metrics.path`, optionally with `metrics.token`) in the Prometheus text format:

| Metric | Labels |
|---|---|
| `edge_requests_total` | `site`, `status` (`2xx`...), `cache` (`HIT`, `MISS`, `STALE`, `STATIC`, ...) |
| `edge_request_duration_seconds` (histogram) | `site` |
| `edge_backend_requests_total` | `site`, `node`, `outcome` (`ok`, `final`, `failover`) |
| `edge_backend_node_healthy`, `edge_backend_node_latency_ms` | `site`, `node` |
| `edge_cache_events_total` | `site`, `event` (`store`, `revalidated`, `purged`) |
| `edge_webhooks_total` | `site`, `result` (`ok`, `duplicate`, `bad_signature`, ...) |
| `edge_static_renders_total` | `site`, `trigger` (`build`, `webhook`) |
| `edge_rate_limited_total` | `site` |
| `edge_config_reloads_total` | `result` |
| `edge_info` | `version` |

## Access log

One line per request on the standard log (`server.accessLog`):

```text
203.0.113.7 main "GET /news?page=2" 200 18342 3.1ms cache=HIT "Mozilla/5.0 ..."
```

Log level and format follow Vapor (`--log`, `LOG_LEVEL`).

## Configuration reload

Without a restart and without dropping a request:

- `kill -HUP <pid>` (`systemctl reload exponential-edge`);
- `POST /_edge/admin/reload` with `Authorization: Bearer <server.adminToken>`: 200, or 422 with the reason;
- `--watch-config` / `EXP_EDGE_WATCH_CONFIG=1`: when the file changes (a Kubernetes ConfigMap update);
- `exp-edge dev` does it on every change.

The new configuration is checked first; a broken one is refused and the running one stays. Requests in flight finish
on the configuration they started with. Sites whose settings changed have their cached pages marked stale. Address,
port, TLS and the data directory need a restart.

## Security headers

Every response of a site gets its `security` headers unless the response set them: Content-Security-Policy,
Strict-Transport-Security (HTTPS only), X-Frame-Options, Referrer-Policy, Permissions-Policy,
`X-Content-Type-Options: nosniff`, and any `security.headers`. The default CSP allows inline styles (the built-in
templates use one style block) and no inline scripts. Dev mode sends no CSP.

## Rate limits

`rateLimit: { "requestsPerMinute": 600, "burst": 100 }` gives each client address a token bucket; over it the answer
is 429 with `Retry-After`. Behind a proxy set `server.trustForwardedHeaders` so the address is the visitor's, not the
proxy's. Health and metrics routes are not limited. Limits are per instance.

## TLS and HTTP/2

With `server.tlsCertificate` and `server.tlsPrivateKey` (PEM) the Edge speaks HTTPS, and HTTP/2 by ALPN when
`server.http2` is on. Without them it speaks HTTP/1.1; put a TLS proxy or load balancer in front (it can speak HTTP/2
to browsers), and set `trustForwardedHeaders` so HSTS and secure cookies know the request was HTTPS.
