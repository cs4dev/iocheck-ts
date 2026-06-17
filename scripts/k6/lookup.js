// k6 load test for iocheck /lookup.
// Run:
//   make loadtest                                     # 100k req via ingress, push metrics to Prometheus
//   k6 run scripts/k6/lookup.js                       # local-only, no metrics push
//   BASE=http://localhost:8082 VUS=200 ITERS=100000 \
//     k6 run scripts/k6/lookup.js
//
// Push to Prometheus (need --web.enable-remote-write-receiver enabled on Prom):
//   K6_PROMETHEUS_RW_SERVER_URL=http://localhost:9090/api/v1/write \
//   K6_PROMETHEUS_RW_TREND_STATS='p(50),p(95),p(99),min,max,avg' \
//   k6 run --out experimental-prometheus-rw \
//     --tag testid=$(date +%s) scripts/k6/lookup.js

import http from "k6/http";
import { check } from "k6";

const BASE = __ENV.BASE || "http://localhost:8082";
const VUS = parseInt(__ENV.VUS || "200", 10);
const ITERS = parseInt(__ENV.ITERS || "100000", 10);

export const options = {
  scenarios: {
    burst: {
      executor: "shared-iterations",
      vus: VUS,
      iterations: ITERS,
      maxDuration: "10m",
    },
  },
  thresholds: {
    http_req_failed: ["rate<0.01"],
    http_req_duration: ["p(99)<500"],
  },
};

const SAMPLE = [
  { type: "ip", value: "185.199.108.153" },
  { type: "ip", value: "45.227.255.206" },
  { type: "ip", value: "167.71.13.196" },
  { type: "ip", value: "5.181.156.252" },
  { type: "ip", value: "10.0.0.99" },
  { type: "domain", value: "c2-server-01.example" },
  { type: "domain", value: "fake-bank.example" },
  { type: "domain", value: "phish-login.example" },
  { type: "domain", value: "unknown.example" },
  { type: "sha256", value: "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef" },
  { type: "sha256", value: "5feceb66ffc86f38d952786c6d696c79c2dbc239dd4e91b46729d73a27fb57e9" },
];

const params = {
  headers: { "content-type": "application/json" },
  tags: { endpoint: "lookup" },
};

export default function () {
  const body = SAMPLE[Math.floor(Math.random() * SAMPLE.length)];
  const res = http.post(`${BASE}/lookup`, JSON.stringify(body), params);
  check(res, { "200": (r) => r.status === 200 });
}
