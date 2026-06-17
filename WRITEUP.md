# iocheck — Writeup

## Architecture

```
client ──L7──> nginx-ingress ──> iocheck-api (Fastify, 2–10 pods)
                                      │
                          ┌───────────┴───────────┐
                       Redis 7                 Postgres 16
                    (read-through cache)     (system of record)
```

Single stateless Node/Fastify service. Every `/lookup` is cache-first: hit Redis,
fall back to Postgres on miss, write the result back with a TTL. `/ioc` upserts to
Postgres and deletes the cache key so the next read repopulates. Prometheus scrapes
`/metrics`; KEDA reads request-rate from Prometheus to drive autoscaling.

### Storage choice — Postgres

The access pattern is point lookup and upsert by `(type, value)`. That's a primary-key
hit on a relational table:

```sql
PRIMARY KEY (type, value)   -- lookup and ON CONFLICT upsert both ride this index
```

Postgres gives me exact-match indexing, `ON CONFLICT DO UPDATE` for idempotent admin
writes, and `source`/`score`/`added` columns for free. A KV store would also serve the
read, but loses the upsert semantics and the `added DESC` index I'd want the moment
"recently added IOCs" becomes a feature. The dataset is small and read-heavy — Postgres
is not the bottleneck once the cache is warm, so there's no reason to reach for anything
more exotic.

### Cache choice — Redis, read-through, 5-minute TTL

- **Positive cache** (`source|score`) at **300s TTL** — IOC verdicts are slow-moving;
  5 minutes of staleness is acceptable and keeps Postgres idle on the hot path.
- **Negative cache** (empty-string sentinel) at **60s TTL** — without it, a flood of
  random unknown values (an alert storm of never-before-seen IPs) becomes a flood of
  Postgres point-misses. Caching the "unknown" verdict turns that into a Redis-only
  path. Shorter TTL so a newly-upserted IOC goes live within a minute.
- **Invalidation** — `/ioc` deletes the key. Next read repopulates from Postgres.

Cache failure is non-fatal: a Redis error on `lookup` falls through to Postgres
(`try/catch` around the `GET`), so a cache outage degrades latency, not correctness.

## The four challenges

### 1. Why CPU-based HPA is wrong here — measured

`scripts/hpa-proof.sh` freezes replicas, steps load through 10→200 rps, and samples
per-pod CPU, memory, and RPS from Prometheus at each level. The result:

- **CPU per pod stays far below the 70% threshold.** This is an I/O-bound service — each
  request is a Redis round-trip, not computation. The event loop spends its time waiting,
  not burning CPU. p99 can blow past 200ms (the SOC's actual complaint) while CPU sits at
  10–20% of request, so a CPU HPA at 70% **never triggers**. That's exactly the team's
  reported symptom.
- **Memory is flat across load** — it tracks cache working-set, not demand. A memory HPA
  would scale on cache fill, not traffic.
- **RPS scales linearly with offered load** — it's the only signal that actually moves
  with the thing we care about (queued work / latency risk).

Conclusion: scale on **requests-per-second per pod**, the signal that correlates with the
SLO. Run the script to regenerate the table on any machine.

### 2. Make pods share load

A raw k8s `Service` (L4) load-balances *connections*, not *requests*. Under keep-alive —
which every HTTP client and the ingress use — a client pins one TCP connection to one pod
and sends every request down it. New pods come up and receive nothing; the autoscaler
scales but latency doesn't improve. `scripts/compare-hpa.sh` demonstrates this directly.

Fix: route through the **nginx ingress (L7)**, which load-balances per *request* across
the endpoint set, plus `topologySpreadConstraints` to spread pods across nodes. Now
adding a pod actually drains load off the others.

### 3. Autoscaler that scales up *and* down

KEDA `ScaledObject` (`deploy/scaledobject.yaml`), Prometheus trigger:

```
query:     sum(rate(iocheck_http_requests_total{namespace="iocheck"}[30s]))
threshold: 15        # rps per pod
min: 2   max: 10
```

- **min 2** — satisfies the PDB (`minAvailable: 2`) and is the idle resting state.
- **max 10** — covers a ~10× alert-storm spike at 15 rps/pod headroom before saturation,
  bounded so a runaway query can't exhaust the (demo) cluster.
- **scaleUp**: `max(+100%, +4 pods)` every 10s, zero stabilization window — doubles the
  fleet fast on a spike.
- **scaleDown**: halve every 15s after 30s of low load — returns to 2 promptly for cost.
  In prod I'd widen the stabilization window to 120s+ to avoid thrashing on choppy load;
  the aggressive value here is for a legible demo.

The `[30s]` rate window (vs the usual `[1m]`) reacts to spikes faster at the cost of
slightly noisier scaling — a deliberate trade for the demo's responsiveness.

### 4. Reproducible proof

- `make up` — cluster → image → manifests → metrics-server/Prometheus/KEDA/Grafana →
  swap CPU HPA for the RPS ScaledObject → seed 21 IOCs, from a clean machine.
- `scripts/k6/lookup.js` / `make load` — drives load; watch replicas climb in Grafana
  or `kubectl get hpa -w`, then stop and watch it return to 2.
- `scripts/hpa-proof.sh` — the CPU-vs-RPS evidence table for challenge 1.
- `make chaos` — kills an API pod every 10s under load; PDB + readiness keep failed
  requests at 0.

## What happens when the autoscaler's data source is unavailable

KEDA reads RPS from Prometheus. **If Prometheus is down, KEDA gets no metric and stops
adjusting the replica count — it holds the last value.** It does *not* scale to zero or to
min; the underlying HPA reports `ScalingActive=False` and freezes. Consequences:

- The service keeps serving — the data path (ingress → pods → Redis → Postgres) has no
  dependency on Prometheus. Only *elasticity* is lost.
- A spike during a Prometheus outage will **not** trigger scale-up: latency degrades until
  the metric source returns. The `min: 2` floor is the safety net — the service never
  drops below 2 pods no matter what the metrics layer does.

Mitigations I'd add for prod: (a) run Prometheus HA (two replicas) so the scaler's input
isn't a single point of failure; (b) keep a **CPU HPA as a fallback** alongside KEDA —
useless as the *primary* signal here, but a crude "something is very wrong, add pods"
backstop is better than a frozen replica count; (c) alert on `ScalingActive=False`.

## One thing I'd do differently with another week

Replace the request-rate signal with a **latency- or saturation-based** one (p99 from the
histogram, or event-loop lag), exposed as a custom metric. RPS is a proxy: 15 rps/pod is
only the right threshold while the work-per-request is constant. The day someone adds a
slow enrichment call, the rps threshold is silently wrong, but scaling on *measured p99
against the 200ms SLO* stays correct by construction — it scales on the thing we actually
promise, not a stand-in for it.
