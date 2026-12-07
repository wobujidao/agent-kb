#!/usr/bin/env bash
# kb restore drill. Schedule weekly (see README). A backup you never restored is a hope, not a backup.
# Fetches the NEWEST complete set (from the sftp remote when KB_BACKUP_SFTP_HOST is set, else from KB_BACKUP_DIR),
# verifies SHA256SUMS, restores kb.dump into a scratch database kb_restore_test in the live container, recomputes the
# counts manifest and compares it with the set's counts.txt (taken in the dump's own snapshot, so it must match
# exactly), checks embeddings, runs a real `kb search` against the restored DB, then drops it.
# Status: $KB_STATUS_DIR/drill.status "<epoch> ok|fail <detail>" (+ drill.last_ok).
set -Eeuo pipefail
umask 077
source "$(dirname "$(readlink -f "$0")")/lib.sh"

TESTDB=kb_restore_test
STEP=init
tmp=$(mktemp -d "${TMPDIR:-/tmp}/kb-drill.XXXXXX")
cleanup() {
  kb_psql postgres -c "DROP DATABASE IF EXISTS $TESTDB WITH (FORCE)" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
on_err() { local rc=$?; [[ $BASHPID == "$$" ]] || return "$rc"; trap - ERR; write_status drill fail "step=$STEP rc=$rc ${SETNAME:-}"; echo "kb restore drill FAILED at $STEP (rc=$rc)" >&2; cleanup; exit "$rc"; }
trap on_err ERR
trap cleanup EXIT

exec 9>"$REMOTE_LOCK"
STEP=lock; flock -w 900 9

STEP=list
if [[ -n $REMOTE_HOST ]]; then
  SETNAME=$(retry 3 remote_sftp "ls -1 $REMOTE_BASE" | sed -n "s|^$REMOTE_BASE/||p" | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{4}$' | sort | tail -1)
else
  SETNAME=$(find "$KB_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??T????' -printf '%f\n' | sort | tail -1)
fi
[[ -n $SETNAME ]]
age_h=$(( ($(date +%s) - $(date -d "${SETNAME%T*} ${SETNAME:11:2}:${SETNAME:13:2}" +%s)) / 3600 ))

STEP=fetch
if [[ -n $REMOTE_HOST ]]; then
  retry 3 remote_sftp "get $REMOTE_BASE/$SETNAME/globals.sql $tmp/globals.sql
get $REMOTE_BASE/$SETNAME/kb.dump $tmp/kb.dump
get $REMOTE_BASE/$SETNAME/counts.txt $tmp/counts.txt
get $REMOTE_BASE/$SETNAME/SHA256SUMS $tmp/SHA256SUMS" >/dev/null
else
  cp "$KB_BACKUP_DIR/$SETNAME"/{globals.sql,kb.dump,counts.txt,SHA256SUMS} "$tmp/"
fi
exec 9>&-     # the remote is no longer needed

STEP=sha256
(cd "$tmp" && sha256sum --quiet -c SHA256SUMS)
grep -q "CREATE ROLE $KB_DB_ADMIN_USER;" "$tmp/globals.sql"

STEP=restore
kb_psql postgres -c "DROP DATABASE IF EXISTS $TESTDB WITH (FORCE)" >/dev/null
kb_psql postgres -c "CREATE DATABASE $TESTDB OWNER $KB_DB_ADMIN_USER" >/dev/null
docker exec -i "$KB_CONTAINER" pg_restore -U "$KB_DB_ADMIN_USER" -d "$TESTDB" --exit-on-error < "$tmp/kb.dump"

STEP=counts
kb_psql "$TESTDB" -c "$COUNTS_SQL" > "$tmp/counts.restored"
if ! diff -u "$tmp/counts.txt" "$tmp/counts.restored" > "$tmp/counts.diff"; then
  cat "$tmp/counts.diff" >&2; false
fi
emb=$(awk '$1=="metric" && $2=="embeddings_nonnull" {print $4}' "$tmp/counts.restored")
entries=$(awk '$1=="rows" && $2=="kb_entry" {s+=$4} END {print s+0}' "$tmp/counts.restored")

STEP=embeddings
(( emb > 0 ))
dim=$(kb_psql "$TESTDB" -c "SELECT vector_dims(embedding) FROM kb_entry WHERE embedding IS NOT NULL LIMIT 1")
(( dim > 0 ))

STEP=search
# Expect the canary sentinel entry (looked up by topic key, so a supersede does not break the drill).
want=$(kb_psql "$TESTDB" -c "SELECT id FROM kb_entry WHERE topic_key='$KB_CANARY_KEY' AND status='active' ORDER BY id DESC LIMIT 1")
[[ -n $want ]]
pw=$(cat "$KB_ADMIN_PGPASS")
out=$(KB_PROJECT=$KB_PROJECT KB_NO_HITS=1 KB_DSN="host=$KB_DB_HOST port=$KB_DB_PORT dbname=$TESTDB user=$KB_DB_ADMIN_USER password=$pw connect_timeout=5" \
      "$KB_BIN" search $KB_CANARY_QUERY 2>&1)
unset pw
grep -q "#$want " <<<"$out" || { echo "$out" >&2; false; }

STEP=drop
kb_psql postgres -c "DROP DATABASE $TESTDB WITH (FORCE)" >/dev/null

write_status drill ok "set=$SETNAME set_age=${age_h}h entries=$entries embeddings=$emb dim=$dim search=#$want counts=identical"
cat "$STATUS_DIR/drill.status"
