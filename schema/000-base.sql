-- Agent knowledge DB, base schema. Applied by `kb migrate` (every later change is a numbered migration file).
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE TABLE IF NOT EXISTS kb_entry (
  id            bigserial PRIMARY KEY,
  project       text NOT NULL,
  kind          text NOT NULL CHECK (kind IN ('rule','decision','lesson','fact','procedure','state','stand','pointer')),
  topic_key     text NOT NULL CHECK (topic_key ~ '^[a-z0-9][a-z0-9._-]*$'),
  area          text[] NOT NULL DEFAULT '{}',
  title         text NOT NULL CHECK (length(title) <= 160),
  body          text NOT NULL CHECK (length(body) <= 1500),
  why           text,
  keywords      text,                       -- extra search words: synonyms, other languages, the words people actually use
  source        text,
  author        text NOT NULL,
  priority      text NOT NULL DEFAULT 'normal' CHECK (priority IN ('core','normal','low')),
  status        text NOT NULL DEFAULT 'active' CHECK (status IN ('proposed','active','superseded','archived','expired')),
  superseded_by bigint REFERENCES kb_entry(id),
  valid_from    timestamptz NOT NULL DEFAULT now(),
  valid_to      timestamptz,
  review_by     date,
  last_verified timestamptz,
  hits          integer NOT NULL DEFAULT 0,
  last_hit_at   timestamptz,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  fts           tsvector GENERATED ALWAYS AS (
                  setweight(to_tsvector('simple', title), 'A') ||
                  setweight(to_tsvector('simple', replace(topic_key,'.',' ') || ' ' || coalesce(keywords,'')), 'B') ||
                  setweight(to_tsvector('simple', body || ' ' || coalesce(why,'')), 'C')) STORED
);
CREATE UNIQUE INDEX IF NOT EXISTS kb_one_active ON kb_entry (project, topic_key) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS kb_fts   ON kb_entry USING gin (fts);
CREATE INDEX IF NOT EXISTS kb_area  ON kb_entry USING gin (area);
CREATE INDEX IF NOT EXISTS kb_title_trgm ON kb_entry USING gin (title gin_trgm_ops);

CREATE TABLE IF NOT EXISTS kb_event (
  id       bigserial PRIMARY KEY,
  entry_id bigint REFERENCES kb_entry(id),
  action   text NOT NULL,
  actor    text NOT NULL,
  note     text,
  at       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS kb_event_entry ON kb_event (entry_id);

-- Controlled area vocabulary per project (free-form tags grow a long tail of one-off labels)
-- (named kb_areas: "kb_area" is already the GIN index on kb_entry.area)
CREATE TABLE IF NOT EXISTS kb_areas (project text NOT NULL, name text NOT NULL, description text NOT NULL, PRIMARY KEY (project,name));

-- Semantic search: needs the pgvector image (pgvector/pgvector:pg18), not plain postgres.
CREATE EXTENSION IF NOT EXISTS vector;
ALTER TABLE kb_entry ADD COLUMN IF NOT EXISTS embedding vector(1024);  -- intfloat/multilingual-e5-large via kb-embed (1024 dims)
CREATE INDEX IF NOT EXISTS kb_embedding_hnsw ON kb_entry USING hnsw (embedding vector_cosine_ops);
