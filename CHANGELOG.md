# Changelog

## 0.1.0 (2026-12-17)

The first release.

- Added: Multi-site front end: sites chosen by host name, white-label branding, per-site Leaf templates and public
  files, built-in templates as a fallback.
- Added: Backends as one URL or a cluster: weighted, least-latency and round-robin routing, active health probes,
  passive failure detection, failover to the next node, no session affinity.
- Added: Rendering modes per route: `ssr`, `static` (pre-rendered by `exp-edge build` or on first request, renewed by
  the publish webhook), `api` (operations of the content REST API, reduced with `pick`), `graphql` (pass-through,
  anonymous reads cached) and `proxy` (backend files).
- Added: Content read with exponentialcms-client-swift 0.0.2; images through the kernel's image aliases at
  `/_edge/image`; languages by path prefix, locale and siteaccess.
- Added: Response cache in memory and Valkey/Redis with the kernel's cache tags, soft and hard purge, stale-while-
  revalidate, stale-if-error, request coalescing, ETag and 304, gzip and pre-compressed Brotli for static pages.
- Added: Signed webhook receiver (`/_edge/revalidate`): signature and timestamp checks, duplicate deliveries,
  purge by tag, static pages rendered again in the background.
- Added: Draft preview with the kernel's preview tokens, kept in an HttpOnly cookie and never cached.
- Added: Redirects, rewrites, per-site rate limits, security headers with a Content-Security-Policy, CORS for API
  routes, TLS with HTTP/2.
- Added: Access log, Prometheus metrics, `/_edge/health/live` and `/_edge/health/ready`, configuration reload by
  SIGHUP, admin route or file watching, without a restart.
- Added: The `exp-edge` command: `serve`, `dev` (live reload against a remote backend), `init`, `build`, `check`,
  `deploy`.
- Added: Dockerfile and a multi-architecture image on ghcr.io, Compose with Valkey and an Exponential 6 backend,
  Kubernetes manifests, a Helm chart and a systemd unit.
