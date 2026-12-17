# Backends and clusters

A site's backend is one Exponential installation or several nodes of one cluster (the same database and cluster file
storage, as the kernel's cluster mode sets them up). Any node may answer any request; the Edge needs no session
affinity and sets none.

```json
"backend": {
  "nodes": [
    { "url": "http://cms1.internal:8080", "weight": 3 },
    { "url": "http://cms2.internal:8080", "weight": 1 },
    { "url": "http://cms3.internal:8080", "weight": 0 }
  ],
  "strategy": "weighted",
  "timeoutSeconds": 10,
  "maxAttempts": 3,
  "healthCheck": { "path": "/api/content/v1/health/ready", "intervalSeconds": 10, "timeoutSeconds": 2, "unhealthyThreshold": 2, "healthyThreshold": 2 }
}
```

## Routing

Each backend request gets an order of nodes to try:

| Strategy | First node |
|---|---|
| `weighted` | random, in proportion to `weight` (then the rest, again by weight) |
| `leastLatency` | the healthy node with the lowest smoothed latency (a node not measured yet is tried first) |
| `roundRobin` | the next healthy node in turn |

Nodes with weight 0 get no traffic (drain a node by setting its weight to 0 and reloading). Unhealthy nodes come last,
so a cluster that is all down is still asked and noticed as soon as it is back.

## Failover

An attempt that gets no connection, times out (`timeoutSeconds`), or answers 5xx or 429 moves on to the next node, up
to `maxAttempts`. A 4xx answer (a page that does not exist) is final and does not count against the node. GraphQL
mutations are sent to one node only, so a timeout never applies a change twice. When every attempt fails, cached
pages within `staleIfError` are served; otherwise the `error` template answers 503 with `Retry-After`.

## Health

- **Active**: every `intervalSeconds` each node's `healthCheck.path` is asked. The kernel's readiness probe
  `/api/content/v1/health/ready` (feature set `health`) checks the database, var, cache and storage; on installations
  without it use `/api/content/v1/version`. `unhealthyThreshold` failures in a row take a node out,
  `healthyThreshold` successes bring it back.
- **Passive**: real requests count too: `unhealthyThreshold` failed attempts in a row take a node out, and a
  successful request brings it back at once.

`GET /_edge/health/ready` lists every node with its state and latency, and answers 503 when a site has no healthy
node. The metrics `edge_backend_node_healthy`, `edge_backend_node_latency_ms` and `edge_backend_requests_total`
(`outcome` = `ok`, `final`, `failover`) show the same in Prometheus.

## Reloads

Adding, removing or reweighting nodes is a configuration reload (no restart). Nodes that stay keep their health and
latency.
