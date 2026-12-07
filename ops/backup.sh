#!/usr/bin/env bash
# kb backup. Schedule it every few hours (see README, e.g. cron 0 2,8,14,20 * * *).
# One consistent snapshot: globals + pg_dump -Fc + counts.txt (taken inside the SAME exported snapshot as the dump,
# so the restore drill can compare exactly) + SHA256SUMS -> $KB_BACKUP_DIR/<YYYY-mm-ddTHHMM>/ and, when
# KB_BACKUP_SFTP_HOST is set, over sftp to $KB_BACKUP_SFTP_BASE/<set>/ on the remote (uploaded as <set>.partial,
# renamed when complete). Retention: local KB_BACKUP_LOCAL_DAYS (7); remote: every set for KB_BACKUP_REMOTE_DAYS
# (30) days plus the first set of each month for KB_BACKUP_REMOTE_MONTHS (12) months. Make the remote side immutable
# (snapshots / object lock) if you want a prune here to be unable to destroy history.
# Status: $KB_STATUS_DIR/backup.status "<epoch> ok|fail <detail>" (+ backup.last_ok).
set -Eeuo pipefail
umask 077
source "$(dirname "$(readlink -f "$0")")/lib.sh"

BK=$KB_BACKUP_DIR
LOCAL_DAYS=${KB_BACKUP_LOCAL_DAYS:-7}; REMOTE_DAYS=${KB_BACKUP_REMOTE_DAYS:-30}; REMOTE_MONTHS=${KB_BACKUP_REMOTE_MONTHS:-12}
STEP=init
on_err() { local rc=$?; [[ $BASHPID == "$$" ]] || return "$rc"; trap - ERR; write_status backup fail "step=$STEP rc=$rc"; echo "kb backup FAILED at $STEP (rc=$rc)" >&2; exit "$rc"; }
trap on_err ERR

exec 9>"$REMOTE_LOCK"
STEP=lock; flock -w 900 9

ts=$(date +%Y-%m-%dT%H%M)
dir=$BK/$ts
mkdir -p "$dir"

STEP=globals
docker exec "$KB_CONTAINER" pg_dumpall -U "$KB_DB_ADMIN_USER" --globals-only > "$dir/globals.sql"
grep -q "CREATE ROLE $KB_DB_ADMIN_USER;" "$dir/globals.sql"

STEP=snapshot
# Hold a REPEATABLE READ transaction open, export its snapshot, dump with it, count inside it.
coproc PSQL { docker exec -i "$KB_CONTAINER" psql -U "$KB_DB_ADMIN_USER" -d "$KB_DB_NAME" -qAtX -v ON_ERROR_STOP=1; }
echo "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY; SELECT pg_export_snapshot();" >&"${PSQL[1]}"
read -r -t 30 snap <&"${PSQL[0]}"
[[ $snap =~ ^[0-9A-F-]+$ ]]

STEP=pg_dump
docker exec "$KB_CONTAINER" pg_dump -U "$KB_DB_ADMIN_USER" -d "$KB_DB_NAME" -Fc --snapshot="$snap" > "$dir/kb.dump"

STEP=counts
{ printf '%s\n' "$COUNTS_SQL"; echo "SELECT '__END__';"; } >&"${PSQL[1]}"
: > "$dir/counts.txt"
while read -r -t 60 line <&"${PSQL[0]}"; do
  [[ $line == __END__ ]] && break
  echo "$line" >> "$dir/counts.txt"
done
[[ $line == __END__ ]]
echo "COMMIT;" >&"${PSQL[1]}"
eval "exec ${PSQL[1]}>&-"
wait "$PSQL_PID" 2>/dev/null || true
grep -q '^rows kb_entry ' "$dir/counts.txt"

STEP=verify-dump
docker exec -i "$KB_CONTAINER" pg_restore --list < "$dir/kb.dump" | grep -q 'TABLE DATA public kb_entry'

STEP=sha256
(cd "$dir" && sha256sum globals.sql kb.dump counts.txt > SHA256SUMS)

if [[ -n $REMOTE_HOST ]]; then
  STEP=remote-upload
  upload_set() {
    remote_sftp "-rm $REMOTE_BASE/$ts.partial/*
-rmdir $REMOTE_BASE/$ts.partial" >/dev/null 2>&1 || true     # leftovers of a failed earlier attempt
    remote_sftp "-mkdir $REMOTE_BASE
mkdir $REMOTE_BASE/$ts.partial
put $dir/globals.sql $REMOTE_BASE/$ts.partial/globals.sql
put $dir/kb.dump $REMOTE_BASE/$ts.partial/kb.dump
put $dir/counts.txt $REMOTE_BASE/$ts.partial/counts.txt
put $dir/SHA256SUMS $REMOTE_BASE/$ts.partial/SHA256SUMS
rename $REMOTE_BASE/$ts.partial $REMOTE_BASE/$ts" >/dev/null 2> >(grep -v "mkdir \"$REMOTE_BASE\": Failure" >&2 || true)
  }
  retry 3 upload_set

  STEP=remote-verify
  remote=$(retry 3 remote_sftp "ls -l $REMOTE_BASE/$ts")
  for f in globals.sql kb.dump counts.txt SHA256SUMS; do
    sz=$(stat -c %s "$dir/$f")
    awk -v f="$f" -v s="$sz" '($NF == f || $NF ~ ("/" f "$")) && $5 == s {ok=1} END {exit !ok}' <<<"$remote"
  done

  STEP=remote-prune
  listing=$(retry 3 remote_sftp "ls -1 $REMOTE_BASE" | sed -n "s|^$REMOTE_BASE/||p")
  now=$(date +%s); keep_all_after=$(date -d "$REMOTE_DAYS days ago" +%s); month_floor=$(date -d "$(date +%Y-%m-01) -$REMOTE_MONTHS months" +%Y-%m)
  declare -A first_of_month=()
  while read -r n; do
    [[ $n =~ ^([0-9]{4}-[0-9]{2})-[0-9]{2}T[0-9]{4}$ ]] || continue
    m=${BASH_REMATCH[1]}
    [[ -z ${first_of_month[$m]:-} || $n < ${first_of_month[$m]} ]] && first_of_month[$m]=$n
  done <<<"$listing"
  prune_cmds=""; pruned=0
  while read -r n; do
    [[ -n $n ]] || continue
    if [[ $n =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})T([0-9]{2})([0-9]{2})(\.partial)?$ ]]; then
      m=${n:0:7}
      t=$(date -d "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}:${BASH_REMATCH[3]}" +%s)
      if [[ -n ${BASH_REMATCH[4]} ]]; then
        (( now - t > 86400 )) || continue                              # a partial from a crashed run, >1 d old
      else
        (( t >= keep_all_after )) && continue                          # everything newer than KB_BACKUP_REMOTE_DAYS
        [[ ${first_of_month[$m]} == "$n" && ! $m < $month_floor ]] && continue   # monthly keeper
      fi
      prune_cmds+="-rm $REMOTE_BASE/$n/*"$'\n'"rmdir $REMOTE_BASE/$n"$'\n'; pruned=$((pruned + 1))
    fi
  done <<<"$listing"
  [[ -z $prune_cmds ]] || retry 3 remote_sftp "$prune_cmds" >/dev/null
  remote_sets=$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{4}$' <<<"$listing" || true)
else
  remote_sets=0; pruned=0
fi

STEP=local-prune
find "$BK" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??T????' -mtime +"$LOCAL_DAYS" -exec rm -rf {} +
find "$BK" -mindepth 1 -maxdepth 1 -type f -name 'kb-pre-recreate-*.dump' -mtime +14 -delete   # dumps made by container.sh

entries=$(awk '$1=="rows" && $2=="kb_entry" {s+=$4} END {print s+0}' "$dir/counts.txt")
write_status backup ok "set=$ts dump=$(stat -c %s "$dir/kb.dump")B entries=$entries remote=${REMOTE_HOST:-none} remote_sets=$((remote_sets - pruned)) pruned=$pruned"
cat "$STATUS_DIR/backup.status"
