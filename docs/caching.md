# Caching and revalidation

## The response cache

Every cacheable response (pages, API and GraphQL answers, files, images) is kept under a key of site, language and
path (and query string for `ssr`, `api` and `proxy`), with:

- its **cache tags**, the names the kernel uses: `c<content id>`, `l<location id>`, `p<location id>` for every
  location on its path, `pl<location id>` when it lists children, `dq` for search answers and 404s;
- its **policy**: `ttl` (fresh), `staleWhileRevalidate` (served while a new one is made in the background),
  `staleIfError` (served when making a new one fails), `browserMaxAge` (sent to browsers);
- an **ETag** (SHA-256 of the body): a matching `If-None-Match` gets 304.

| State | Answer | `X-Edge-Cache` |
|---|---|---|
| no entry | made now and stored | `MISS` |
| fresh | the entry | `HIT` (`STATIC` for static pages) |
| stale (within `staleWhileRevalidate`, or purged softly) | the entry; a new one is made in the background | `STALE` |
| expired | made now; on failure the entry within `staleIfError` | `EXPIRED`, `STALE-IF-ERROR` |
| preview, dev mode, signed-in GraphQL | made now, not stored, `Cache-Control: private, no-store` | `PREVIEW`, `BYPASS` |

Requests for a key that is being made wait for that one render instead of starting their own (request coalescing), so
a popular page that expires costs the backend one request.

## Memory and Valkey/Redis

Without further settings each instance keeps an in-memory LRU cache (`cache.memoryMaxEntries`,
`cache.memoryMaxBytes`). With `cache.redisURL` (or `EXP_EDGE_REDIS_URL`), Valkey or Redis is shared by all instances:
one key per response, one set per tag and per site, keys expiring when no policy can use them any more. The memory
cache then stays in front of it, but keeps entries for two seconds only, so a purge on one instance reaches the others
within that time. A cache outage is logged and counts as a miss.

## Revalidation by the publish webhook

The kernel signs and sends an event when content changes. Register the Edge on the CMS:

```bash
./console exp:graphql:webhooks --add=edge --url=https://www.example.com/_edge/revalidate \
    --events=publish,update,move,hide,reveal,trash,delete,clear --siteaccess=site --apply
```

`--apply` prints the signing secret once; put it into `EXP_EDGE_WEBHOOK_SECRET` and the site's
`"webhook": { "secretEnv": "EXP_EDGE_WEBHOOK_SECRET" }`. The Edge:

1. answers 405 to anything but POST, 413 above 1 MiB;
2. checks `X-Exponential-Timestamp` (within 300 s) and `X-Exponential-Signature` (HMAC-SHA-256 of
   `<timestamp>.<body>`; both signatures during a secret rotation): 401 `missing`, `stale_timestamp` or
   `bad_signature`;
3. reads `data.contentEvent` (400 otherwise) and answers 200 `duplicate` for a delivery id it handled before;
4. computes the tags (`c`, `l`, `pl`/`l`/`p` of parents, `p` along the paths, `dq` for content changes; `ez-all` for
   `clear`, which purges the whole site);
5. purges matching responses: `soft` (default) marks them stale, so the next visitor gets the old page once while
   the new one is made; `hard` drops them;
6. renders the matching static pages again in the background and replaces them on disk;
7. answers 204. A failure answers 500, and the CMS sends the event again later.

Without the webhook, pages are renewed by their `ttl` only.

## Compression

Compressible responses are gzip- or deflate-compressed when the browser accepts it (`server.compression`). Static
pages built with `--brotli` are served from their `.br` copy to browsers that accept Brotli. For Brotli on every
response, put a proxy that does it (or a CDN) in front.

## A CDN in front

`emitCacheTags: true` sends `Cache-Tag: c58,l60,...` with each cached response. A CDN that purges by tag (Cloudflare,
Fastly, Akamai) can then be purged with the same tags, for example by a second webhook end point using
[@exponentialcms/edge](https://github.com/se7enxweb/exponentialcms-edge). `browserMaxAge` sets `max-age` for
browsers; it is 0 by default so revalidation by the Edge reaches visitors at once.
