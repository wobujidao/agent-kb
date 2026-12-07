#!/usr/bin/env bash
# kb documents (kb doc ...) tests. They run in their OWN empty database "kb_doctest" inside the throw-away container
# that tests/run-tests.sh started (document and entry ids are asserted, so the database must be empty), apply the schema
# with `kb migrate`, and never touch anything else. Semantic checks use the kb-embed service (KB_EMBED_URL, read-only
# use); without it they are skipped and the no-vector path is tested instead.
# Usage: tests/doc.sh [path-to-kb]   (needs KB_TEST_CONTAINER / KB_TEST_PW / KB_DB_PORT from run-tests.sh)
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
KB="${1:-$HERE/bin/kb}"
[ -n "${KB_TEST_CONTAINER:-}" ] || { echo "run tests/run-tests.sh (it prepares the throw-away database)"; exit 2; }
NAME="$KB_TEST_CONTAINER"; PORT="$KB_DB_PORT"; PW="$KB_TEST_PW"; DB=kb_doctest
T="$(mktemp -d)"
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
cleanup() { docker exec "$NAME" psql -U kb -d postgres -qc "DROP DATABASE IF EXISTS $DB WITH (FORCE)" >/dev/null 2>&1; docker exec "$NAME" psql -U kb -d postgres -qc "DROP DATABASE IF EXISTS nodoc WITH (FORCE)" >/dev/null 2>&1; rm -rf "$T"; }
trap cleanup EXIT

docker exec "$NAME" psql -U kb -d postgres -qc "DROP DATABASE IF EXISTS $DB WITH (FORCE)" -c "CREATE DATABASE $DB" >/dev/null || { echo "cannot create the test database"; exit 1; }
ADMIN_DSN="host=127.0.0.1 port=$PORT dbname=$DB user=kb password=$PW connect_timeout=3"
export KB_HOME="$HERE" KB_PROJECT=demo KB_NO_HITS=1 KB_STATE_DIR="$T/state"
mkdir -p "$T/state"
adm() { KB_DSN="$ADMIN_DSN" "$KB" "$@"; }
kb()  { KB_DSN="host=127.0.0.1 port=$PORT dbname=$DB user=kb_app password=$(cat "$KB_APP_PGPASS") connect_timeout=3" "$KB" "$@"; }
sql() { docker exec "$NAME" psql -U kb -d "$DB" -qAtc "$1"; }
asapp() { docker exec -e PGPASSWORD="$(cat "$KB_APP_PGPASS")" "$NAME" psql -h 127.0.0.1 -U kb_app -d "$DB" -qAtc "$1" 2>&1; }

EMBED=1; curl -s -m3 "${KB_EMBED_HEALTH_URL:-http://127.0.0.1:8411/health}" >/dev/null 2>&1 || { EMBED=0; echo "note: kb-embed is down, semantic checks are skipped"; }

# 1. migrations + grants
out="$(adm migrate 2>&1)"; [[ "$out" == *"applied 007-kb-doc.sql"* && "$out" == *"grants in sync"* ]] && ok "migrate 000..007 + grants" || bad "migrate: ${out:0:300}"
out="$(adm migrate --status 2>&1)"; [[ "$out" == *"pending: -"* || "$out" == *"pending: 005"* ]] && ok "migrate idempotent" || bad "migrate --status: $out"
sql "insert into kb_areas values ('demo','infra','x'),('demo','kb','x'),('demo','ci','x')"

# 2. chunker
python3 - >"$T/long.md" <<'PY'
import random
random.seed(7)
w = "postgres vacuum index replication wal checkpoint latency backup restore pgvector hnsw embedding planner".split()
print("# Tuning notes\n")
for i in range(12):
    print(f"## Section {i}\n")
    print(" ".join(random.choice(w) for _ in range(150)) + ".\n")
print("x" * 4000 + "\n")   # one unbreakable 4000-char token
PY
out="$(kb doc chunks "$T/long.md")"
sizes=$(printf '%s\n' "$out" | sed -n 's/^--- chunk [0-9]* (\([0-9]*\) chars)/\1/p')
n=$(printf '%s\n' "$sizes" | wc -l); mx=$(printf '%s\n' "$sizes" | sort -n | tail -1)
{ [ "$n" -ge 10 ] && [ "$mx" -le 1500 ]; } && ok "chunker: $n chunks, max $mx chars" || bad "chunker n=$n max=$mx"
printf '%s\n' "$out" | grep -q '^## Section 3' && ok "chunker: headings kept" || bad "chunker lost a heading"
[ "$(printf 'one tiny paragraph' | kb doc chunks /dev/stdin | grep -c '^--- chunk')" = 1 ] && ok "chunker: short text = 1 chunk" || bad "chunker short"
[ "$(printf '' | kb doc chunks /dev/stdin | grep -c '^--- chunk')" = 0 ] && ok "chunker: empty text = 0 chunks" || bad "chunker empty"
python3 - "$T/ov.md" <<'PY'
import sys
open(sys.argv[1], "w").write("\n\n".join(f"Paragraph {i} " + "alpha beta gamma " * 40 for i in range(8)))
PY
out="$(kb doc chunks "$T/ov.md")"
c1_tail=$(printf '%s\n' "$out" | awk '/^--- chunk 0/{f=1;next} /^--- chunk 1/{f=0} f' | tail -1 | tail -c 60)
c2_head=$(printf '%s\n' "$out" | awk '/^--- chunk 1/{f=1;next} /^--- chunk 2/{f=0} f' | head -1)
[[ "$c2_head" == *"$(printf '%s' "$c1_tail" | awk '{print $NF}')"* ]] && ok "chunker: overlap between chunks" || bad "chunker overlap: tail=[$c1_tail] head=[${c2_head:0:120}]"

# 3. add / show / list
cat >"$T/a.md" <<'EOF'
# Incident: Monitoring agent lost connection

On 2026-01-10 the monitoring agent on app-host-1 stopped sending data after the server VM was rebooted.
The trigger nodata(8h) fired as designed. Root cause: the agent kept a stale TCP session to 203.0.113.40.

## Fix

Restart monitoring-agent.service and verify with agentctl probe. A watchdog was added to the canary.
EOF
cat >"$T/b.md" <<'EOF'
# Отчёт: выбор платформы виртуализации

Рассматривались Proxmox, VMware ESXi и голый KVM. Критерии: цена лицензии, удобство бэкапов, поддержка ZFS.
Proxmox VE бесплатен, имеет встроенный Proxmox Backup Server и дедупликацию.

## Итог

Выбран Proxmox VE 8 на двух узлах с общим хранилищем Ceph. Бэкапы ночью на сетевое хранилище.
EOF
out="$(kb doc add --slug agent-incident --title "Monitoring agent lost connection" --kind incident --area infra --file "$T/a.md" --source "TG 1" 2>&1)"
[[ "$out" == "doc#1 added"* ]] && ok "doc add --file: $out" || bad "doc add: $out"
out="$(kb doc add --slug platform-choice --title "Выбор платформы виртуализации" --kind research --area infra,kb --body - <"$T/b.md" 2>&1)"
[[ "$out" == "doc#2 added"* ]] && ok "doc add --body - (stdin)" || bad "doc add stdin: $out"
if [ $EMBED = 1 ]; then [ "$(sql "select count(*) from kb_doc_chunk where embedding is null")" = 0 ] && ok "chunks embedded on add" || bad "chunks without vectors after add"; fi
out="$(kb doc add --slug agent-incident --title x --kind incident --area infra --body y 2>&1)"; [[ "$out" == *"REFUSED"* ]] && ok "duplicate slug refused" || bad "dup slug: $out"
out="$(kb doc add --slug "Bad Slug" --title x --kind incident --area infra --body y 2>&1)"; [[ "$out" == *"--slug"* ]] && ok "bad slug refused" || bad "bad slug: $out"
out="$(kb doc add --slug 123 --title x --kind incident --area infra --body y 2>&1)"; [[ "$out" == *"--slug"* ]] && ok "numeric slug refused" || bad "numeric slug: $out"
out="$(kb doc add --slug s3 --title x --kind incident --area bogus --body y 2>&1)"; [[ "$out" == *"--area must be"* ]] && ok "area vocabulary enforced" || bad "area gate: $out"
out="$(kb doc add --slug s3 --title x --kind weird --area infra --body y 2>&1)"; [[ "$out" == *"invalid choice"* ]] && ok "kind validated" || bad "kind: $out"
out="$(kb doc add --slug s3 --title x --kind note --area infra 2>&1)"; [[ "$out" == *"--file"* ]] && ok "text required" || bad "no text: $out"
out="$(kb doc show agent-incident 2>&1)"; [[ "$out" == *"doc#1 [incident]"* && "$out" == *"203.0.113.40"* && "$out" == *"source=TG 1"* ]] && ok "doc show by slug" || bad "show: ${out:0:200}"
[ "$(kb doc show 1 | tail -n +4)" = "$(kb doc show agent-incident | tail -n +4)" ] && ok "show by id = by slug" || bad "id vs slug"
out="$(kb doc list 2>&1)"; [[ "$out" == *"doc#1"* && "$out" == *"doc#2"* ]] && ok "doc list" || bad "list: $out"
out="$(kb doc list --kind research 2>&1)"; [[ "$out" == *"doc#2"* && "$out" != *"doc#1"* ]] && ok "doc list --kind" || bad "list kind: $out"
out="$(kb doc list --area kb 2>&1)"; [[ "$out" == *"doc#2"* && "$out" != *"doc#1"* ]] && ok "doc list --area" || bad "list area: $out"
out="$(kb -p other doc list 2>&1)"; [[ "$out" == "(no docs)" ]] && ok "projects are separated" || bad "other project: $out"

# 4. search (lexical always, semantic when kb-embed is up)
out="$(kb doc search 203.0.113.40 2>&1)"; [[ "$out" == *"doc#1"* && "$out" == *"203.0.113.40"* ]] && ok "doc search: exact IP, snippet shows it" || bad "search ip: $out"
out="$(kb doc search proxmox ceph 2>&1)"; [[ "$out" == *"doc#2"* ]] && ok "doc search: Russian doc by Latin words" || bad "search proxmox: $out"
if [ $EMBED = 1 ]; then
  out="$(kb doc search "почему выбрали proxmox вместо esxi" 2>&1)"; [[ "$(printf '%s' "$out" | head -1)" == *"doc#2"* ]] && ok "semantic: RU question finds the RU report first" || bad "sem ru: $out"
  out="$(kb doc search "агент мониторинга потерял связь после перезагрузки сервера" 2>&1)"; [[ "$(printf '%s' "$out" | head -1)" == *"doc#1"* ]] && ok "semantic: RU question finds the EN incident first" || bad "sem en: $out"
  out="$(kb doc search "как приготовить борщ" 2>&1)"; [[ "$out" == *"(no docs found"* ]] && ok "semantic: off-topic finds nothing" || bad "off-topic: $out"
fi

# 5. entry -> doc link and the docs section of `kb search`
out="$(kb add --kind lesson --key monitoring.agent.deadman --title "Monitoring agent needs a dead-man trigger" --body "Stale session after a reboot; use nodata()." --keywords "мониторинг агент" --area infra --doc 1 --author tester 2>&1)"
[[ "$out" == "#1 added"* ]] && ok "kb add --doc" || bad "add --doc: $out"
out="$(kb show 1 2>&1)"; [[ "$out" == *"docs=#1"* && "$out" == *"doc#1 [incident]"* ]] && ok "kb show lists the doc" || bad "show: $out"
out="$(kb doc show 1 2>&1)"; [[ "$out" == *"referenced by: #"*"monitoring.agent.deadman"* ]] && ok "doc show lists referencing entries" || bad "backref: $out"
out="$(kb add --kind fact --key bad.doc.ref --title t2 --body b --keywords "тест" --area infra --doc 99 --author tester 2>&1)"
{ [[ "$out" == *"no such doc id #99"* ]] && [ "$(sql "select count(*) from kb_entry where topic_key='bad.doc.ref'")" = 0 ]; } && ok "unknown --doc refused, nothing written" || bad "bad doc id: $out"
out="$(kb search monitoring agent trigger 2>&1)"; [[ "$out" == *"#1 "* && "$out" == *"-- docs"* && "$out" == *"doc#1"* ]] && ok "kb search prints the docs section" || bad "search docs section: $out"
out="$(kb search --no-docs monitoring agent trigger 2>&1)"; [[ "$out" != *"-- docs"* ]] && ok "kb search --no-docs" || bad "no-docs: $out"
out="$(kb search 203.0.113.40 2>&1)"; [ "$(printf '%s\n' "$out" | grep -c '^  doc#')" -le 3 ] && ok "docs section <= 3" || bad "more than 3 docs"
out="$(kb supersede 1 --body "Newer wording." --source x --author tester 2>&1)"; NEW=$(sql "select id from kb_entry where topic_key='monitoring.agent.deadman' and status='active'"); out2="$(kb show "$NEW" 2>&1)"
[[ "$out2" == *"docs=#1"* ]] && ok "supersede keeps the doc link" || bad "supersede doc link: $out $out2"
out="$(kb update "$NEW" --doc 1,2 2>&1)"; [[ "$(kb show "$NEW")" == *"docs=#1,#2"* ]] && ok "kb update --doc replaces the list" || bad "update --doc: $out"
# hooks do not mention docs and keep their limits
n=$(kb core --hook 2>&1 | wc -c); [ "$n" -gt 100 ] && ok "core --hook still works ($n bytes)" || bad "core hook"
out="$(printf '%s' '{"prompt":"monitoring agent trigger"}' | kb hook-prompt 2>&1)"; [[ "$out" != *"-- docs"* ]] && ok "hook-prompt output has no docs section" || bad "hook-prompt shows docs"
out="$(kb hint "monitoring agent trigger" 2>&1)"; [[ "$out" != *"-- docs"* ]] && ok "hint output has no docs section" || bad "hint shows docs"

# 6. update -> versions, re-chunk, re-embed
sed 's/watchdog was added/watchdog and a second probe were added/' "$T/a.md" >"$T/a2.md"
out="$(kb doc update agent-incident --file "$T/a2.md" --note "added the probe" 2>&1)"; [[ "$out" == *"v1 -> v2"* ]] && ok "doc update -> v2" || bad "update: $out"
[[ "$(kb doc show 1)" == *"second probe"* ]] && ok "current text is the new one" || bad "show after update"
out="$(kb doc show 1 --version 1 2>&1)"; [[ "$out" == *"watchdog was added"* && "$out" != *"second probe"* && "$out" == *"version=1/2"* ]] && ok "doc show --version 1 = old text" || bad "old version: ${out:0:300}"
out="$(kb doc history 1 2>&1)"; [[ "$out" == *"v1:"* && "$out" == *"added the probe"* && "$out" == *"v2 (current)"* ]] && ok "doc history" || bad "history: $out"
out="$(kb doc update 1 --file "$T/a2.md" 2>&1)"; [[ "$out" == *"nothing to update"* ]] && ok "identical text = no new version" || bad "identical: $out"
out="$(kb doc show 1 --version 9 2>&1)"; [[ "$out" == *"no version 9"* ]] && ok "unknown version refused" || bad "version 9: $out"
[ "$(sql "select count(*) from kb_doc_chunk where doc_id=1 and version=2")" -ge 1 ] && ok "v2 chunks stored" || bad "v2 chunks"
out="$(kb doc search "second probe" 2>&1)"; [[ "$out" == *"doc#1"* ]] && ok "search sees the new text" || bad "search new: $out"
out="$(kb doc search "watchdog was added" 2>&1)"; [[ "$out" != *"watchdog was added to"* ]] && ok "search shows current chunks only" || bad "old chunk found: $out"
if [ $EMBED = 1 ]; then
  [ "$(sql "select count(*) from kb_doc_chunk where doc_id=1 and version=1 and embedding is not null")" = 0 ] && ok "old version vectors dropped" || bad "old vectors kept"
  [ "$(sql "select count(*) from kb_doc_chunk where doc_id=1 and version=2 and embedding is null")" = 0 ] && ok "new version embedded" || bad "new version not embedded"
fi
out="$(kb doc update 1 --title "Monitoring agent lost connection (2026-12)" --note retitle 2>&1)"; [[ "$out" == *"v2 -> v3"* ]] && ok "title change = new version" || bad "retitle: $out"
out="$(kb doc update 1 --area kb,infra --kind report 2>&1)"; { [[ "$out" == *"(metadata)"* ]] && [ "$(sql "select version from kb_doc where id=1")" = 3 ]; } && ok "area/kind change is in place (no new version)" || bad "meta update: $out"
[ "$(sql "select count(*) from kb_doc_version where doc_id=1")" = 2 ] && ok "two old versions stored" || bad "version rows"

# 7. embedding service down: store without vectors, embed-missing fills them
out="$(KB_EMBED_URL=http://127.0.0.1:1/embed kb doc add --slug offline --title "Offline doc" --kind note --area kb --body "Written while kb-embed was down. Some text for chunks." 2>&1)"
[[ "$out" == *"without a vector"* ]] && ok "kb-embed down: doc stored, warning printed" || bad "offline add: $out"
nnull=$(sql "select count(*) from kb_doc_chunk where embedding is null and doc_id=(select id from kb_doc where slug='offline')")
[ "$nnull" -ge 1 ] && ok "offline chunks have NULL vectors" || bad "offline vectors"
if [ $EMBED = 1 ]; then
  out="$(adm embed-missing 2>&1)"; [[ "$out" == *"doc chunks"* ]] && ok "embed-missing: $(printf '%s' "$out" | tail -1)" || bad "embed-missing: $out"
  [ "$(sql "select count(*) from kb_doc_chunk c join kb_doc d on d.id=c.doc_id and d.version=c.version where c.embedding is null")" = 0 ] && ok "no current chunk is left without a vector" || bad "embed-missing left NULLs"
fi

# 7b. embed-missing commits entries per batch: a failure midway keeps the batches already done
python3 - "$T/stub.port" <<'PY2' &
import http.server, json, sys
calls = 0
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        global calls
        calls += 1
        n = len(json.loads(self.rfile.read(int(self.headers["Content-Length"])))["texts"])
        if calls > 1:
            self.send_response(500); self.end_headers(); return
        b = json.dumps({"vectors": [[0.01] * 1024 for _ in range(n)]}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
PY2
STUB=$!; for _ in $(seq 50); do [ -s "$T/stub.port" ] && break; sleep 0.1; done
sql "insert into kb_entry(project,kind,topic_key,area,title,body,keywords,source,author,priority,review_by)
     select project,kind,'emb.batch.'||g,area,title||' '||g,body,keywords,source,author,priority,review_by
     from kb_entry, generate_series(1,40) g where id=(select min(id) from kb_entry where status='active')" >/dev/null
sql "create table emb_backup as select id, embedding from kb_entry where status in ('active','proposed')" >/dev/null
sql "update kb_entry set embedding=null where status in ('active','proposed')" >/dev/null
nall=$(sql "select count(*) from kb_entry where embedding is null and status in ('active','proposed')")
out="$(KB_EMBED_URL="http://127.0.0.1:$(cat "$T/stub.port")/embed" adm embed-missing 2>&1)"
kill $STUB 2>/dev/null; wait $STUB 2>/dev/null
nleft=$(sql "select count(*) from kb_entry where embedding is null and status in ('active','proposed')")
{ [ "$nall" -gt 16 ] && [ "$nleft" -lt "$nall" ] && [ "$nleft" -gt 0 ]; } && ok "embed-missing: batches done before a failure are committed ($((nall-nleft)) of $nall kept)" || bad "embed-missing per-batch commit: all=$nall left=$nleft out=${out:0:150}"
sql "update kb_entry e set embedding=b.embedding from emb_backup b where b.id=e.id; drop table emb_backup;
     update kb_entry set status='archived' where topic_key like 'emb.batch.%'" >/dev/null

# 8. archive
out="$(kb doc archive offline --note "test" 2>&1)"; [[ "$out" == *"archived"* ]] && ok "doc archive" || bad "archive: $out"
out="$(kb doc list 2>&1)"; [[ "$out" != *"offline"* ]] && ok "archived doc leaves the default list" || bad "archived listed"
out="$(kb doc list --all 2>&1)"; [[ "$out" == *"offline"*"[archived]"* ]] && ok "doc list --all shows it" || bad "list --all: $out"
out="$(kb doc search "Written while kb-embed was down" 2>&1)"; [[ "$out" != *"offline"* ]] && ok "archived doc is not searched" || bad "archived found"
out="$(kb doc update offline --body "x y z" 2>&1)"; [[ "$out" == *"only active docs"* ]] && ok "archived doc cannot be updated" || bad "update archived: $out"
out="$(kb doc history offline 2>&1)"; [[ "$out" == *"archive by"* && "$out" == *"test"* ]] && ok "archive is in history" || bad "archive history: $out"
sql "update kb_doc set author='owner' where slug='platform-choice'"
out="$(KB_AUTHOR=weekly-hygiene kb doc archive platform-choice --note x 2>&1)"; [[ "$out" == *REFUSED* ]] && ok "weekly-hygiene cannot archive an owner doc" || bad "hygiene archive: $out"
out="$(KB_AUTHOR=weekly-hygiene kb doc update platform-choice --body zzz 2>&1)"; [[ "$out" == *REFUSED* ]] && ok "weekly-hygiene cannot update an owner doc" || bad "hygiene update: $out"

# 9. export
out="$(adm export "$T/export" 2>&1)"; [[ "$out" == *" docs to "* ]] && ok "export: $out" || bad "export: $out"
f="$T/export/docs/demo--agent-incident.md"
{ [ -f "$f" ] && grep -q "second probe" "$f" && grep -q "GENERATED from kb_doc #1" "$f" && head -1 "$f" | grep -q "Monitoring agent lost connection (2026-12)"; } && ok "export docs/<project>--<slug>.md" || bad "export file: $(ls "$T/export/docs" 2>&1)"
[ ! -e "$T/export/docs/demo--offline.md" ] && ok "archived doc not exported" || bad "archived doc exported"
[ -f "$T/export/demo--lesson.md" ] && ok "entry export unchanged (top-level files)" || bad "entry export missing"
sql "update kb_doc set status='archived' where slug='agent-incident'"; adm export "$T/export" >/dev/null 2>&1
[ ! -e "$f" ] && ok "export drops the file of a doc that is no longer active" || bad "stale doc file stays"

# 10. kb_app privileges
for q in "DELETE FROM kb_doc WHERE id=-1" "DELETE FROM kb_doc_version WHERE doc_id=-1" "DELETE FROM kb_doc_chunk WHERE id=-1" "DELETE FROM kb_doc_event WHERE id=-1" \
         "UPDATE kb_doc_version SET body='x' WHERE doc_id=-1" "UPDATE kb_doc_event SET note='x' WHERE id=-1" \
         "UPDATE kb_doc SET slug='x' WHERE id=-1" "UPDATE kb_doc SET author='x' WHERE id=-1" "UPDATE kb_doc SET project='x' WHERE id=-1" \
         "UPDATE kb_doc_chunk SET text='x' WHERE id=-1" "UPDATE kb_doc_chunk SET doc_id=1 WHERE id=-1" "TRUNCATE kb_doc_version"; do
  out="$(asapp "$q")"; [[ "$out" == *"permission denied"* ]] && ok "kb_app denied: ${q:0:48}" || bad "kb_app allowed: $q -> ${out:0:100}"
done
for q in "SELECT count(*) FROM kb_doc_version" "UPDATE kb_doc_chunk SET embedding=NULL WHERE id=-1" "UPDATE kb_doc SET status='active' WHERE id=-1" "UPDATE kb_entry SET doc_ids='{}' WHERE id=-1"; do
  out="$(asapp "$q")"; [[ "$out" != *"permission denied"* ]] && ok "kb_app allowed: ${q:0:48}" || bad "kb_app denied: $q -> ${out:0:100}"
done

# 10b. review fixes: secret gate, big docs, search arms, source append, collision-free names
FAKE_BEARER="$(printf 'z%.0s' $(seq 30))"   # built at run time: no literal secret-shaped string in the repo
FAKE_TOKEN="ghp_$(printf 'a%.0s' $(seq 30))"; FAKE_KEY="-----BEGIN OPENSSH PRIVATE KEY-----"$'\n'"$(printf 'QUJD%.0s' $(seq 20))"$'\n'"-----END OPENSSH PRIVATE KEY-----"
ents0=$(sql "select count(*) from kb_entry"); docs0=$(sql "select count(*) from kb_doc")
out="$(kb doc add --slug sec1 --title "t" --kind note --area kb --body "token is $FAKE_TOKEN ok" 2>&1)"; rc=$?
{ [ $rc = 4 ] && [[ "$out" == *"secret gate"* && "$out" == *"line 1"* && "$out" != *"$FAKE_TOKEN"* ]]; } && ok "secret gate: doc add (token in body) refused, value not echoed" || bad "gate doc add rc=$rc: ${out:0:200}"
out="$(kb doc add --slug sec2 --title "$FAKE_TOKEN" --kind note --area kb --body "x" 2>&1)"; [ $? = 4 ] && ok "secret gate: token in doc title" || bad "gate doc title: $out"
out="$(printf '%s' "key:"$'\n'"$FAKE_KEY" | kb doc add --slug sec3 --title "t" --kind note --area kb --body - 2>&1)"; rc=$?
{ [ $rc = 4 ] && [[ "$out" == *"private key"* && "$out" == *"line 2"* ]]; } && ok "secret gate: private key, line number reported" || bad "gate key rc=$rc: ${out:0:200}"
out="$(kb doc add --slug sec4 --title "t" --kind note --area kb --body "Authorization: Bearer $FAKE_BEARER" 2>&1)"; [ $? = 4 ] && ok "secret gate: Bearer token" || bad "gate bearer: $out"
kb doc add --slug gate-target --title "Gate target" --kind note --area kb --body "clean text" >/dev/null 2>&1
ents0=$(sql "select count(*) from kb_entry"); docs0=$(sql "select count(*) from kb_doc")
out="$(kb doc update gate-target --body "now with $FAKE_TOKEN inside" 2>&1)"; [ $? = 4 ] && ok "secret gate: doc update" || bad "gate doc update: $out"
out="$(kb add --kind fact --key sec.entry --title t --body "tok $FAKE_TOKEN" --keywords "тест" --area infra --author tester 2>&1)"; [ $? = 4 ] && ok "secret gate: kb add" || bad "gate add: $out"
ID=$(sql "select id from kb_entry where status='active' and topic_key='monitoring.agent.deadman'")
out="$(kb update "$ID" --body "tok $FAKE_TOKEN" 2>&1)"; [ $? = 4 ] && ok "secret gate: kb update" || bad "gate update: $out"
out="$(kb supersede "$ID" --body "tok $FAKE_TOKEN" --source x --author tester 2>&1)"; [ $? = 4 ] && ok "secret gate: kb supersede" || bad "gate supersede: $out"
out="$(kb add --kind fact --key sec.entry2 --title "sha is $(printf 'ab%.0s' $(seq 32))" --body b --keywords "тест" --area infra --author tester 2>&1)"; [ $? = 4 ] && ok "secret gate: 64-hex key in an entry title" || bad "gate hex: $out"
{ [ "$(sql "select count(*) from kb_entry")" = "$ents0" ] && [ "$(sql "select count(*) from kb_doc")" = "$docs0" ]; } && ok "secret gate: nothing was written" || bad "gate wrote rows"
[ "$(sql "select status from kb_entry where id=$ID")" = active ] && ok "secret gate: the entry is untouched" || bad "entry changed"
# kb update --source appends like kb doc update (the first source is evidence too)
sql "update kb_entry set source='orig src' where id=$ID" >/dev/null
kb update "$ID" --source "ref 8" --note t >/dev/null 2>&1; kb update "$ID" --source "ref 8" --note t >/dev/null 2>&1
[ "$(sql "select source from kb_entry where id=$ID")" = "orig src; ref 8" ] && ok "kb update --source appends, no duplicate" || bad "entry source: $(sql "select source from kb_entry where id=$ID")"

python3 - >"$T/big.md" <<'PY'
import random
random.seed(3)
w = "postgres vacuum index replication wal checkpoint latency backup restore pgvector hnsw embedding planner kernel scheduler".split()
n = 0
print("# Big report\n")
i = 0
while n < 100000:
    para = f"## Section {i}\n\n" + " ".join(random.choice(w) for _ in range(120)) + ".\n"
    print(para); n += len(para); i += 1
PY
t0=$(date +%s); out="$(kb doc add --slug big-report --title "Big report" --kind report --area kb --file "$T/big.md" 2>&1)"; t1=$(date +%s)
BIGN=$(sql "select count(*) from kb_doc_chunk where doc_id=(select id from kb_doc where slug='big-report')")
{ [ $((t1-t0)) -lt "${KB_TEST_ADD_MAX_S:-60}" ] && [ "$BIGN" -gt 60 ]; } && ok "100 KB doc: $BIGN chunks, add took $((t1-t0)) s (< ${KB_TEST_ADD_MAX_S:-60})" || bad "big doc: ${out:0:200} took $((t1-t0)) s"
if [ $EMBED = 1 ]; then
  [[ "$out" == *"without a vector yet"* ]] && ok "big doc: pending count printed" || bad "no pending note: $out"
  [ "$(sql "select count(*) from kb_doc_chunk where embedding is not null and doc_id=(select id from kb_doc where slug='big-report')")" = 32 ] && ok "big doc: exactly KB_DOC_EMBED_NOW=32 chunks embedded" || bad "embedded count"
fi
out="$(kb doc search "Section 7 checkpoint latency" 2>&1)"; [[ "$out" == *"big-report"* ]] && ok "big doc searchable by text before embedding is complete" || bad "big doc search: ${out:0:150}"
if [ $EMBED = 1 ]; then
  t0=$(date +%s); out="$(adm embed-missing 2>&1)"; t1=$(date +%s)
  [ "$(sql "select count(*) from kb_doc_chunk c join kb_doc d on d.id=c.doc_id and d.version=c.version where c.embedding is null and d.status='active'")" = 0 ] && ok "embed-missing finished the big doc in $((t1-t0)) s" || bad "embed-missing left NULLs: ${out:0:150}"
fi
out="$(KB_DOC_EMBED_NOW=0 kb doc add --slug cap-zero --title "Cap zero" --kind note --area kb --body "Short text." 2>&1)"; [[ "$out" == *"1 of 1 chunks without a vector"* ]] && ok "KB_DOC_EMBED_NOW=0: everything left for embed-missing" || bad "cap 0: $out"

# title/slug arm of the lexical search: the word is only in the title
kb doc add --slug quokka-notes --title "Quokka migration plan" --kind note --area kb --body "Nothing about the animal here, only text about disks and arrays." >/dev/null 2>&1
out="$(KB_EMBED_URL=http://127.0.0.1:1/embed kb doc search quokka 2>&1)"; [[ "$out" == *"quokka-notes"* ]] && ok "lexical search matches the doc title (no embeddings needed)" || bad "title arm: $out"
out="$(KB_EMBED_URL=http://127.0.0.1:1/embed kb doc search "quokka-notes" 2>&1)"; [[ "$out" == *"quokka-notes"* ]] && ok "lexical search matches the slug" || bad "slug arm: $out"
# update bookkeeping
out="$(kb doc update quokka-notes --source "TG 5" 2>&1)"; out="$(kb doc update quokka-notes --source "TG 6" 2>&1)"
[ "$(sql "select source from kb_doc where slug='quokka-notes'")" = "TG 5; TG 6" ] && ok "doc update --source appends" || bad "source append: $(sql "select source from kb_doc where slug='quokka-notes'")"
sql "update kb_doc set body_updated_at = now() - interval '3 days', updated_at = now() - interval '3 days' where slug='quokka-notes'"
kb doc update quokka-notes --source "TG 7" >/dev/null 2>&1; kb doc update quokka-notes --body "New text about arrays." >/dev/null 2>&1
[ "$(sql "select (written_at < now() - interval '2 days')::int from kb_doc_version v join kb_doc d on d.id=v.doc_id where d.slug='quokka-notes' and v.version=1")" = 1 ] && ok "version written_at = time of the body change, not of the metadata edit" || bad "written_at"
# names
out="$(kb -p "a--b" doc add --slug x --title t --kind note --area kb --body y 2>&1)"; [[ "$out" == *"--"* && "$out" == *"project"* ]] && ok "project with '--' refused" || bad "project --: $out"
out="$(kb doc add --slug "a--b" --title t --kind note --area kb --body y 2>&1)"; [[ "$out" == *"--slug"* ]] && ok "slug with '--' refused" || bad "slug --: $out"
out="$(kb doc add --slug "a.b" --title t --kind note --area kb --body y 2>&1)"; [[ "$out" == *"--slug"* ]] && ok "slug with '.' refused" || bad "slug dot: $out"
out="$(sql "insert into kb_doc(project,slug,title,kind,body,author,updated_by) values ('p--q','x','t','note','b','a','a')" 2>&1)"; [[ "$out" == *"violates check"* ]] && ok "DB check: project with '--'" || bad "db project check: $out"
out="$(sql "insert into kb_doc(project,slug,title,kind,body,author,updated_by) values ('p','a--b','t','note','b','a','a')" 2>&1)"; [[ "$out" == *"violates check"* ]] && ok "DB check: slug with '--'" || bad "db slug check: $out"

# 11. an old database without migration 007: search / show / export must not break
sql "create database nodoc" >/dev/null
NODOC="host=127.0.0.1 port=$PORT dbname=nodoc user=kb password=$PW connect_timeout=3"
sql "select 1" >/dev/null
for f2 in "$HERE"/schema/00[0-6]-*.sql; do docker exec -i "$NAME" psql -U kb -d nodoc -q <"$f2" >/dev/null 2>&1; done
docker exec "$NAME" psql -U kb -d nodoc -qc "create table kb_migration(version text primary key, name text, applied_at timestamptz default now())" >/dev/null 2>&1
out="$(KB_DSN="$NODOC" "$KB" search monitoring 2>&1)"; [[ "$out" != *Traceback* && "$out" != *rror* ]] && ok "pre-007 DB: kb search works" || bad "pre-007 search: ${out:0:200}"
out="$(KB_DSN="$NODOC" "$KB" show 1 2>&1)"; [[ "$out" != *Traceback* ]] && ok "pre-007 DB: kb show works" || bad "pre-007 show: ${out:0:200}"
out="$(KB_DSN="$NODOC" "$KB" export "$T/ex2" 2>&1)"; [[ "$out" == *"0 docs"* ]] && ok "pre-007 DB: export works" || bad "pre-007 export: ${out:0:200}"
out="$(KB_DSN="$NODOC" "$KB" embed-missing 2>&1)"; [[ "$out" != *Traceback* ]] && ok "pre-007 DB: embed-missing works" || bad "pre-007 embed-missing: ${out:0:200}"
out="$(KB_DSN="$NODOC" "$KB" garden 2>&1)"; [[ "$out" != *Traceback* ]] && ok "pre-007 DB: garden works" || bad "pre-007 garden: ${out:0:200}"

# 12. migration 007 under a conflicting lock: fails cleanly within a few seconds and is re-runnable
sql "drop database nodoc" >/dev/null 2>&1; sql "create database nodoc" >/dev/null
for f2 in "$HERE"/schema/00[0-6]-*.sql; do docker exec -i "$NAME" psql -U kb -d nodoc -q <"$f2" >/dev/null 2>&1; done
docker exec "$NAME" psql -U kb -d nodoc -qc "create table kb_migration(version text primary key, name text, applied_at timestamptz default now()); insert into kb_migration(version) values ('000'),('001'),('002'),('003'),('004'),('005'),('006')" >/dev/null 2>&1
docker exec -d "$NAME" psql -U kb -d nodoc -qc "begin; lock table kb_entry in access exclusive mode; select pg_sleep(9); commit" >/dev/null 2>&1
sleep 1.5; t0=$(date +%s); out="$(KB_DSN="$NODOC" "$KB" migrate 2>&1)"; t1=$(date +%s)
{ [[ "$out" == *"007-kb-doc.sql FAILED, rolled back"* && "$out" == *"lock timeout"* ]] && [ $((t1-t0)) -le 8 ]; } && ok "blocked migrate fails cleanly in $((t1-t0)) s (lock_timeout)" || bad "blocked migrate ($((t1-t0)) s): ${out:0:300}"
[ "$(docker exec "$NAME" psql -U kb -d nodoc -qAtc "select to_regclass('kb_doc') is null")" = t ] && ok "nothing of 007 is left behind" || bad "partial 007"
sleep 9
out="$(KB_DSN="$NODOC" "$KB" migrate 2>&1)"; [[ "$out" == *"applied 007-kb-doc.sql"* ]] && ok "re-run applies 007" || bad "re-run: ${out:0:300}"

echo; [ $fail -eq 0 ] && echo "DOC TESTS PASSED" || echo "DOC TESTS FAILED"
exit $fail
