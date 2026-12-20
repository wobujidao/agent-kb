#!/usr/bin/env bash
# kb canary. Schedule hourly. Checks (read-only, except the backfill in 3) of the live path the session hooks depend on:
#   1. DB reachable as the runtime role kb_app (admin role if kb_app is not set up yet)
#   2. kb-embed /health answers
#   3. active entries with NULL embedding = 0 (entries saved while kb-embed was slow or down are backfilled first)
#   4. `kb hint "$KB_CANARY_QUERY"` returns the sentinel entry (topic key $KB_CANARY_KEY; add it once, see README)
#   5. $KB_STATE_DIR/hook-errors.log: no new errors since the previous run; fewer than 3 "kb-embed down" lines (slow under load)
# Writes $KB_STATUS_DIR/canary.status "<epoch> ok|fail <detail>", canary.fails (consecutive failed runs; alert at
# >= 2), db.size (bytes of the database), inbox.unprocessed and inbox.oldest_age_days (owner inbox backlog).
set -uo pipefail
umask 077
source "$(dirname "$(readlink -f "$0")")/lib.sh"

export KB_NO_HITS=1 KB_PROJECT   # no hit inflation; cron cwd is $HOME, not the project
ERRLOG=$STATE_DIR/hook-errors.log
SEEN=$STATE_DIR/canary.hook-errors.seen
EMBED_BASE=${KB_EMBED_URL:-http://127.0.0.1:8411/embed}; EMBED_URL=${KB_EMBED_HEALTH_URL:-${EMBED_BASE%/embed}/health}
problems=()

if [[ -r $KB_APP_PGPASS ]]; then role=kb_app; pwf=$KB_APP_PGPASS; else role=$KB_DB_ADMIN_USER; pwf=$KB_ADMIN_PGPASS; fi

# 1. DB as kb_app
q="SELECT current_user, pg_database_size(current_database()), (SELECT count(*) FROM kb_entry WHERE status='active' AND embedding IS NULL),
          (SELECT count(*) FROM kb_inbox WHERE processed_at IS NULL),
          (SELECT coalesce(floor(extract(epoch FROM now() - min(received_at)) / 86400)::int, 0) FROM kb_inbox WHERE processed_at IS NULL),
          (SELECT max(id) FROM kb_entry WHERE topic_key='$KB_CANARY_KEY' AND status='active')"
if out=$(PGPASSWORD=$(cat "$pwf") timeout 20 psql "host=$KB_DB_HOST port=$KB_DB_PORT dbname=$KB_DB_NAME user=$role connect_timeout=5" \
         -AtX -F ' ' -c "$q" 2>&1); then
  read -r who dbsize nullemb inbox_n inbox_days want <<<"$out"
  [[ $who == "$role" ]] || problems+=("db: connected as '$who' not $role")
  # metrics for Zabbix (inbox.*: ALL projects together, canary is the only writer; per-project <p>.inbox.* come from weekly-hygiene.sh)
  for m in "db.size $dbsize" "inbox.unprocessed $inbox_n" "inbox.oldest_age_days $inbox_days"; do
    set -- $m; ( umask 022; echo "$2" > "$STATUS_DIR/.$1.tmp" && mv -f "$STATUS_DIR/.$1.tmp" "$STATUS_DIR/$1" )
  done
  # 3. embeddings
  if (( nullemb > 0 )); then   # the recount decides, not the exit code: embed-missing also covers documents
    timeout 120 "$KB_BIN" embed-missing >/dev/null 2>&1 || true
    nullemb=$(PGPASSWORD=$(cat "$pwf") timeout 20 psql "host=$KB_DB_HOST port=$KB_DB_PORT dbname=$KB_DB_NAME user=$role connect_timeout=5" \
              -AtX -c "SELECT count(*) FROM kb_entry WHERE status='active' AND embedding IS NULL" 2>/dev/null) || nullemb="unknown number of"
  fi
  [[ $nullemb == 0 ]] || problems+=("embeddings: $nullemb active entries with NULL embedding")
else
  problems+=("db($role): $(tail -1 <<<"$out" | cut -c1-120)")
  want=""
fi
[[ -n ${want:-} ]] || problems+=("canary: no active entry with topic key $KB_CANARY_KEY (add the sentinel, see README)")

# 2. kb-embed
if ! h=$(curl -fsS -m 10 "$EMBED_URL" 2>&1) || ! grep -q '"dim"' <<<"$h"; then
  problems+=("kb-embed: /health failed ($(cut -c1-80 <<<"$h"))")
fi

# 4. kb hint end-to-end (embedder + DB + ranking, as the prompt hook sees it)
hint=$(timeout 30 "$KB_BIN" hint "$KB_CANARY_QUERY" 2>&1) || true
if [[ -n ${want:-} ]]; then grep -q "#$want " <<<"$hint" || problems+=("hint: #$want missing ($(head -1 <<<"$hint" | cut -c1-100))"); fi
grep -q 'semantic search off' <<<"$hint" && problems+=("hint: semantic search off")

# 5. hook errors since the last run
cur_lines=0; [[ -f $ERRLOG ]] && cur_lines=$(wc -l < "$ERRLOG")
seen=$(cat "$SEEN" 2>/dev/null || echo "$cur_lines")
(( cur_lines < seen )) && seen=0                      # log was rotated/truncated
if (( cur_lines > seen )); then
  # One hook that gave up waiting for a vector only lost semantic hints for one message: that is load, not an outage
  # (a dead kb-embed fails checks 2 and 4). Alert on 3+ such lines per run, and on any other error at once.
  new=$(tail -n +$((seen + 1)) "$ERRLOG")
  slow=$(grep -c 'kb-embed down: semantic search off' <<<"$new"); other=$(grep -v 'kb-embed down: semantic search off' <<<"$new")
  [[ -z $other ]] || problems+=("hook-errors.log: $(wc -l <<<"$other") new error(s), last: $(tail -1 <<<"$other" | cut -c1-120)")
  (( slow < 3 )) || problems+=("kb-embed too slow for hooks: $slow message(s) without semantic hints since the last run")
fi
echo "$cur_lines" > "$SEEN"

# result
fails=$(cat "$STATUS_DIR/canary.fails" 2>/dev/null || echo 0)
if ((${#problems[@]} == 0)); then
  fails=0
  write_status canary ok "role=$role db=${dbsize:-?}B hint=#${want:-?} embed=ok"
else
  fails=$((fails + 1))
  write_status canary fail "fails_in_row=$fails; $(IFS=';'; echo "${problems[*]}")"
fi
( umask 022; echo "$fails" > "$STATUS_DIR/.canary.fails.tmp" && mv -f "$STATUS_DIR/.canary.fails.tmp" "$STATUS_DIR/canary.fails" )
cat "$STATUS_DIR/canary.status"
((${#problems[@]} == 0))
