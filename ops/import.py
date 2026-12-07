#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]>=3.2"]
# ///
"""Import migration JSONL (produced by agents following docs/migration-prompt.md) into kb.
Usage: import.py <project> out-*.jsonl     (writes import-report.txt next to the first input file)

Connects as the ADMIN role (an import is a bulk write; kb_app could do it too). Connection: KB_DSN, or the same
KB_DB_* / KB_ADMIN_PGPASS variables as the CLI. Validates fields, truncates nothing silently (rejects instead),
resolves topic_key collisions by suffixing -2, -3 and reporting them for manual review. Drops are written to a
report, not imported. Entries get author KB_IMPORT_AUTHOR (default "agent") unless the line says author=owner.
Run `kb embed-missing` afterwards.
"""
import json, os, re, sys
from pathlib import Path
import psycopg

KINDS = {"rule", "decision", "lesson", "fact", "procedure", "state", "stand", "pointer"}
REVIEW = {"state": 14, "lesson": 90, "fact": 90, "procedure": 180, "decision": 365, "pointer": 180}
SECRET_RX = re.compile(r"(ghp_|github_pat_|sk-[A-Za-z0-9]{20}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY|"
                       r"password\s*[:=]\s*\S{6,}|token\s*[:=]\s*[A-Za-z0-9_\-]{20,})", re.I)


def main():
    project, files = sys.argv[1], sys.argv[2:]
    conf = Path(os.environ.get("KB_CONFIG_DIR") or Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "kb")
    dsn = os.environ.get("KB_DSN")
    if not dsn:
        pw = Path(os.environ.get("KB_ADMIN_PGPASS") or conf / "pgpass").read_text().strip()
        dsn = (f"host={os.environ.get('KB_DB_HOST', '127.0.0.1')} port={os.environ.get('KB_DB_PORT', '5439')} "
               f"dbname={os.environ.get('KB_DB_NAME', 'kb')} user={os.environ.get('KB_DB_ADMIN_USER', 'kb')} password={pw}")
    default_author = os.environ.get("KB_IMPORT_AUTHOR", "agent")
    rej, drops, coll, n = [], [], [], 0
    with psycopg.connect(dsn) as c, c.cursor() as cur:
        for f in files:
            for ln, line in enumerate(Path(f).read_text().splitlines(), 1):
                if not line.strip():
                    continue
                try:
                    e = json.loads(line)
                except Exception as ex:
                    rej.append(f"{f}:{ln} bad json: {ex}"); continue
                if "drop" in e:
                    drops.append(f"{e.get('file')}: {e['drop']} — {e.get('reason')}"); continue
                err = []
                if e.get("kind") not in KINDS: err.append(f"kind={e.get('kind')}")
                key = (e.get("topic_key") or "").strip().lower()
                if not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", key): err.append(f"key={key!r}")
                title, body = (e.get("title") or "").strip(), (e.get("body") or "").strip()
                if not title or len(title) > 160: err.append(f"title len {len(title)}")
                if not body or len(body) > 1500: err.append(f"body len {len(body)}")
                blob = " ".join(str(e.get(k, "")) for k in ("title", "body", "why", "keywords"))
                if SECRET_RX.search(blob): err.append("possible secret")
                if err:
                    rej.append(f"{f}:{ln} {e.get('file')} {key}: {', '.join(err)}"); continue
                author = "owner" if e.get("author") == "owner" else default_author
                source = e.get("source") or f"memory:{e.get('file')}"
                prio = e.get("priority") if e.get("priority") in ("core", "normal", "low") else "normal"
                k2, i = key, 1
                while True:
                    cur.execute("SELECT 1 FROM kb_entry WHERE project=%s AND topic_key=%s AND status='active'", (project, k2))
                    if not cur.fetchone(): break
                    i += 1; k2 = f"{key}-{i}"
                if k2 != key: coll.append(f"{key} -> {k2} ({e.get('file')}: {title})")
                days = REVIEW.get(e["kind"])
                cur.execute("""INSERT INTO kb_entry(project,kind,topic_key,area,title,body,why,keywords,source,author,priority,review_by)
                    VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s, CASE WHEN %s::int IS NULL THEN NULL ELSE current_date + %s::int END)
                    RETURNING id""",
                    (project, e["kind"], k2, [a.strip().lower() for a in (e.get("area") or []) if a.strip()][:8],
                     title, body, (e.get("why") or None), (e.get("keywords") or None), source, author, prio, days, days))
                eid = cur.fetchone()[0]
                cur.execute("INSERT INTO kb_event(entry_id,action,actor,note) VALUES (%s,'add','import',%s)", (eid, source))
                n += 1
    rep = Path(files[0]).parent / "import-report.txt"
    rep.write_text(f"imported {n}\n\nREJECTED ({len(rej)}):\n" + "\n".join(rej) +
                   f"\n\nKEY COLLISIONS ({len(coll)}):\n" + "\n".join(coll) +
                   f"\n\nDROPPED BY AGENTS ({len(drops)}):\n" + "\n".join(drops) + "\n")
    print(f"imported {n}, rejected {len(rej)}, collisions {len(coll)}, drops {len(drops)} -> {rep}")


if __name__ == "__main__":
    main()
