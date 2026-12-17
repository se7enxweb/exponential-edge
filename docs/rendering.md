# Rendering modes and routes

Each request is matched in this order:

1. The Edge's own routes under `/_edge/` (health, metrics, admin reload, dev), then the site's webhook, preview and
   image paths.
2. Redirects (the first rule that matches answers), then rewrites (the first rule that matches changes the path).
3. A file of the site's `publicDirectory`, for GET and HEAD.
4. The language prefix is taken off the path (`/de/about` becomes `/about` in `ger-DE`).
5. The most specific route: exact paths before `*` patterns before `**` patterns, longer before shorter, then the
   order in the file.

## Default routes

A site without `routes` gets:

```json
[
  { "path": "/api/graphql", "mode": "graphql", "cache": { "ttl": 30, "staleWhileRevalidate": 60, "staleIfError": 600 } },
  { "path": "/var/**", "mode": "proxy", "cache": { "ttl": 3600, "staleWhileRevalidate": 86400, "browserMaxAge": 3600 } },
  { "path": "/**", "mode": "ssr", "children": { "limit": 20 } }
]
```

## ssr: server-side rendering

The path is resolved with the content REST API (`/resolve?path=`), in the request's language, with the image aliases
the site uses. The content and, with `children`, its children are rendered with the route's template, else
`content/<class identifier>`, else `content/default`. The result is cached with the content's tags and the route's
cache policy ([caching](caching.md)). A path the backend does not know gives the `error` template with 404, cached for
at most a minute and dropped by the next content change.

## static: pre-rendering at publish time

Like `ssr`, but the page is kept on disk in `<dataDirectory>/static/<site>/<path>/index.html` and has no expiry. It
is made by `exp-edge build` (for `staticPaths` and `staticChildrenOf`) or on the first request, and made again in the
background when the publish webhook names one of its tags: incremental static regeneration driven by the CMS rather
than by a timer. `revalidateSeconds` adds a timer as well. While a page is being made again, the previous one is
served. Static pages ignore the query string. With `exp-edge build --brotli`, browsers that accept Brotli get the
pre-compressed copy.

## api: JSON for apps (backend for frontend)

One operation of the content REST API, its answer reduced with `pick` and cached with its tags:

| Operation | Input | Answer |
|---|---|---|
| `resolve` | `?path=`, or the rest of the path after a `/**` route prefix | a content item |
| `location` | `locationId`, or `?id=` | a content item |
| `children` | `locationId`, or `?id=`; `?limit=` (max 100), `?offset=`, `?class=` | a page: `items`, `total`, `limit`, `offset`, `links` |
| `search` | `?q=` (required), `?class=`, `?id=` (parent location), `?limit=`, `?offset=` | a page |

`pick` keeps only the listed keys of each item (`["id", "name", "url"]`). Errors are RFC 9457 problems. Browsers on
other origins need `corsOrigins`.

## graphql: GraphQL pass-through

GET and POST go to the backend's GraphQL end point in the request's language and siteaccess. A request without
`Authorization` and without a session cookie whose document has no `mutation` or `subscription` is cached: the key
is a hash of the method, path, query string and body; the tags are those the backend sent in
`X-Exponential-Cache-Tags` (else `graphql`, cleared by any content change); answers with `errors` are not kept. Other
requests pass through uncached, and a mutation is never sent to a second node.

## proxy: backend files

GET and HEAD pass to the backend at the same path (or `backendPath`), cached by the route's policy. Use it for
`/var/` (images and files the kernel serves) and `/design/` or `/extension/` assets.

## Images

`/_edge/image/<content id>/<field>/<alias>` serves the variation the kernel makes for an image alias
(`image.ini [AliasSettings]`): the Edge asks `/api/content/v1/media/images/<id>/<field>?aliases=<alias>`, fetches
the variation from the backend by its path (never from another host) and caches it with the content's tag for
`images.maxAgeSeconds`. `images.aliases` limits which aliases may be asked for. Templates get `image.src` (the
`defaultAlias`) and `image.srcset` (the `srcsetAliases` with their widths) already pointing at this route. Resizing
is the kernel's job: the aliases define the sizes and filters, the Edge serves and caches the results.

## Draft preview

An editor creates a preview token on the CMS (`createPreviewToken(id:, version:, language:, ttl:)`) and opens:

```text
https://www.example.com/_edge/preview?token=<token>&to=/the/page
```

The Edge checks the token with the backend's `preview(token:)`, keeps it in the HttpOnly, SameSite=Lax cookie
`exp_preview` and redirects to the page. While the cookie is there, every page is rendered uncached
(`Cache-Control: private, no-store`), and the page whose address matches the previewed content shows the draft,
with a banner and a link to `/_edge/preview/exit`. The draft carries the common fields (name, class, language,
location); `preview.fragment` adds class fields, e.g. `... on article { intro { html } body { html } }`, which
templates read from `content.fields` and `content.preview`. An expired token shows the published page and drops the
cookie.

Pending on the kernel side: the content REST API has no preview operation, so a draft is read through GraphQL and
only the fields the fragment selects are available; listings and children always show published content.

## Languages

```json
"languages": [
  { "prefix": "", "lang": "eng-GB", "label": "English" },
  { "prefix": "/de", "lang": "ger-DE", "siteaccess": "ger", "label": "Deutsch" }
]
```

A request under `/de` reads content in `ger-DE` (`lang=`) through the siteaccess `ger` (`X-Siteaccess`), links
carry the prefix, and templates get `site.languages` for a language switcher and `site.htmlLang` (`de-DE`) for
`<html lang>`. The cache keeps each language apart because the prefix is part of the path.
