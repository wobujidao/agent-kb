-- Re-applied by every `kb migrate` (idempotent). kb_app: SELECT/INSERT/UPDATE only; no DELETE, no TRUNCATE, no DDL.
DO $$ BEGIN EXECUTE format('GRANT CONNECT ON DATABASE %I TO kb_app', current_database()); END $$;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO kb_app;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO kb_app;
REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER ON ALL TABLES IN SCHEMA public FROM kb_app;
REVOKE INSERT, UPDATE ON kb_migration FROM kb_app;
REVOKE INSERT, UPDATE ON kb_areas FROM kb_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO kb_app;
-- review fixes: kb_app cannot rewrite history or ownership
REVOKE UPDATE ON kb_event FROM kb_app;
REVOKE UPDATE ON kb_inbox FROM kb_app;
GRANT UPDATE (transcript, processed_at, note) ON kb_inbox TO kb_app;
DO $$ DECLARE cols text; BEGIN
  SELECT string_agg(quote_ident(column_name), ', ') INTO cols FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'kb_entry'
     AND column_name NOT IN ('id', 'project', 'author', 'created_at', 'fts');
  REVOKE UPDATE ON kb_entry FROM kb_app;
  EXECUTE format('GRANT UPDATE (%s) ON kb_entry TO kb_app', cols);
END $$;
-- phase 2 (007): documents. Versions and events are insert-only; a chunk may only get its vector (re)written;
-- identity columns of a doc (id, project, slug, author, created_at, fts) never change.
DO $$ BEGIN
  IF to_regclass('public.kb_doc') IS NOT NULL THEN
    REVOKE UPDATE ON kb_doc_version FROM kb_app;
    REVOKE UPDATE ON kb_doc_event FROM kb_app;
    REVOKE UPDATE ON kb_doc FROM kb_app;
    GRANT UPDATE (title, kind, area, body, version, source, updated_by, status, updated_at, body_updated_at) ON kb_doc TO kb_app;
    REVOKE UPDATE ON kb_doc_chunk FROM kb_app;
    GRANT UPDATE (embedding) ON kb_doc_chunk TO kb_app;
  END IF;
END $$;
