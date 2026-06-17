import { Store } from "../../src/store";
import { buildServer } from "../../src/handler";

const ADDR = process.env.ADDR ?? "0.0.0.0:8080";
const PG_URL = mustEnv("POSTGRES_URL");
const REDIS_URL = mustEnv("REDIS_URL");

function mustEnv(k: string): string {
  const v = process.env[k];
  if (!v) {
    console.error(`missing env: ${k}`);
    process.exit(1);
  }
  return v;
}

// Retry connect with exponential backoff so a slow Postgres/Redis
// startup doesn't crashloop the API pod.
async function connectStore(): Promise<Store> {
  const deadline = Date.now() + 2 * 60_000;
  let delay = 1_000;
  for (;;) {
    try {
      return await Store.connect(PG_URL, REDIS_URL);
    } catch (err) {
      if (Date.now() > deadline) throw err;
      console.log(`store not ready (${(err as Error).message}), retrying in ${delay}ms`);
      await new Promise((r) => setTimeout(r, delay));
      if (delay < 30_000) delay *= 2;
    }
  }
}

const store = await connectStore();
const app = buildServer(store);

const [host, portStr] = parseAddr(ADDR);
await app.listen({ host, port: portStr });
console.log(`listening on ${ADDR}`);

const shutdown = async (signal: string) => {
  console.log(`${signal} received, draining`);
  try {
    await app.close();
    await store.close();
  } finally {
    process.exit(0);
  }
};
process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("SIGINT", () => shutdown("SIGINT"));

function parseAddr(addr: string): [string, number] {
  // Accept ":8080" or "0.0.0.0:8080".
  const idx = addr.lastIndexOf(":");
  const host = idx <= 0 ? "0.0.0.0" : addr.slice(0, idx);
  const port = parseInt(addr.slice(idx + 1), 10);
  return [host, port];
}
