# Compared with Next.js and Vercel

Next.js is a React framework; Vercel is a hosting platform built around it. Exponential Edge is one server that does
the front end jobs for sites whose content lives in Exponential. They overlap in purpose, not in how they work, so this
page lists what maps, what maps loosely and what has no counterpart.

## What maps

| Next.js / Vercel | Exponential Edge |
|---|---|
| Server-side rendering (dynamic routes) | `ssr` routes, Leaf templates, response cache |
| Static generation (`generateStaticParams`, `output: export`) | `static` routes and `exp-edge build` (`staticPaths`, `staticChildrenOf`) |
| Incremental static regeneration, `revalidate` | `static` routes renewed by the publish webhook; `revalidateSeconds` for a timer |
| On-demand revalidation (`revalidateTag`, `revalidatePath`) | the kernel's signed webhook purges by the kernel's own cache tags, no code needed |
| `stale-while-revalidate` on the CDN | `staleWhileRevalidate` and `staleIfError` per route |
| Route handlers / API routes | `api` routes (operations of the content REST API, `pick`), `graphql` pass-through |
| Draft mode | draft preview with the kernel's preview tokens (`/_edge/preview`) |
| `next/image` optimization | the kernel's image aliases through `/_edge/image`, cached; `src` and `srcset` in templates |
| i18n routing | `languages`: path prefix, locale and siteaccess |
| `redirects`, `rewrites`, `headers` in `next.config.js` | `redirects`, `rewrites`, `security.headers` in `edge.json` |
| Middleware (rate limits, headers) | built-in rate limits, security headers, CSP, CORS |
| `next dev` with fast refresh | `exp-edge dev`: live reload against a remote backend |
| `vercel deploy` | `exp-edge deploy`, or the image, the Helm chart, the systemd unit |
| Multiple projects / domains | many sites per instance, chosen by host name, white-label branding |
| Vercel Edge Network cache | the Edge's memory and Valkey/Redis cache, `Cache-Tag` for a CDN in front |
| Observability | Prometheus metrics, access log, health routes |

## What maps loosely

- **React components and client-side navigation.** Templates are Leaf (server-side HTML), not React. Pages are
  ordinary HTML that any JavaScript can enhance; there is no hydration, no React Server Components and no client
  router. Teams that want React in the browser can keep a Next.js, Nuxt, Astro or SvelteKit app and use the Edge's
  `api` and `graphql` routes as its cached backend for frontend.
- **Edge functions.** The Edge runs where you deploy it (one region or many, behind your load balancer or CDN). It is
  not spread over a provider's points of presence automatically; put a CDN in front for that and use `emitCacheTags`.
- **Image optimization.** Sizes and formats are defined by image aliases on the CMS; the Edge does not resize on its
  own or negotiate AVIF/WebP per request.
- **Preview.** Drafts come through GraphQL `preview(token:)` with the fields a fragment selects; listings show
  published content.

## What does not exist here

- Serverless functions, per-request billing and scale-to-zero: the Edge is a long-running server.
- Build-time data fetching from arbitrary sources: content comes from Exponential backends.
- Analytics, Web Vitals collection, A/B testing and feature flags as platform services.
- Preview deployments per git branch: deploy a second instance with its own `edge.json` if you need one.
- A plugin or package ecosystem of its own: Leaf templates, Swift and the Exponential kernel are the extension points.

## Cost model

Vercel's plans combine a seat price with usage (requests, bandwidth, function time, image transformations). The Edge
has no usage component: self-hosted it costs the servers it runs on, and hosted by [7x](https://se7enx.com) it is a
fixed price agreed in advance ([fixed price services](deployment.md#fixed-price-services)).
