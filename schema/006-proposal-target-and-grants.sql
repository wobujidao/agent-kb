-- (a) a proposal can name the active entry it replaces, so `kb approve` performs the
-- supersede deterministically; (b) kb_app loses the power to rewrite history. The grant changes themselves live in
-- grants.sql (re-applied right after this file by `kb migrate`): kb_event insert-only, kb_inbox UPDATE only on
-- (transcript, processed_at, note), kb_entry UPDATE on every column except id, project, author, created_at.
ALTER TABLE kb_entry ADD COLUMN IF NOT EXISTS proposes_supersede bigint REFERENCES kb_entry(id);
CREATE INDEX IF NOT EXISTS kb_proposes_supersede ON kb_entry (proposes_supersede) WHERE proposes_supersede IS NOT NULL;
