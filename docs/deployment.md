# Deployment

Nothing in this repository deploys anything by itself: each option below is run by you, on infrastructure you choose.

## Docker

```bash
docker run -d --name edge -p 8080:8080 \
  -v "$PWD/edge.json:/config/edge.json:ro" -v "$PWD/sites:/config/sites:ro" -v edge-data:/data \
  -e EXP_EDGE_WEBHOOK_SECRET=... -e EXP_EDGE_REDIS_URL=redis://valkey:6379 \
  ghcr.io/se7enxweb/exponential-edge:0.1.0
```

The image (amd64 and arm64) runs `exp-edge serve` as an unprivileged user, reads `/config/edge.json`
(`EXP_EDGE_CONFIG`), keeps static pages in `/data` and has a health check on `/_edge/health/live`. Paths inside
`edge.json` should be absolute (`/config/sites/main/templates`, `"dataDirectory": "/data"`).

## Docker Compose

`compose.yaml` runs the Edge, Valkey and an Exponential 6 reference backend
(`ghcr.io/se7enxweb/exponential:edge-velocity`, SQLite, data on volumes):

```bash
docker compose up -d
docker compose exec exponential php bin/php/console exp:graphql:enable --siteaccess=site --apply
```

The Edge is on http://localhost:8080, the backend on http://localhost:8081.

## Kubernetes

`deploy/kubernetes` is a kustomize directory: a namespace, Valkey, the Edge (two replicas, rolling updates with no
unavailable pod, a disruption budget, Prometheus annotations) and its `edge.json` as a ConfigMap.

```bash
kubectl create namespace exponential-edge
kubectl -n exponential-edge create secret generic exponential-edge \
  --from-literal=webhook-secret=... --from-literal=admin-token=...
# edit deploy/kubernetes/edge.json: hosts and backend nodes
kubectl apply -k deploy/kubernetes
```

The pods reload `edge.json` when the ConfigMap changes (`EXP_EDGE_WATCH_CONFIG=1`), so configuration changes need no
rollout. Static pages live in an `emptyDir` per pod and are made on first request or by the webhook; to pre-render
them, run `exp-edge build` in an init container or mount a volume a build job filled. Each pod receives the webhook
only if the CMS calls each pod; with Valkey shared, purging on one pod reaches the others' cache within two seconds,
but static pages are per pod: register the webhook once per pod (a headless Service gives each pod a name), or use
`ssr` routes with a long `ttl` instead of `static` ones in multi-pod setups.

## Helm

```bash
helm install edge deploy/helm/exponential-edge \
  --set existingSecret=exponential-edge \
  --set-json 'config.sites[0].backend.nodes=[{"url":"http://exponential.cms:8080","weight":1}]' \
  --set ingress.enabled=true --set ingress.hosts[0].host=www.example.com
```

`values.yaml` holds the whole `edge.json` under `config`, the bundled Valkey (`valkey.enabled`, or
`externalRedisURL`), the Service, an Ingress, resources and the disruption budget.

## systemd

```bash
install -m 0755 exp-edge /usr/local/bin/exp-edge
useradd --system --home-dir /var/lib/exponential-edge --create-home exponential-edge
install -d -m 0750 -g exponential-edge /etc/exponential-edge      # edge.json, sites/, env
install -m 0644 deploy/systemd/exponential-edge.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now exponential-edge
systemctl reload exponential-edge                                   # after editing edge.json
```

The unit runs with a read-only system (`ProtectSystem=strict`); set `"dataDirectory": "/var/lib/exponential-edge"`.
Secrets go into `/etc/exponential-edge/env` (`EXP_EDGE_WEBHOOK_SECRET=...`). Put a TLS proxy in front, or give the
Edge a certificate.

## exp-edge deploy

For projects (configuration, templates, public files) on servers that already run the Edge:

```bash
exp-edge deploy --target rsync --to edge@web1:/etc/exponential-edge --reload-url https://www.example.com/_edge/admin/reload --dry-run
```

See [the command](cli.md#deploy).

## Fixed price services

Exponential Edge is complete as open source: the Docker image, the chart and the unit above are the whole product,
with no license fee, no usage meter and no hosted-only feature.

For teams that would rather not run it, [7x](https://se7enx.com) runs Exponential Edge and the Exponential backends
behind it as a managed service at a **fixed price** agreed in advance. The model:

- **What you pay for** is the service: the sites, their backends, the Edge in front of them, updates, monitoring
  and support, for a fixed amount per period.
- **What you do not pay for** is usage: no charges per request, per gigabyte, per function invocation, per build
  minute or per image transformation, and no surprise when a page gets popular.
- **The same deployment** as self-hosting: the same image and the same `edge.json`, so a site can move to 7x or
  away from it without being rebuilt.

There are no published prices: ask [se7enx.com](https://se7enx.com) for a quote for your sites.
