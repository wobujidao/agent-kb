#!/usr/bin/env bash
# kb smoke tests: CLI, hooks, inbox, lifecycle guards, privileges. Run them through tests/run-tests.sh, which starts a
# throw-away database, migrates and seeds it (tests/seed.sh) and exports the KB_* variables used here.
# Usage: tests/smoke.sh [path-to-kb]   (default: bin/kb of this repo; needs KB_TEST_CONTAINER from run-tests.sh)
# Writes only into the throw-away database: inbox rows of the project "smoketest" and a few extra entries.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
KB="${1:-$HERE/bin/kb}"
[ -n "${KB_TEST_CONTAINER:-}" ] || { echo "run tests/run-tests.sh (it prepares the throw-away database)"; exit 2; }
export KB_HOME="$HERE" KB_NO_HITS=1
TMPSTATE="$(mktemp -d)"; trap 'rm -rf "$TMPSTATE"' EXIT
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
# psql as the runtime role kb_app inside the test container
app_psql() { docker exec -e PGPASSWORD="$(cat "$KB_APP_PGPASS")" "$KB_TEST_CONTAINER" psql -h 127.0.0.1 -U kb_app -d "$KB_DB_NAME" -qAtc "$1" 2>&1; }
# id of the active entry with a topic key (project demo + global)
entry_id() { "$KB" list | grep -F " $1: " | sed -n 's/^#\([0-9]*\).*/\1/p' | head -1; }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
jq_ctx() { python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["hookSpecificOutput"]["additionalContext"])'; }

MON=$(entry_id monitoring.server.access); VAULT=$(entry_id security.vault.fetch-secret)
[ -n "$MON" ] && [ -n "$VAULT" ] && ok "seed present (monitoring #$MON, vault #$VAULT)" || bad "seed entries missing: run tests/run-tests.sh"
# 1. search
out="$("$KB" search vault cli password manager 2>&1)"; [[ "$out" == *"#$VAULT"* ]] && ok "search finds the vault procedure #$VAULT" || bad "search: $out"
out="$("$KB" search 203.0.113.10 2>&1)"; [[ "$(printf '%s' "$out" | head -1)" == *"vpn-endpoint"* ]] && ok "search: exact IP entity ranks first" || bad "search IP: $out"
# 2. hints: a Russian question -> the English monitoring entry (semantic + keywords), off-topic -> nothing
out="$("$KB" hint "а мониторинг токен где лежит" 2>&1)"; [[ "$out" == *"#$MON"* ]] && ok "hint RU query returns #$MON" || bad "hint monitoring: ${out:0:200}"
out="$("$KB" hint "как приготовить борщ" 2>&1)"; [[ "$out" == *"(no KB hints)"* ]] && ok "hint off-topic returns nothing" || bad "hint borscht: ${out:0:200}"
# 3. core hook
out="$("$KB" core --hook 2>&1)"; n=$(printf '%s' "$out" | jq_ctx 2>/dev/null | wc -c)
{ [ "$n" -gt 200 ] && [ "$n" -lt 9000 ]; } && ok "core --hook valid JSON, $n chars (<9000)" || bad "core --hook size=$n: ${out:0:200}"
printf '%s' "$out" | jq_ctx 2>/dev/null | grep -q "CORE RULES" && ok "core has CORE RULES" || bad "core lacks CORE RULES"
printf '%s' "$out" | jq_ctx 2>/dev/null | grep -q "OPEN ITEMS" && ok "core lists open items (state entries)" || bad "core lacks OPEN ITEMS"
# 4. subagent-context
out="$("$KB" subagent-context 2>&1)"; n=$(printf '%s' "$out" | jq_ctx 2>/dev/null | wc -c)
{ [ "$n" -gt 200 ] && [ "$n" -le 4000 ]; } && ok "subagent-context valid JSON, $n chars (<=4000)" || bad "subagent-context size=$n: ${out:0:200}"
# 5. DB unreachable: warning, exit 0, valid JSON, error log written (in a temp state dir, not the real log)
for c in "core --hook" "hook-prompt" "subagent-context"; do
  out="$(echo '{"prompt":"x"}' | KB_STATE_DIR="$TMPSTATE" KB_DSN="host=127.0.0.1 port=1 dbname=kb user=x password=y connect_timeout=1" "$KB" $c 2>&1)"; rc=$?
  [ $rc -eq 0 ] && printf '%s' "$out" | jq_ctx 2>/dev/null | grep -q "KB unavailable" && ok "DB down: '$c' warns, exit 0" || bad "DB down '$c' rc=$rc out=${out:0:200}"
done
[ -s "$TMPSTATE/hook-errors.log" ] && ok "DB down: hook-errors.log written" || bad "DB down: no error log"
# 6. inbox parse + store + hints (owner message with a secret; a stranger message must be ignored)
MSGID=7001   # fixed: ON CONFLICT dedupes, so the throw-away project holds exactly one row
PROMPT=$(python3 - "$MSGID" <<'PY'
import json, sys
m = sys.argv[1]
fake = 'Smoke' + 'Fake' + 'Val' + '9' * 6   # built at run time, never a literal in the repo
p = ('<channel source="plugin:telegram:telegram" chat_id="100200" message_id="%s" user="alice" user_id="100200" '
     'ts="2026-01-15T10:00:00.000Z">а мониторинг токен где лежит? password: %s</channel>\n'
     '<channel source="plugin:telegram:telegram" chat_id="1" message_id="%s1" user="x" user_id="999" ts="2026-01-15T10:00:00.000Z">чужое</channel>' % (m, fake, m))
print(json.dumps({"prompt": p}))
PY
)
out="$(printf '%s' "$PROMPT" | KB_INBOX_PROJECT=smoketest "$KB" hook-prompt 2>&1)"; rc=$?
{ [ $rc -eq 0 ] && printf '%s' "$out" | jq_ctx 2>/dev/null | grep -q "#$MON"; } && ok "hook-prompt prints hints incl. #$MON" || bad "hook-prompt rc=$rc out=${out:0:200}"
row="$("$KB" -p smoketest inbox -n 50 --full 2>&1 | grep "TG $MSGID " )"
[[ "$row" == *"[REDACTED]"* && "$row" != *"SmokeFakeVal"* ]] && ok "inbox row stored, secret redacted" || bad "inbox row: ${row:0:200}"
[ "$("$KB" -p smoketest inbox -n 50 | grep -c "TG ${MSGID}1 ")" = 0 ] && ok "stranger message not stored" || bad "stranger message stored"
"$KB" -p smoketest inbox mark $("$KB" -p smoketest inbox --unprocessed -n 200 | sed -n 's/^#\([0-9]*\) .*/\1/p') --note "smoke test" >/dev/null 2>&1
# 6b. channel parsing: text / voice / file, several tags in one prompt, redaction keeps prose, spool + watchdog
tagprompt() {   # tagprompt <msgid> <attrs> <text> ... (repeatable triples) -> hook JSON on stdout
  python3 - "$@" <<'PY'
import json, sys
a = sys.argv[1:]; tags = []
for i in range(0, len(a), 3):
    tags.append('<channel source="plugin:telegram:telegram" chat_id="100200" message_id="%s" user="alice" user_id="100200" '
                'ts="2026-01-15T10:00:00.000Z"%s>%s</channel>' % (a[i], (" " + a[i+1]) if a[i+1] else "", a[i+2]))
print(json.dumps({"prompt": "\n".join(tags)}))
PY
}
inbox_line() { "$KB" -p smoketest inbox -n 200 --full 2>&1 | grep "TG $1 "; }
P=$(tagprompt 7003 "" "как зайти на тестовый сервер" 7004 'attachment_kind="voice" attachment_file_id="AgAD1" attachment_mime="audio/ogg"' "(voice message)" \
    7005 'image_path="/tmp/x.jpg" attachment_kind="photo"' "смотри скрин" \
    7006 "" "пароль: используй openssl, а в файле -----BEGIN PRIVATE KEY----- только заголовок; risk-aaaaaaaaaaaaaaaaaaaaaa; пароль Hunter2024x; секрет=AbCd1234efgh; pass: x9\$kQ2zzz")
printf '%s' "$P" | KB_INBOX_PROJECT=smoketest "$KB" hook-prompt >/dev/null 2>&1
[[ "$(inbox_line 7003)" == *" text"* ]] && ok "multi-tag: text row" || bad "multi-tag text row: $(inbox_line 7003)"
[[ "$(inbox_line 7004)" == *" voice"* ]] && ok "multi-tag: voice row" || bad "multi-tag voice row: $(inbox_line 7004)"
[[ "$(inbox_line 7005)" == *" file"* ]] && ok "multi-tag: file row" || bad "multi-tag file row: $(inbox_line 7005)"
r6="$(inbox_line 7006)"
{ [[ "$r6" == *"используй openssl"* && "$r6" == *"-----BEGIN PRIVATE KEY----- только"* && "$r6" == *"risk-aaaa"* ]] \
  && [[ "$r6" != *Hunter2024x* && "$r6" != *AbCd1234efgh* && "$r6" != *x9\$kQ2zzz* ]]; } && ok "redaction: values hidden, prose kept" || bad "redaction: $r6"
# spool: DB down with an owner tag, then recovery replays it
SP="$(mktemp -d)"; P=$(tagprompt 7007 "" "сообщение при упавшей базе")
printf '%s' "$P" | KB_STATE_DIR="$SP" KB_INBOX_PROJECT=smoketest KB_DSN="host=127.0.0.1 port=1 dbname=kb user=x password=y connect_timeout=1" "$KB" hook-prompt >/dev/null 2>&1
grep -q 7007 "$SP/inbox-spool.jsonl" 2>/dev/null && ok "DB down: owner message spooled" || bad "DB down: not spooled"
echo '{corrupt' >> "$SP/inbox-spool.jsonl"
printf '%s' '{"prompt":"x"}' | KB_STATE_DIR="$SP" "$KB" hook-prompt >/dev/null 2>&1
{ [ -n "$(inbox_line 7007)" ] && [ ! -e "$SP/inbox-spool.jsonl" ] && grep -q corrupt "$SP/inbox-spool.jsonl.bad"; } \
  && ok "recovery: spool replayed, corrupt line quarantined" || bad "spool replay: $(ls $SP)"
# watchdog: hang after the archive commit -> row in DB; hang before it -> row in spool; both warn, exit 0
P=$(tagprompt 7008 "" "зависание в поиске")
out="$(printf '%s' "$P" | KB_HOOK_WATCHDOG=2 KB_TEST_HANG=search KB_STATE_DIR="$SP" KB_INBOX_PROJECT=smoketest "$KB" hook-prompt 2>&1)"; rc=$?
{ [ $rc -eq 0 ] && [[ "$out" == *"watchdog"* ]] && [ -n "$(inbox_line 7008)" ]; } && ok "watchdog (hang in search): warns, message archived" || bad "watchdog search rc=$rc ${out:0:150}"
P=$(tagprompt 7009 "" "зависание до записи")
out="$(printf '%s' "$P" | KB_HOOK_WATCHDOG=2 KB_TEST_HANG=inbox KB_STATE_DIR="$SP" KB_INBOX_PROJECT=smoketest "$KB" hook-prompt 2>&1)"; rc=$?
{ [ $rc -eq 0 ] && grep -q 7009 "$SP/inbox-spool.jsonl"; } && ok "watchdog (hang before archive): message spooled" || bad "watchdog inbox rc=$rc ${out:0:150}"
printf '%s' '{"prompt":"x"}' | KB_STATE_DIR="$SP" "$KB" hook-prompt >/dev/null 2>&1
[ -n "$(inbox_line 7009)" ] && ok "watchdog: spooled message replayed" || bad "watchdog replay"
rm -rf "$SP"
# oldest-first batches + metric (re-open the throw-away rows first: kb_app may update processed_at)
app_psql "UPDATE kb_inbox SET processed_at=NULL WHERE project='smoketest'" >/dev/null
out="$("$KB" -p smoketest inbox --unprocessed -n 2 2>&1)"; first=$(printf '%s' "$out" | head -1)
[[ "$first" == *"TG 70"* ]] && [[ "$out" == *"oldest of"* ]] && ok "inbox --unprocessed oldest-first with remaining count" || bad "inbox oldest-first: ${out:0:200}"
age="$("$KB" -p smoketest inbox --oldest-age 2>&1)"; [[ "$age" =~ ^[0-9.]+$ ]] && ok "inbox --oldest-age = $age d" || bad "oldest-age: $age"
IDS=$("$KB" -p smoketest inbox --unprocessed -n 500 | sed -n 's/^#\([0-9]*\) .*/\1/p' | tr '\n' ' ')
[ -z "$IDS" ] || "$KB" -p smoketest inbox mark $IDS --note "smoke test" >/dev/null 2>&1
# weekly-hygiene guard (enforced in the CLI) and approve rules
OWN=$(app_psql "select id from kb_entry where author='owner' and status='active' limit 1")
if [ -n "$OWN" ]; then
  out="$(KB_AUTHOR=weekly-hygiene "$KB" archive "$OWN" --note x 2>&1)"; [[ "$out" == *REFUSED* ]] && ok "weekly-hygiene cannot archive owner entry" || bad "hygiene archive: $out"
  out="$(KB_AUTHOR=weekly-hygiene "$KB" update "$OWN" --title y 2>&1)"; [[ "$out" == *REFUSED* ]] && ok "weekly-hygiene cannot update owner entry" || bad "hygiene update: $out"
  out="$(KB_AUTHOR=weekly-hygiene "$KB" supersede "$OWN" --body y --source "TG 1" 2>&1)"; [[ "$out" == *REFUSED* ]] && ok "weekly-hygiene cannot supersede owner entry" || bad "hygiene supersede: $out"
fi
out="$(KB_AUTHOR=weekly-hygiene "$KB" approve 1 --source "TG 1" 2>&1)"; [[ "$out" == *REFUSED* ]] && ok "weekly-hygiene cannot approve" || bad "hygiene approve: $out"
out="$("$KB" approve 1 2>&1)"; [[ "$out" == *"message ref"* ]] && ok "approve demands a message ref" || bad "approve without ref: $out"
out="$("$KB" verify 999999 2>&1)"; [[ "$out" == *"no such"* ]] && ok "verify of a missing id fails loudly" || bad "verify missing: $out"

# 7. history / --all / one active entry per key / quality and secret gates / approve
out="$("$KB" search --all "build server runners" 2>&1)"; [[ "$out" == *"[superseded]"* ]] && ok "search --all shows superseded rows" || bad "search --all: ${out:0:200}"
out="$("$KB" search "build server runners" 2>&1)"; [[ "$out" != *"[superseded]"* && "$out" == *"10 CI runners"* ]] && ok "plain search shows only the current rule" || bad "search current: ${out:0:200}"
out="$("$KB" history ci.build-server.runner-count 2>&1)"; [[ "$out" == *"[superseded]"* && "$out" == *"[active]"* && "$out" == *"superseded_by=#"* ]] && ok "history shows the chain" || bad "history: ${out:0:300}"
out="$("$KB" add --kind fact --key ci.build-server.runner-count --title "Another runner count" --body b --keywords "раннер" --area ci 2>&1)"; rc=$?
{ [ $rc = 2 ] && [[ "$out" == *"REFUSED"* ]]; } && ok "second active entry on one key refused" || bad "dup key rc=$rc: ${out:0:200}"
out="$("$KB" add --kind fact --key ci.build-server.cache --title "Zebra quokka marmot" --body b --keywords "раннер" --area ci 2>&1)"; [[ "$out" == *"added"* ]] && ok "add works" || bad "add: $out"
out="$("$KB" add --kind fact --key ci.no-more-runners --title "Verdict key" --body b --keywords "раннер" --area ci 2>&1)"; [[ "$out" == *"names a verdict"* ]] && ok "quality gate: verdict key refused" || bad "verdict gate: $out"
out="$("$KB" add --kind fact --key ci.x.y --title "Wrong area" --body b --keywords "раннер" --area nonsense 2>&1)"; [[ "$out" == *"--area must be"* ]] && ok "quality gate: area outside the vocabulary refused" || bad "area gate: $out"
out="$("$KB" add --kind fact --key ci.x.z --title "English keywords only" --body b --keywords "runner" --area ci 2>&1)"; [[ "$out" == *"KB_KEYWORDS_REQUIRE_REGEX"* ]] && ok "quality gate: keywords rule (configured regex) enforced" || bad "keywords gate: $out"
out="$(KB_KEYWORDS_REQUIRE_REGEX= "$KB" add --kind fact --key ci.x.z --title "English keywords only" --body b --keywords "runner" --area ci 2>&1)"; [[ "$out" == *"added"* ]] && ok "keywords rule off when the regex is empty" || bad "keywords off: $out"
out="$("$KB" add --kind fact --key sec.leak --title "Leaky" --body "token ghp_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" --keywords "токен" --area security 2>&1)"; [[ "$out" == *"secret gate"* ]] && ok "secret gate refuses a token-shaped value" || bad "secret gate: $out"
out="$("$KB" add --kind rule --key owner.claim.x --title "Claims to be the owner" --body b --keywords "правило" --area people --author owner 2>&1)"; [[ "$out" == *"(proposed)"* ]] && ok "owner entry without a source becomes a proposal" || bad "owner proposal: $out"
PID=$("$KB" list --status proposed | sed -n 's/^#\([0-9]*\).*/\1/p' | head -1)
out="$("$KB" approve "$PID" --source "MSG 4242" 2>&1)"; [[ "$out" == *"-> active"* ]] && ok "approve with a message ref (default KB_REF_REGEX)" || bad "approve: $out"
out="$("$KB" verify "$(entry_id net.office.vpn-endpoint)" 2>&1)"; [[ "$out" == *"verified"* && "$out" == *"next review"* ]] && ok "verify pushes the review date" || bad "verify: $out"
# configuration: env file, project map, owner ids
mkdir -p "$TMPSTATE/proj"
out="$(cd "$TMPSTATE/proj" && env -u KB_PROJECT KB_PROJECT_MAP="$TMPSTATE/proj=mapped" "$KB" core 2>&1 | head -1)"; [[ "$out" == "KB (mapped, "* ]] && ok "KB_PROJECT_MAP selects the project by directory" || bad "project map: $out"
printf 'KB_DEFAULT_PROJECT="fromfile"   # comment\nexport KB_CORE_CAP=1234\n' > "$TMPSTATE/kb.env"
out="$(cd "$TMPSTATE" && env -u KB_PROJECT KB_ENV_FILE="$TMPSTATE/kb.env" "$KB" core 2>&1 | head -1)"; [[ "$out" == "KB (fromfile, "* ]] && ok "kb.env is read by the CLI" || bad "env file: $out"
out="$(cd "$TMPSTATE" && KB_DEFAULT_PROJECT=fromenv env -u KB_PROJECT KB_ENV_FILE="$TMPSTATE/kb.env" "$KB" core 2>&1 | head -1)"; [[ "$out" == "KB (fromenv, "* ]] && ok "the real environment wins over kb.env" || bad "env wins: $out"
P=$(tagprompt 7010 "" "сообщение от неизвестного владельца")
printf '%s' "$P" | KB_OWNER_IDS= KB_INBOX_PROJECT=smoketest "$KB" hook-prompt >/dev/null 2>&1
[ -z "$(inbox_line 7010)" ] && ok "KB_OWNER_IDS empty: inbox archive is off" || bad "inbox stored without owner ids"
# 8. review queue + garden are report-only
check "review-queue runs" "$KB" review-queue
if [ -n "${KB_SMOKE_ADMIN:-1}" ]; then out="$(KB_ADMIN=1 "$KB" garden 2>&1)"; [[ "$out" == *"REVIEW DUE"* ]] && ok "garden report" || bad "garden: ${out:0:200}"; fi
# 9. runtime role cannot delete
if [ -f "$KB_APP_PGPASS" ]; then
  out="$(app_psql "DELETE FROM kb_entry WHERE id=-1")"
  [[ "$out" == *"permission denied"* ]] && ok "kb_app cannot DELETE" || bad "kb_app delete not denied: ${out:0:200}"
  for q in "UPDATE kb_event SET note='x' WHERE id=-1" "UPDATE kb_entry SET author='x' WHERE id=-1" "UPDATE kb_inbox SET text='x' WHERE id=-1" "UPDATE kb_entry SET project='x' WHERE id=-1"; do
    out="$(app_psql "$q")"
    [[ "$out" == *"permission denied"* ]] && ok "kb_app denied: ${q:0:40}" || bad "kb_app allowed: $q -> ${out:0:100}"
  done
fi
# 10. documents: read-only checks here; the full write tests are tests/doc.sh
check "doc list runs" "$KB" doc list
check "search with the docs section runs" "$KB" search vault cli
if [ -f "$KB_APP_PGPASS" ]; then
  for q in "DELETE FROM kb_doc WHERE id=-1" "UPDATE kb_doc_version SET body='x' WHERE doc_id=-1" "UPDATE kb_doc SET slug='x' WHERE id=-1"; do
    out="$(app_psql "$q")"
    [[ "$out" == *"permission denied"* ]] && ok "kb_app denied: ${q:0:40}" || bad "kb_app allowed: $q -> ${out:0:100}"
  done
fi
echo; [ $fail -eq 0 ] && echo "SMOKE PASSED" || echo "SMOKE FAILED"
exit $fail
