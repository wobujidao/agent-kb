-- Raw archive of owner messages. NOT knowledge: never injected into prompts, never in hint search.
CREATE TABLE IF NOT EXISTS kb_inbox (
  id           bigserial PRIMARY KEY,
  project      text NOT NULL,
  received_at  timestamptz NOT NULL DEFAULT now(),
  channel      text NOT NULL,                 -- e.g. plugin:telegram:telegram
  chat_id      text,
  msg_id       text,
  author_id    text,
  text         text NOT NULL,
  kind         text NOT NULL DEFAULT 'text' CHECK (kind IN ('text','voice','file')),
  attachment   text,                          -- attachment_kind/name/mime/file_id summary
  transcript   text,                          -- voice transcript set by `kb hint --msg-id`
  processed_at timestamptz,
  note         text,                          -- 'redacted', 'entry #N', 'proposed #N', 'no lasting content'
  fts          tsvector GENERATED ALWAYS AS (to_tsvector('simple', text || ' ' || coalesce(transcript, ''))) STORED
);
CREATE UNIQUE INDEX IF NOT EXISTS kb_inbox_dedupe ON kb_inbox (project, channel, chat_id, msg_id);
CREATE INDEX IF NOT EXISTS kb_inbox_unprocessed ON kb_inbox (project, received_at) WHERE processed_at IS NULL;
CREATE INDEX IF NOT EXISTS kb_inbox_fts  ON kb_inbox USING gin (fts);
CREATE INDEX IF NOT EXISTS kb_inbox_trgm ON kb_inbox USING gin ((text || ' ' || coalesce(transcript, '')) gin_trgm_ops);
