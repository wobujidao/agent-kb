-- No review cliff. Active entries (not state/stand: those have deliberate short deadlines) whose review_by falls
-- on a date shared by more than 5 entries are spread deterministically (by id) over the window
-- [today + 30 d, today + 180 d]. One kb_event per changed entry. Nothing changes status; this only moves review
-- dates. A no-op on a fresh database; useful when entries were bulk-imported before the schema was migrated.
WITH grp AS (
  SELECT review_by FROM kb_entry
   WHERE status = 'active' AND review_by IS NOT NULL AND kind NOT IN ('state','stand')
   GROUP BY review_by HAVING count(*) > 5),
cand AS (
  SELECT e.id, e.review_by AS old_date,
         row_number() OVER (ORDER BY e.id) AS rn, count(*) OVER () AS tot
    FROM kb_entry e JOIN grp USING (review_by)
   WHERE e.status = 'active' AND e.kind NOT IN ('state','stand')),
upd AS (
  UPDATE kb_entry e
     SET review_by = current_date + 30 + (((c.rn - 1) * 150) / GREATEST(c.tot - 1, 1))::int
    FROM cand c WHERE e.id = c.id
  RETURNING e.id, c.old_date, e.review_by AS new_date)
INSERT INTO kb_event(entry_id, action, actor, note)
  SELECT id, 'review-restagger', 'migration', 'review_by ' || old_date || ' -> ' || new_date FROM upd;
