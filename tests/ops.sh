#!/usr/bin/env bash
# Tests of the ops scripts against the throw-away container started by tests/run-tests.sh: container definition,
# backup (local), restore drill, canary (green and red), nightly export, weekly hygiene (dry run and a stub agent),
# importer, status-file helper, config file loader. The sftp remote path of backup.sh / restore-drill.sh is NOT
# covered (it needs an sftp server); everything around it is.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
[ -n "${KB_TEST_CONTAINER:-}" ] || { echo "run tests/run-tests.sh (it prepares the throw-away database)"; exit 2; }
export KB_HOME="$HERE" KB_NO_HITS=1
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
export KB_BACKUP_DIR="$T/backups" KB_STATUS_DIR="$T/status" KB_EXPORT_DIR="$T/export" KB_STATE_DIR="$T/state"
mkdir -p "$T/state"
KB="$HERE/bin/kb"; export KB_BACKUP_SFTP_HOST=

# 1. container definition
out="$(env -u KB_CONTAINER KB_VOLUME=vol1 KB_DB_PORT=5999 KB_IMAGE=example/pg:1 "$HERE/ops/container.sh" --print 2>&1)"
{ [[ "$out" == *"--name kb-postgres"* && "$out" == *"127.0.0.1:5999:5432"* && "$out" == *"vol1:/var/lib/postgresql"* && "$out" == *"max-size=10m"* && "$out" == *"example/pg:1"* ]]; } \
  && ok "container.sh --print follows the configuration" || bad "container.sh --print: $out"

# 2. backup (local only) + restore drill
out="$("$HERE/ops/backup.sh" 2>&1)"; rc=$?
set_dir="$(find "$KB_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d | head -1)"
{ [ $rc = 0 ] && [[ "$out" == *" ok set="* ]] && [ -s "$set_dir/kb.dump" ] && (cd "$set_dir" && sha256sum --quiet -c SHA256SUMS) && grep -q '^rows kb_entry ' "$set_dir/counts.txt"; } \
  && ok "backup.sh: set with dump, counts and valid SHA256SUMS ($(stat -c %s "$set_dir/kb.dump") B dump)" || bad "backup rc=$rc: ${out:0:300}"
out="$("$HERE/ops/restore-drill.sh" 2>&1)"; rc=$?
{ [ $rc = 0 ] && [[ "$out" == *" ok set="* && "$out" == *"counts=identical"* ]]; } && ok "restore-drill.sh: restored copy has identical counts and finds the sentinel" || bad "drill rc=$rc: ${out:0:400}"
[ "$(docker exec "$KB_TEST_CONTAINER" psql -U kb -d postgres -qAtc "select count(*) from pg_database where datname='kb_restore_test'")" = 0 ] && ok "restore drill dropped its scratch database" || bad "scratch db left behind"
out="$(KB_BACKUP_DIR="$T/empty" "$HERE/ops/restore-drill.sh" 2>&1)"; rc=$?
{ [ $rc != 0 ] && [[ "$(cat "$KB_STATUS_DIR/drill.status")" == *" fail "* ]]; } && ok "restore-drill.sh: no backup set -> fail status" || bad "drill without set rc=$rc"
"$HERE/ops/backup.sh" >/dev/null 2>&1   # leave drill.status ok again for the helper tests below
"$HERE/ops/restore-drill.sh" >/dev/null 2>&1
out="$(KB_CONTAINER=no-such-container "$HERE/ops/backup.sh" 2>&1)"; rc=$?
{ [ $rc != 0 ] && [[ "$(cat "$KB_STATUS_DIR/backup.status")" == *" fail "* ]]; } && ok "backup.sh: failure writes a fail status and exits non-zero" || bad "failing backup rc=$rc"
"$HERE/ops/backup.sh" >/dev/null 2>&1

# 3. canary: green, then red (embedding service unreachable)
out="$("$HERE/ops/canary.sh" 2>&1)"; rc=$?
{ [ $rc = 0 ] && [[ "$out" == *" ok role=kb_app"* ]]; } && ok "canary.sh green as kb_app: $(printf '%s' "$out" | cut -d' ' -f3-5)" || bad "canary rc=$rc: ${out:0:300}"
out="$(KB_EMBED_HEALTH_URL=http://127.0.0.1:1/health "$HERE/ops/canary.sh" 2>&1)"; rc=$?
{ [ $rc != 0 ] && [[ "$out" == *"kb-embed: /health failed"* ]] && [ "$(cat "$KB_STATUS_DIR/canary.fails")" = 1 ]; } && ok "canary.sh red when kb-embed is unreachable (fails=1)" || bad "canary red rc=$rc: ${out:0:300}"
out="$(KB_CANARY_KEY=no.such.key "$HERE/ops/canary.sh" 2>&1)"; [[ "$out" == *"no active entry with topic key no.such.key"* && "$(cat "$KB_STATUS_DIR/canary.fails")" = 2 ]] && ok "canary.sh red when the sentinel is missing (fails=2)" || bad "canary sentinel: ${out:0:300}"
"$HERE/ops/canary.sh" >/dev/null 2>&1 && [ "$(cat "$KB_STATUS_DIR/canary.fails")" = 0 ] && ok "canary.sh recovers (fails=0)" || bad "canary recovery"

# 3b. vectors: a slow embedding service does not lose the vector on save; the canary backfills one that is missing
nulls() { docker exec "$KB_TEST_CONTAINER" psql -U kb -d kb -AtX -c "select count(*) from kb_entry where status='active' and embedding is null"; }
cat > "$T/slow.py" <<'PY'
import http.server, os, sys, time, urllib.request
REAL = os.environ.get("KB_EMBED_URL", "http://127.0.0.1:8411/embed")
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])); time.sleep(4)
        out = urllib.request.urlopen(urllib.request.Request(REAL, data=body, headers={"Content-Type": "application/json"}), timeout=60).read()
        self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port)); s.serve_forever()
PY
python3 "$T/slow.py" "$T/slow.port" & slow=$!
for _ in $(seq 50); do [ -s "$T/slow.port" ] && break; sleep 0.1; done
out="$(KB_EMBED_URL="http://127.0.0.1:$(cat "$T/slow.port")/embed" "$HERE/bin/kb" add --kind fact --key ops.slow.embed --area infra --title "Entry saved while the embedding service is slow" --body "Saved through a proxy that answers after four seconds." --keywords "slow embedding медленный" 2>&1)"
kill $slow 2>/dev/null; wait $slow 2>/dev/null
{ [[ "$out" == *" added "* && "$out" != *"no embedding"* ]] && [ "$(nulls)" = 0 ]; } && ok "kb add waits for a slow embedding service" || bad "slow embed on add: ${out:0:300}"
docker exec "$KB_TEST_CONTAINER" psql -U kb -d kb -qAtX -c "update kb_entry set embedding=null where topic_key='ops.slow.embed'" >/dev/null
[ "$(nulls)" = 1 ] && "$HERE/ops/canary.sh" >/dev/null 2>&1 && [ "$(nulls)" = 0 ] && ok "canary.sh backfills a missing vector and stays green" || bad "canary backfill: $(nulls) without a vector; $(cat "$KB_STATUS_DIR/canary.status")"

# 3c. hook error log: one slow embedding reply is tolerated, three are not, any other error is reported at once
slow_line='2026-01-01T00:00:00 hook-prompt kb-embed down: semantic search off'
"$HERE/ops/canary.sh" >/dev/null 2>&1
echo "$slow_line" >> "$KB_STATE_DIR/hook-errors.log"; out1="$("$HERE/ops/canary.sh" 2>&1)"; rc1=$?
for _ in 1 2 3; do echo "$slow_line"; done >> "$KB_STATE_DIR/hook-errors.log"; out2="$("$HERE/ops/canary.sh" 2>&1)"; rc2=$?
echo "2026-01-01T00:00:00 SessionStart OperationalError: test" >> "$KB_STATE_DIR/hook-errors.log"; out3="$("$HERE/ops/canary.sh" 2>&1)"; rc3=$?
{ [ $rc1 = 0 ] && [ $rc2 != 0 ] && [[ "$out2" == *"too slow for hooks: 3"* ]] && [ $rc3 != 0 ] && [[ "$out3" == *"1 new error(s)"* ]]; } \
  && ok "canary.sh: one slow reply tolerated, three reported, other errors reported" || bad "canary hook errors: $rc1 $rc2 $rc3: ${out1:0:150} | ${out2:0:150} | ${out3:0:150}"
"$HERE/ops/canary.sh" >/dev/null 2>&1

# 4. nightly: garden report, embed-missing, export, git commit of the export directory
out="$("$HERE/ops/nightly.sh" 2>&1)"; rc=$?
{ [ $rc = 0 ] && [ -f "$KB_EXPORT_DIR/demo--rule.md" ] && [ "$(git -C "$KB_EXPORT_DIR" rev-list --count HEAD 2>/dev/null)" = 1 ] && grep -q "REVIEW DUE" "$KB_STATE_DIR/garden-latest.txt"; } \
  && ok "nightly.sh: report, export and a git commit of the export directory" || bad "nightly rc=$rc: ${out:0:300} $(tail -3 "$KB_STATE_DIR/garden-latest.txt" 2>&1)"
"$HERE/ops/nightly.sh" >/dev/null 2>&1; [ "$(git -C "$KB_EXPORT_DIR" rev-list --count HEAD)" = 1 ] && ok "nightly.sh: unchanged export makes no new commit" || bad "nightly second run committed"
[ "$(git -C "$KB_EXPORT_DIR" log -1 --format=%an)" = kb ] && ok "export commits use the neutral identity" || bad "export author"

# 5. weekly hygiene: dry run, then a full run with a stub instead of claude
out="$("$HERE/ops/weekly-hygiene.sh" --dry-run --area infra 2>&1)"
{ [[ "$out" == *"--strict-mcp-config"* && "$out" == *"TELEGRAM_BOT_TOKEN="* && "$out" == *"--disallowedTools"* && "$out" == *"area: infra"* ]]; } && ok "weekly-hygiene --dry-run prints the guarded command" || bad "weekly dry-run: ${out:0:300}"
[[ "$out" != *"{{"* ]] && ok "prompt placeholders are all filled" || bad "unfilled placeholder in the prompt"
cat > "$T/claude-stub" <<STUB
#!/usr/bin/env bash
# stands in for \`claude -p\`: records its arguments, marks every unprocessed inbox row, prints a report
echo "\$@" >> "$T/stub-args.log"
env | grep -q '^TELEGRAM_BOT_TOKEN=\$' && echo "token-empty" >> "$T/stub-args.log"
ids=\$("$KB" inbox --unprocessed -n 100 | sed -n 's/^#\([0-9]*\) .*/\1/p')
[ -z "\$ids" ] || "$KB" inbox mark \$ids --note "stub" >/dev/null
echo "stub report"
STUB
chmod +x "$T/claude-stub"
tagp() { python3 - "$1" <<'PY'
import json, sys
print(json.dumps({"prompt": '<channel source="plugin:telegram:telegram" chat_id="100200" message_id="%s" user="alice" user_id="100200" ts="2026-01-15T10:00:00.000Z">remember: the printer is in room 4</channel>' % sys.argv[1]}))
PY
}
tagp 7101 | KB_OWNER_IDS=100200 "$KB" hook-prompt >/dev/null 2>&1
[ "$("$KB" inbox --count)" = 1 ] && ok "inbox has one unprocessed owner message for the weekly run" || bad "inbox count: $("$KB" inbox --count)"
out="$(KB_CLAUDE="$T/claude-stub" "$HERE/ops/weekly-hygiene.sh" --area infra 2>&1)"; rc=$?
{ [ $rc = 0 ] && grep -q "stub report" "$KB_STATE_DIR/weekly-report.md" && grep -q "INBOX AFTER THIS RUN: 0 unprocessed" "$KB_STATE_DIR/weekly-report.md" \
  && [[ "$(cat "$KB_STATUS_DIR/weekly.status")" == *" ok area=infra passes=1"* ]]; } && ok "weekly-hygiene.sh: inbox pass + full pass with a stub agent, report and ok status" || bad "weekly rc=$rc: ${out:0:300} $(cat "$KB_STATUS_DIR/weekly.status" 2>&1)"
{ grep -q "token-empty" "$T/stub-args.log" && grep -q -- "--no-session-persistence" "$T/stub-args.log"; } && ok "the headless agent runs with an empty bot token and no session persistence" || bad "stub env/args"
out="$(KB_CLAUDE=/bin/false "$HERE/ops/weekly-hygiene.sh" 2>&1)"; rc=$?
[[ "$(cat "$KB_STATUS_DIR/weekly.status")" == *" fail "* ]] && ok "weekly-hygiene.sh: a failing agent leaves a fail status" || bad "weekly failure status: $(cat "$KB_STATUS_DIR/weekly.status")"
# --project: a second project in the same DB gets its own report, status, metrics and prompt add-on
out="$("$HERE/ops/weekly-hygiene.sh" --dry-run --project side --area infra 2>&1)"
[[ "$out" == *"KB_PROJECT=side "* && "$out" == *"project: side"* && "$out" != *"{{"* ]] && ok "weekly-hygiene --project: dry run targets the other project" || bad "weekly --project dry-run: ${out:0:300}"
"$HERE/ops/weekly-hygiene.sh" --dry-run --project 'Bad/Name' >/dev/null 2>&1; [ $? = 2 ] && ok "weekly-hygiene --project rejects a bad name" || bad "weekly --project accepted a bad name"
echo "SIDE-ADDON-MARKER: project-specific rule" > "$HERE/ops/weekly-hygiene.side.md"
out="$(KB_CLAUDE="$T/claude-stub" "$HERE/ops/weekly-hygiene.sh" --project side --area infra 2>&1)"; rc=$?
rm -f "$HERE/ops/weekly-hygiene.side.md"
{ [ $rc = 0 ] && grep -q "stub report" "$KB_STATE_DIR/weekly-report-side.md" \
  && [[ "$(cat "$KB_STATUS_DIR/weekly-side.status")" == *" ok project=side area=infra passes=0"* ]] \
  && [ -f "$KB_STATUS_DIR/side.inbox.unprocessed" ] && [[ "$(cat "$KB_STATUS_DIR/weekly.status")" == *" fail "* ]] \
  && grep -q "SIDE-ADDON-MARKER" "$T/stub-args.log"; } && ok "weekly-hygiene --project: suffixed report/status/metrics, add-on appended, default status untouched" || bad "weekly --project rc=$rc: ${out:0:300} $(cat "$KB_STATUS_DIR/weekly-side.status" 2>&1)"

# the unprefixed inbox.* metrics cover all projects and belong to the canary: a weekly run must not touch them
[ -f "$KB_STATUS_DIR/demo.inbox.unprocessed" ] && ok "weekly-hygiene writes per-project inbox metrics for the default project too" || bad "no demo.inbox.unprocessed"
echo 77 > "$KB_STATUS_DIR/inbox.unprocessed"
KB_CLAUDE="$T/claude-stub" "$HERE/ops/weekly-hygiene.sh" --area infra >/dev/null 2>&1
[ "$(cat "$KB_STATUS_DIR/inbox.unprocessed")" = 77 ] && ok "weekly-hygiene leaves the all-projects inbox metric to the canary" || bad "weekly overwrote inbox.unprocessed"
# no database: a fail status, the agent is never started
: > "$T/stub-args.log"
KB_DSN="host=127.0.0.1 port=1 dbname=kb user=x password=y connect_timeout=1" KB_WEEKLY_DB_WAIT=0 KB_CLAUDE="$T/claude-stub" "$HERE/ops/weekly-hygiene.sh" --area infra >/dev/null 2>&1; rc=$?
{ [ $rc != 0 ] && [[ "$(cat "$KB_STATUS_DIR/weekly.status")" == *" fail kb database unreachable"* ]] && [ ! -s "$T/stub-args.log" ]; } && ok "weekly-hygiene: database down -> fail status, no agent run" || bad "weekly db down rc=$rc: $(cat "$KB_STATUS_DIR/weekly.status")"
# --inbox-only: skipped below --min, otherwise inbox passes only, with a status of its own
weekly_before="$(cat "$KB_STATUS_DIR/weekly.status")"
tagp 7102 | KB_OWNER_IDS=100200 "$KB" hook-prompt >/dev/null 2>&1
KB_CLAUDE="$T/claude-stub" "$HERE/ops/weekly-hygiene.sh" --inbox-only --min 5 >/dev/null 2>&1
{ [[ "$(cat "$KB_STATUS_DIR/inbox.status")" == *" ok "*"skipped"* ]] && [ "$("$KB" inbox --count)" = 1 ]; } && ok "weekly-hygiene --inbox-only: skipped below --min" || bad "inbox-only skip: $(cat "$KB_STATUS_DIR/inbox.status" 2>&1)"
: > "$T/stub-args.log"
KB_CLAUDE="$T/claude-stub" "$HERE/ops/weekly-hygiene.sh" --inbox-only >/dev/null 2>&1; rc=$?
{ [ $rc = 0 ] && [[ "$(cat "$KB_STATUS_DIR/inbox.status")" == *" passes=1 inbox_remaining=0"* ]] && [ "$(grep -c -- "--no-session-persistence" "$T/stub-args.log")" = 1 ] \
  && [ "$(cat "$KB_STATUS_DIR/weekly.status")" = "$weekly_before" ]; } && ok "weekly-hygiene --inbox-only: inbox passes only, weekly status untouched" || bad "inbox-only rc=$rc: $(cat "$KB_STATUS_DIR/inbox.status" 2>&1)"

# 6. importer (migration JSONL -> entries)
cp "$HERE/tests/fixtures/import-sample.jsonl" "$T/import.jsonl"
# the secret-shaped value is generated here so the repo never carries one
sed -i "s/@FAKE_SECRET@/$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')/" "$T/import.jsonl"
out="$("$HERE/ops/import.py" demo-import "$T/import.jsonl" 2>&1)"
{ [[ "$out" == "imported 2, rejected 2, collisions 1, drops 1"* ]] || [[ "$out" == "imported 3, rejected 1, collisions 1, drops 1"* ]]; } && ok "import.py: $(printf '%s' "$out" | cut -d'>' -f1)" || bad "import: ${out:0:300}"
grep -q "wiki.location -> wiki.location-2" "$T/import-report.txt" && ok "import.py: key collision suffixed and reported" || bad "import collision report: $(cat "$T/import-report.txt")"
grep -q "possible secret" "$T/import-report.txt" && ok "import.py: secret-looking entry rejected, not imported" || bad "import secret"
"$KB" embed-missing >/dev/null 2>&1; KB_ADMIN=1 "$KB" -p demo-import list | grep -q "git.commit.message-style" && ok "imported entries are listed" || bad "imported entries missing"

# 7. status-file helper (the Zabbix side, usable by any file-based monitor) and the config loader
Z="$HERE/ops/zabbix/kb-zbx.sh"
[ "$(KB_STATUS_DIR=$KB_STATUS_DIR "$Z" backup ok)" = 1 ] && [ "$(KB_STATUS_DIR=$KB_STATUS_DIR "$Z" drill okage)" -lt 600 ] && [ "$(KB_STATUS_DIR=$KB_STATUS_DIR "$Z" canary fails)" = 0 ] \
  && [ "$(KB_STATUS_DIR=$KB_STATUS_DIR "$Z" weekly ok)" = 0 ] && ok "kb-zbx.sh reads the status files (backup ok=1, drill fresh, canary fails=0, last weekly run failed=0)" || bad "kb-zbx.sh values"
[ "$(KB_STATUS_DIR=$T/none "$Z" backup ok)" = 0 ] && [[ "$(KB_STATUS_DIR=$T/none "$Z" weekly ok)" == ZBX_NOTSUPPORTED* ]] && ok "kb-zbx.sh: no status file = not ok / not supported" || bad "kb-zbx.sh missing files"
printf 'KB_CANARY_KEY="from.file"   # c\nexport KB_PROJECT=ignored\nKB_BACKUP_SFTP_HOST=sftp.example.com\n' > "$T/kb.env"
out="$(env -u KB_CANARY_KEY -u KB_BACKUP_SFTP_HOST KB_ENV_FILE="$T/kb.env" KB_PROJECT=fromenv bash -c "source '$HERE/ops/lib.sh'; echo \$KB_CANARY_KEY \$KB_PROJECT \$REMOTE_HOST")"
[ "$out" = "from.file fromenv sftp.example.com" ] && ok "lib.sh loads kb.env (environment wins)" || bad "lib.sh env file: $out"
for f in "$HERE"/ops/*.sh "$HERE"/ops/zabbix/*.sh "$HERE"/tests/*.sh; do bash -n "$f" 2>/dev/null || sh -n "$f" 2>/dev/null || bad "syntax: $f"; done
python3 -m py_compile "$HERE/ops/zabbix/zbx-setup.py" "$HERE/ops/import.py" "$HERE/bin/kb-embed" 2>/dev/null && ok "python syntax: zbx-setup.py, import.py, kb-embed" || bad "python syntax"
find "$HERE" -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null

echo; [ $fail -eq 0 ] && echo "OPS TESTS PASSED" || echo "OPS TESTS FAILED"
exit $fail
