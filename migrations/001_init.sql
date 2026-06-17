CREATE TABLE IF NOT EXISTS iocs (
  type   TEXT NOT NULL,
  value  TEXT NOT NULL,
  source TEXT NOT NULL,
  score  INT  NOT NULL DEFAULT 0,
  added  TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (type, value)
);
CREATE INDEX IF NOT EXISTS iocs_added_idx ON iocs (added DESC);
