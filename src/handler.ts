import Fastify, { type FastifyInstance } from "fastify";
import fastifyStatic from "@fastify/static";
import { Counter, Histogram, Registry, collectDefaultMetrics } from "prom-client";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { Store, IOC } from "./store";

const here = dirname(fileURLToPath(import.meta.url));

export function buildServer(store: Store): FastifyInstance {
  const registry = new Registry();
  collectDefaultMetrics({ register: registry });

  const httpReqs = new Counter({
    name: "iocheck_http_requests_total",
    help: "HTTP requests by route and status",
    labelNames: ["route", "status"] as const,
    registers: [registry],
  });
  const httpDur = new Histogram({
    name: "iocheck_http_request_duration_seconds",
    help: "HTTP request duration",
    labelNames: ["route"] as const,
    buckets: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10],
    registers: [registry],
  });
  const cacheCounter = new Counter({
    name: "iocheck_cache_lookups_total",
    help: "Cache lookups by result",
    labelNames: ["result"] as const,
    registers: [registry],
  });

  const app = Fastify({ logger: false, disableRequestLogging: true });

  // LOG_REQUESTS: "all" (default) | "errors" (non-2xx only) | "off"
  // LOG_SAMPLE:   0..1 sampling rate for "all" mode (default 1). Set 0.01
  //               under load to avoid flooding stdout at 10k+ rps.
  const logMode = (process.env.LOG_REQUESTS ?? "all").toLowerCase();
  const logSample = Math.max(0, Math.min(1, parseFloat(process.env.LOG_SAMPLE ?? "1")));
  const HEALTH_ROUTES = new Set(["/healthz", "/readyz", "/metrics", "/cpu"]);

  app.addHook("onRequest", async (req) => {
    (req as unknown as { _start: number })._start = performance.now();
  });
  app.addHook("onResponse", async (req, reply) => {
    const route = (req.routeOptions?.url ?? req.url).split("?")[0] ?? "unknown";
    const start = (req as unknown as { _start: number })._start;
    const durMs = performance.now() - start;
    const status = reply.statusCode;

    if (route === "/lookup" || route === "/ioc") {
      const tag = route === "/lookup" ? "lookup" : "ioc";
      httpDur.labels(tag).observe(durMs / 1000);
      httpReqs.labels(tag, String(status)).inc();
    }

    if (logMode === "off") return;
    if (HEALTH_ROUTES.has(route)) return;
    const isError = status >= 400;
    if (logMode === "errors" && !isError) return;
    if (!isError && logSample < 1 && Math.random() > logSample) return;

    const body = req.body as { type?: string; value?: string } | undefined;
    process.stdout.write(JSON.stringify({
      ts: new Date().toISOString(),
      level: isError ? "warn" : "info",
      method: req.method,
      route,
      status,
      dur_ms: Math.round(durMs * 10) / 10,
      ip: req.ip,
      type: body?.type,
      value: body?.value,
    }) + "\n");
  });

  app.get("/healthz", async (_, reply) => reply.code(200).send("ok"));

  app.get("/cpu", async (_, reply) => {
    const t0 = process.hrtime.bigint();
    const u0 = process.cpuUsage();
    await new Promise((r) => setTimeout(r, 100));
    const u1 = process.cpuUsage(u0);
    const elapsedUs = Number(process.hrtime.bigint() - t0) / 1000;
    const cpuUs = u1.user + u1.system;
    const percent = (cpuUs / elapsedUs) * 100;
    return reply.code(200).send({ percent: Math.round(percent * 10) / 10 });
  });

  app.get("/readyz", async (_, reply) => {
    try {
      await store.pingPg();
    } catch {
      return reply.code(503).send("pg");
    }
    try {
      await store.pingRedis();
    } catch {
      return reply.code(503).send("redis");
    }
    return reply.code(200).send("ok");
  });

  app.get("/metrics", async (_, reply) => {
    reply.header("content-type", registry.contentType);
    return registry.metrics();
  });

  app.post<{ Body: { type?: string; value?: string } }>("/lookup", async (req, reply) => {
    const { type, value } = req.body ?? {};
    if (!type || !value) return reply.code(400).send("bad request");
    try {
      const { ioc, hit } = await store.lookup(type, value);
      cacheCounter.labels(hit ? "hit" : "miss").inc();
      if (ioc) return reply.code(200).send({ verdict: "malicious", ioc });
      return reply.code(200).send({ verdict: "unknown" });
    } catch {
      return reply.code(500).send("lookup");
    }
  });

  app.post<{ Body: Partial<IOC> }>("/ioc", async (req, reply) => {
    const b = req.body ?? {};
    if (!b.type || !b.value) return reply.code(400).send("bad request");
    const ioc: IOC = {
      type: b.type,
      value: b.value,
      source: b.source && b.source !== "" ? b.source : "manual",
      score: typeof b.score === "number" ? b.score : 0,
    };
    try {
      await store.insert(ioc);
      return reply.code(201).send(ioc);
    } catch {
      return reply.code(500).send("insert");
    }
  });

  app.register(fastifyStatic, {
    root: resolve(here, "web"),
    prefix: "/",
    index: "index.html",
    decorateReply: false,
  });

  return app;
}
