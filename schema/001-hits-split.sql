-- Separate "injected by a hook" from "actually used" (kb show): a single counter is inflated by automated runs
-- (benchmarks, canaries) and says nothing about usefulness. Both new counters start from 0. The old column `hits`
-- is kept untouched (no longer written by the CLI) and dropped by 005 once the new CLI is live. On a fresh
-- database this migration changes no data rows.
ALTER TABLE kb_entry ADD COLUMN IF NOT EXISTS hits_injected integer NOT NULL DEFAULT 0;
ALTER TABLE kb_entry ADD COLUMN IF NOT EXISTS hits_used     integer NOT NULL DEFAULT 0;
ALTER TABLE kb_entry ADD COLUMN IF NOT EXISTS last_used_at  timestamptz;
UPDATE kb_entry SET last_hit_at = NULL WHERE last_hit_at IS NOT NULL;
INSERT INTO kb_event(entry_id, action, actor, note)
  VALUES (NULL, 'hits-reset', 'migration', 'hits_injected/hits_used start at 0; legacy hits column kept until 005');
