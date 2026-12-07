-- kb:after-deploy  (skipped by plain `kb migrate`; apply with `kb migrate --with-deferred` once the new bin/kb is live)
-- Follow-up of 001: drop the old shared counter after the new bin/kb (hits_injected / hits_used) is live.
ALTER TABLE kb_entry DROP COLUMN IF EXISTS hits;
