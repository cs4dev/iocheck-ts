import { Pool } from "pg";
import { Redis } from "ioredis";

export type IOC = {
  type: string;
  value: string;
  source: string;
  score: number;
};

export class Store {
  constructor(public pg: Pool, public rdb: Redis) {}

  static async connect(pgUrl: string, redisUrl: string): Promise<Store> {
    const pg = new Pool({ connectionString: pgUrl, max: 10 });
    await pg.query("SELECT 1");
    const rdb = new Redis(redisUrl, { lazyConnect: true, maxRetriesPerRequest: 2 });
    await rdb.connect();
    await rdb.ping();
    return new Store(pg, rdb);
  }

  async close(): Promise<void> {
    await this.pg.end();
    this.rdb.disconnect();
  }

  async lookup(type: string, value: string): Promise<{ ioc: IOC | null; hit: boolean }> {
    const key = `ioc:${type}:${value}`;
    try {
      const cached = await this.rdb.get(key);
      if (cached !== null) {
        // Empty-string sentinel = "known unknown" (negative cache).
        if (cached === "") return { ioc: null, hit: true };
        return { ioc: parseCache(cached, type, value), hit: true };
      }
    } catch {
      // fall through to DB
    }

    const r = await this.pg.query<{ source: string; score: number }>(
      "SELECT source, score FROM iocs WHERE type=$1 AND value=$2",
      [type, value],
    );
    if (r.rowCount === 0) {
      // Negative cache w/ shorter TTL so newly-added IOCs go live fast.
      // Without this, an attacker can DoS Postgres by spraying random unknowns.
      this.rdb.set(key, "", "EX", 60).catch(() => {});
      return { ioc: null, hit: false };
    }
    const row = r.rows[0]!;
    const ioc: IOC = { type, value, source: row.source, score: row.score };
    this.rdb.set(key, `${ioc.source}|${ioc.score}`, "EX", 300).catch(() => {});
    return { ioc, hit: false };
  }

  async insert(ioc: IOC): Promise<void> {
    await this.pg.query(
      `INSERT INTO iocs (type, value, source, score)
       VALUES ($1, $2, $3, $4)
       ON CONFLICT (type, value) DO UPDATE SET source=EXCLUDED.source, score=EXCLUDED.score`,
      [ioc.type, ioc.value, ioc.source, ioc.score],
    );
    this.rdb.del(`ioc:${ioc.type}:${ioc.value}`).catch(() => {});
  }

  async pingPg(): Promise<void> {
    await this.pg.query("SELECT 1");
  }

  async pingRedis(): Promise<void> {
    await this.rdb.ping();
  }
}

function parseCache(v: string, type: string, value: string): IOC {
  const i = v.indexOf("|");
  if (i < 0) return { type, value, source: v, score: 0 };
  const score = parseInt(v.slice(i + 1), 10);
  return { type, value, source: v.slice(0, i), score: Number.isFinite(score) ? score : 0 };
}
