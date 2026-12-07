SET lock_timeout = '3s';   -- a blocked migrate fails cleanly (rolled back, re-runnable) instead of queueing behind readers
-- Documents. Research reports, agent reports, journals, incident write-ups, handoffs.
-- README / code docs / CLAUDE.md stay as files in git (they change in the same commits as the code).
--   kb_doc          current text of a document (one row per project+slug)
--   kb_doc_version  append-only full PREVIOUS texts (a row is written when a new body/title replaces the old one)
--   kb_doc_chunk    ~1500-char chunks of every version with the vector and tsvector; search looks at the current version only
--   kb_doc_event    insert-only audit log (add / update / archive), like kb_event
-- Entries reference documents through kb_entry.doc_ids (an id array: no link table needed for a pointer list that
-- is read together with the entry; docs are never deleted, so the ids cannot dangle).
-- kb_app privileges: schema/grants.sql (no DELETE anywhere, versions and events insert-only).
CREATE TABLE IF NOT EXISTS kb_doc (
  id         bigserial PRIMARY KEY,
  -- project/slug charsets keep export/docs/<project>--<slug>.md collision-free: a slug has no '--', a project neither
  project    text NOT NULL CHECK (project !~ '(--|-$)'),
  slug       text NOT NULL CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$' AND slug !~ '^[0-9]+$'),
  title      text NOT NULL CHECK (length(title) <= 200),
  kind       text NOT NULL CHECK (kind IN ('report','research','journal','incident','handoff','note')),
  area       text[] NOT NULL DEFAULT '{}',
  body       text NOT NULL CHECK (length(body) <= 1000000),
  version    integer NOT NULL DEFAULT 1,
  source     text,
  author     text NOT NULL,             -- who created it
  updated_by text NOT NULL,             -- who wrote the current version
  body_updated_at timestamptz NOT NULL DEFAULT now(),   -- when the current version became current (updated_at also moves on metadata edits)
  status     text NOT NULL DEFAULT 'active' CHECK (status IN ('active','archived')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  -- title + slug only: a tsvector is limited to 1 MB, the body is searched through its chunks
  fts        tsvector GENERATED ALWAYS AS (
               setweight(to_tsvector('simple', title), 'A') ||
               setweight(to_tsvector('simple', replace(replace(slug,'.',' '),'-',' ')), 'B')) STORED,
  UNIQUE (project, slug)
);
CREATE INDEX IF NOT EXISTS kb_doc_fts        ON kb_doc USING gin (fts);
CREATE INDEX IF NOT EXISTS kb_doc_area       ON kb_doc USING gin (area);
CREATE INDEX IF NOT EXISTS kb_doc_title_trgm ON kb_doc USING gin (title gin_trgm_ops);

CREATE TABLE IF NOT EXISTS kb_doc_version (
  doc_id      bigint  NOT NULL REFERENCES kb_doc(id),
  version     integer NOT NULL,
  title       text    NOT NULL,
  body        text    NOT NULL,
  written_by  text    NOT NULL,         -- who wrote THIS (old) version
  written_at  timestamptz NOT NULL,     -- when it became current
  replaced_by text    NOT NULL,
  replaced_at timestamptz NOT NULL DEFAULT now(),
  note        text,                     -- why it was replaced
  PRIMARY KEY (doc_id, version)
);

CREATE TABLE IF NOT EXISTS kb_doc_chunk (
  id        bigserial PRIMARY KEY,
  doc_id    bigint  NOT NULL REFERENCES kb_doc(id),
  version   integer NOT NULL,
  ordinal   integer NOT NULL,
  text      text    NOT NULL,
  embedding vector(1024),               -- NULL = not embedded yet (`kb embed-missing`); nulled for replaced versions
  fts       tsvector GENERATED ALWAYS AS (to_tsvector('simple', text)) STORED,
  UNIQUE (doc_id, version, ordinal)
);
CREATE INDEX IF NOT EXISTS kb_doc_chunk_fts  ON kb_doc_chunk USING gin (fts);
CREATE INDEX IF NOT EXISTS kb_doc_chunk_hnsw ON kb_doc_chunk USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS kb_doc_chunk_todo ON kb_doc_chunk (doc_id) WHERE embedding IS NULL;

CREATE TABLE IF NOT EXISTS kb_doc_event (
  id     bigserial PRIMARY KEY,
  doc_id bigint REFERENCES kb_doc(id),
  action text NOT NULL,
  actor  text NOT NULL,
  note   text,
  at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS kb_doc_event_doc ON kb_doc_event (doc_id);

-- entry -> docs. Existing rows get '{}'. kb_app's column-wise UPDATE grant on kb_entry picks the column up in grants.sql.
ALTER TABLE kb_entry ADD COLUMN IF NOT EXISTS doc_ids bigint[] NOT NULL DEFAULT '{}';
CREATE INDEX IF NOT EXISTS kb_entry_doc_ids ON kb_entry USING gin (doc_ids);
