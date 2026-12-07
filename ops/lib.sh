# shellcheck shell=bash
# Shared helpers for the kb ops scripts (backup.sh, restore-drill.sh, canary.sh, nightly.sh, weekly-hygiene.sh,
# container.sh). Source it; do not run it. Configuration: environment variables, optionally from
# $KB_CONFIG_DIR/kb.env (see kb.env.example); a variable already in the environment wins over the file.

export PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH   # cron: uv (runs bin/kb) lives in ~/.local/bin

KB_CONFIG_DIR=${KB_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/kb}

# kb_load_env <file>: KEY=VALUE lines, optional quotes; `~` and $HOME / ${HOME} are expanded; existing env wins.
kb_load_env() {
  local f=$1 line k v
  [[ -r $f ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line#"${line%%[![:space:]]*}"}
    [[ -z $line || $line == \#* ]] && continue
    line=${line#export }
    [[ $line == *=* ]] || continue
    k=${line%%=*}; v=${line#*=}; k=${k//[[:space:]]/}
    [[ $k =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    [[ -n ${!k+x} ]] && continue
    if [[ $v == \"*\"* ]]; then v=${v:1}; v=${v%%\"*}
    elif [[ $v == \'*\'* ]]; then v=${v:1}; v=${v%%\'*}
    else v=${v%% \#*}; v=${v%"${v##*[![:space:]]}"}; fi
    v=${v//\$\{HOME\}/$HOME}; v=${v//\$HOME/$HOME}; [[ $v == "~"* ]] && v=$HOME${v:1}
    export "$k=$v"
  done < "$f"
}
kb_load_env "${KB_ENV_FILE:-$KB_CONFIG_DIR/kb.env}"

KB_HOME=${KB_HOME:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}
KB_BIN=${KB_BIN:-$KB_HOME/bin/kb}
export KB_HOME
KB_CONTAINER=${KB_CONTAINER:-kb-postgres}
KB_DB_HOST=${KB_DB_HOST:-127.0.0.1}
KB_DB_PORT=${KB_DB_PORT:-5439}
KB_DB_NAME=${KB_DB_NAME:-kb}
KB_DB_ADMIN_USER=${KB_DB_ADMIN_USER:-kb}
KB_ADMIN_PGPASS=${KB_ADMIN_PGPASS:-$KB_CONFIG_DIR/pgpass}
KB_APP_PGPASS=${KB_APP_PGPASS:-$KB_CONFIG_DIR/app.pgpass}
KB_PROJECT=${KB_PROJECT:-global}
KB_STATE_DIR=${KB_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/kb}
KB_EXPORT_DIR=${KB_EXPORT_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/kb/export}
KB_BACKUP_DIR=${KB_BACKUP_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/kb/backups}
export KB_STATE_DIR KB_EXPORT_DIR KB_DB_HOST KB_DB_PORT KB_DB_NAME KB_DB_ADMIN_USER KB_ADMIN_PGPASS KB_APP_PGPASS

# Status files "<epoch> ok|fail <detail>": one per job, for monitoring (Zabbix, a cron check, anything that reads files).
# Put KB_STATUS_DIR somewhere a monitoring agent can read (it usually cannot enter $HOME), e.g. /var/lib/kb-monitor.
STATE_DIR=$KB_STATE_DIR
STATUS_DIR=${KB_STATUS_DIR:-$STATE_DIR/status}

# Optional off-host backup target (sftp). Empty KB_BACKUP_SFTP_HOST = local backups only.
REMOTE_HOST=${KB_BACKUP_SFTP_HOST:-}
REMOTE_PORT=${KB_BACKUP_SFTP_PORT:-22}
REMOTE_USER=${KB_BACKUP_SFTP_USER:-kb-backup}
REMOTE_KEY=${KB_BACKUP_SFTP_KEY:-$HOME/.ssh/kb_backup}
REMOTE_BASE=${KB_BACKUP_SFTP_BASE:-/kb-backup/sets}
REMOTE_LOCK=$STATE_DIR/remote.lock    # backup.sh and restore-drill.sh never talk to the remote at the same time

# Canary / drill sentinel: an ordinary active entry that a known query must find (see README, "Canary").
KB_CANARY_KEY=${KB_CANARY_KEY:-kb.canary.sentinel}
KB_CANARY_QUERY=${KB_CANARY_QUERY:-kb canary sentinel}

mkdir -p "$STATE_DIR" "$STATUS_DIR"

# write_status <name> ok|fail <detail...>  -> "<epoch> ok|fail <detail>" atomically; ok also stamps <name>.last_ok
write_status() {
  local name=$1 res=$2; shift 2
  local now; now=$(date +%s); local um; um=$(umask); umask 022
  local detail; detail=$(printf '%s' "$*" | tr '\n' ' ' | cut -c1-400)
  printf '%s %s %s\n' "$now" "$res" "$detail" > "$STATUS_DIR/.$name.status.tmp"
  mv -f "$STATUS_DIR/.$name.status.tmp" "$STATUS_DIR/$name.status"
  if [[ $res == ok ]]; then
    echo "$now" > "$STATUS_DIR/.$name.last_ok.tmp" && mv -f "$STATUS_DIR/.$name.last_ok.tmp" "$STATUS_DIR/$name.last_ok"
  fi
  umask "$um"
  if [[ $STATUS_DIR != "$STATE_DIR" ]]; then [[ -L $STATE_DIR/$name.status ]] || ln -sfn "$STATUS_DIR/$name.status" "$STATE_DIR/$name.status"; fi
}

# psql as superuser inside the container (local socket, trust): kb_psql <db> [psql args...]
kb_psql() { local db=$1; shift; docker exec -i -e PGOPTIONS='-c client_min_messages=warning' "$KB_CONTAINER" psql -U "$KB_DB_ADMIN_USER" -d "$db" -qAtX -v ON_ERROR_STOP=1 "$@"; }

# One statement that prints the counts manifest (rows per table per project + key metrics), sorted.
# Works on any schema version: tables are discovered, `project` column used when present.
COUNTS_SQL=$(cat <<'SQL'
WITH t AS (
  SELECT c.relname AS tbl,
         EXISTS (SELECT 1 FROM information_schema.columns ic
                 WHERE ic.table_schema='public' AND ic.table_name=c.relname AND ic.column_name='project') AS has_project
  FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relkind IN ('r','p')
), q AS (
  SELECT 'rows '||t.tbl AS label,
         CASE WHEN t.has_project THEN format('select project as k, count(*) as c from public.%I group by project', t.tbl)
              ELSE format('select ''*'' as k, count(*) as c from public.%I', t.tbl) END AS sql
  FROM t
  UNION ALL SELECT 'metric active_entries', 'select project as k, count(*) as c from public.kb_entry where status=''active'' group by project'
  UNION ALL SELECT 'metric embeddings_nonnull', 'select ''*'' as k, count(*) as c from public.kb_entry where embedding is not null'
  UNION ALL SELECT 'metric active_embeddings_null', 'select ''*'' as k, count(*) as c from public.kb_entry where status=''active'' and embedding is null'
  UNION ALL SELECT 'metric inbox_rows', CASE WHEN to_regclass('public.kb_inbox') IS NULL THEN 'select ''*'' as k, 0 as c'
                                             ELSE 'select ''*'' as k, count(*) as c from public.kb_inbox' END
)
SELECT q.label||' '||x.k||' '||x.c
FROM q, LATERAL xmltable('/table/row' PASSING query_to_xml(q.sql, false, false, '')
                         COLUMNS k text PATH 'k', c bigint PATH 'c') x
ORDER BY 1;
SQL
)

# remote_sftp "<commands, one per line>": sftp batch to the backup target. -b aborts on the first failed command
# (prefix a command with '-' to tolerate its failure). Commands are an argument so retry can replay them.
remote_sftp() {
  printf '%s\n' "$1" | sftp -q -b - -P "$REMOTE_PORT" -i "$REMOTE_KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=15 \
       -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$REMOTE_USER@$REMOTE_HOST" 2> >(grep -v -iE 'post-quantum|store now|openssh.com/pq' >&2 || true)
}

# retry <n> <cmd...>: some sftp servers (e.g. NAS appliances) fail transiently; replay with a growing pause
retry() {
  local n=$1 i; shift
  for ((i = 1; i <= n; i++)); do
    "$@" && return 0
    ((i < n)) && sleep $((10 * i))
  done
  return 1
}
