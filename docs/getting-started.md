# Getting started

From an empty directory to a site in production in five steps.

## 1. Install

Pick one:

- The Docker image: `docker pull ghcr.io/se7enxweb/exponential-edge:0.1.0`
- A Linux binary (amd64 or arm64) from the [releases](https://github.com/se7enxweb/exponential-edge/releases); it needs
  `libcurl4` and `libxml2` (installed on most systems).
- From source with Swift 6: `swift build -c release --product exp-edge`, then copy `.build/release/exp-edge` to your
  `PATH`.

## 2. Create a project

```bash
exp-edge init my-site --backend https://www.example.com --site main --name "My Site"
cd my-site
```

This writes:

```text
edge.json                      the configuration: sites, backends, routes, caches
sites/main/templates/          Leaf templates: base, content/default, content/folder, error, partials/children
sites/main/public/             files served as they are (robots.txt to start with)
.gitignore                     var/ (static pre-renders) stays out of version control
README.md
```

The backend is an Exponential 6.0.15 or later installation whose content REST API answers at
`<backend>/api/content/v1` (it does by default). Check it with `curl <backend>/api/content/v1/version`.

## 3. Develop

```bash
exp-edge dev
```

The site is at http://localhost:8080. In dev mode the Edge keeps no response cache, reads templates on every request,
watches `edge.json`, the templates and the public files, and reloads the browser when one of them changes. It reads
the remote backend you configured, so you work on the real content without running the CMS locally.

Make a template for a content class by adding `sites/main/templates/content/<class identifier>.leaf`; see
[templates](templates.md).

## 4. Choose rendering per route

The routes `init` writes:

| Route | Mode | Why |
|---|---|---|
| `/api/graphql` | `graphql` | GraphQL for apps, anonymous queries cached |
| `/api/menu` | `api` | the children of the root as JSON, for a navigation |
| `/var/**` | `proxy` | images and files from the backend |
| `/` | `static` | the front page, pre-rendered and renewed on publish |
| `/**` | `ssr` | every other page, rendered on request and cached |

See [rendering](rendering.md) for every mode.

## 5. Go to production

```bash
exp-edge check                     # validate edge.json
exp-edge build                     # pre-render the static routes into var/static
exp-edge serve --port 8080         # or: docker run, Helm, systemd (see deployment.md)
```

Then register the webhook on the CMS so publishing renews pages, with the secret in `EXP_EDGE_WEBHOOK_SECRET`:

```bash
./console exp:graphql:webhooks --add=edge --url=https://www.example.com/_edge/revalidate \
    --events=publish,update,move,hide,reveal,trash,delete,clear --siteaccess=site --apply
```

and add to the site in `edge.json`:

```json
"webhook": { "secretEnv": "EXP_EDGE_WEBHOOK_SECRET" }
```

Deployment options: [deployment](deployment.md). Monitoring: [operations](operations.md).
