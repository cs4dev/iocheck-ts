# iocheck (TypeScript)

Threat-intel IOC lookup API on local k8s. Demo for HA / fault-tolerance / cost-aware scaling.

TypeScript/Node port of the Go reference implementation. Same API, same manifests, same scaling story — only the runtime changes.

## What it does
- `POST /lookup {type,value}` → `{verdict, ioc?}` (cache-first, then DB)
- `POST /ioc` → upsert IOC (admin)
- `GET /healthz`, `/readyz`, `/metrics`

`type` ∈ `ip | domain | sha256`. Read-heavy by design — Redis cache fronts Postgres.

## Stack
Node.js 22 (Fastify, `pg`, `ioredis`, `prom-client`) · Postgres 16 · Redis 7 · kind · plain k8s manifests.

## Run
One command from a clean machine (requires Docker, kind, kubectl, helm):
```
make up
```
This: creates the kind cluster → builds + loads the image → applies manifests → installs metrics-server, Prometheus, KEDA, Grafana → swaps CPU HPA for RPS-based ScaledObject → seeds 21 sample IOCs.

`make up` also starts port-forwards: API `:8081`, ingress `:8082`, Prometheus `:9090`, Grafana `:3000` (admin/admin, open the `iocheck` dashboard).

Then:
```
make port-forward          # in another terminal: UI + API at http://localhost:8081
```

Tear down: `make down`.

## Local dev (no k8s)
```
npm install
POSTGRES_URL=postgres://ioc:ioc@localhost:5432/ioc?sslmode=disable \
REDIS_URL=redis://localhost:6379/0 \
npm run dev
```

## HA / scaling story
| Concern         | Mechanism                                                |
| --------------- | -------------------------------------------------------- |
| Pod failure     | 3 replicas, RollingUpdate `maxUnavailable: 0`            |
| Voluntary drain | PodDisruptionBudget `minAvailable: 2`                    |
| Self-heal       | liveness + readiness + startup probes                    |
| Node spread     | topologySpreadConstraints across hostnames               |
| Load spikes     | KEDA ScaledObject on RPS, 2-8 replicas (Prometheus-driven) |
| Cost guardrail  | requests + limits on every container                     |
| Hot path        | Redis cache 5m TTL, invalidated on upsert                |
| Observability   | `/metrics` + Prometheus scrape annotations               |

## Drill
```
make chaos     # kills an API pod every 10s while sending traffic
```
Expected: 0 failed requests (PDB keeps ≥2 pods, readiness gates new traffic).

## Layout
```
iocheck-ts/
├── cmd/api/main.ts       # entrypoint
├── src/
│   ├── handler.ts        # Fastify routes + metrics
│   ├── store.ts          # pg + redis, lookup-with-cache
│   └── web/index.html    # served at /
├── migrations/001_init.sql
├── deploy/               # same manifests as the Go version
├── scripts/chaos.sh
├── Dockerfile            # node:22-alpine, runs as user `node`
└── Makefile
```

## Notes vs the Go version
- Runtime uses `tsx` to execute TS directly — no `tsc` build step. Trades ~80ms of cold-start parsing for extensionless imports and a flat layout. If cold-start ever matters for autoscaling-demo realism, switch to `tsc` + `node dist/...` and add `.js` extensions.
- Node base image is `node:22-alpine`, not distroless. Alpine ships a real `node` binary plus the `node` non-root user; distroless-node would also work but loses `tsx`.
- All scaling/HA mechanics (KEDA ScaledObject, PDB, probes, ingress, prometheus values) are byte-identical to the Go repo — they live above the runtime.
