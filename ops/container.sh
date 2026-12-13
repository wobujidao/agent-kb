#!/usr/bin/env bash
# kb Postgres container definition. This file IS the source of truth for how the container is run.
#   ops/container.sh            -> create the container (first install), or re-create it: dump, stop + rename the old
#                                  one, run the new one, wait until healthy, remove the old one (rollback on failure)
#   ops/container.sh --print    -> only print the docker run command
# Data lives in the named volume (survives re-creation). The admin password file ($KB_ADMIN_PGPASS, 0600) is
# generated on first run if it does not exist and bind-mounted read-only as the postgres secret; keep your master copy
# in your secret manager. Downtime of a re-creation: the time between stop and pg_isready of the new container.
# Config (see kb.env.example): KB_CONTAINER, KB_IMAGE, KB_VOLUME, KB_DB_PORT, KB_DB_NAME, KB_DB_ADMIN_USER,
# KB_CONTAINER_MEMORY, KB_ADMIN_PGPASS, KB_BACKUP_DIR.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/lib.sh"

NAME=$KB_CONTAINER
IMAGE=${KB_IMAGE:-pgvector/pgvector:pg18}     # a LOCAL tag is used as is; an upgrade is a separate, deliberate decision
VOLUME=${KB_VOLUME:-kb-pgdata}
MEMORY=${KB_CONTAINER_MEMORY:-768m}
DUMPDIR=$KB_BACKUP_DIR

RUN=(docker run -d --name "$NAME"
  --restart unless-stopped
  --memory "$MEMORY"
  --log-driver json-file --log-opt max-size=10m --log-opt max-file=3
  -p "127.0.0.1:$KB_DB_PORT:5432"
  -v "$VOLUME":/var/lib/postgresql
  -v "$KB_ADMIN_PGPASS":/run/secrets/kb_pw:ro
  -e POSTGRES_USER="$KB_DB_ADMIN_USER" -e POSTGRES_DB="$KB_DB_NAME" -e POSTGRES_PASSWORD_FILE=/run/secrets/kb_pw
  --label app=kb --label purpose=agent-knowledge-db
  "$IMAGE")

if [[ "${1:-}" == "--print" ]]; then printf '%q ' "${RUN[@]}"; echo; exit 0; fi

if [[ ! -s $KB_ADMIN_PGPASS ]]; then
  mkdir -p "$(dirname "$KB_ADMIN_PGPASS")"
  ( umask 077; head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32 > "$KB_ADMIN_PGPASS"; echo >> "$KB_ADMIN_PGPASS" )
  chmod 600 "$KB_ADMIN_PGPASS"
  echo "generated $KB_ADMIN_PGPASS (0600): store a copy in your secret manager"
fi

wait_ready() {
  # over TCP on purpose: on first install the image runs a temporary init server that listens on the unix socket only
  # and is then restarted; a socket check passes too early and the next connection is dropped
  for _ in $(seq 1 120); do
    docker exec "$NAME" pg_isready -h 127.0.0.1 -U "$KB_DB_ADMIN_USER" -d "$KB_DB_NAME" -q 2>/dev/null && return 0
    sleep 0.5
  done
  return 1
}

if ! docker inspect "$NAME" >/dev/null 2>&1; then      # first install: nothing to replace
  "${RUN[@]}" >/dev/null
  wait_ready || { docker logs --tail 30 "$NAME" >&2; echo "new container did not become ready" >&2; exit 1; }
  echo "created $NAME ($IMAGE) on 127.0.0.1:$KB_DB_PORT, volume $VOLUME; next: $KB_BIN migrate"
  exit 0
fi

mkdir -p "$DUMPDIR"
ts=$(date +%Y-%m-%dT%H%M)
dump="$DUMPDIR/kb-pre-recreate-$ts.dump"
docker exec "$NAME" pg_dump -U "$KB_DB_ADMIN_USER" -d "$KB_DB_NAME" -Fc > "$dump"
[[ -s "$dump" ]] || { echo "dump empty, abort" >&2; exit 1; }
echo "dump: $dump ($(stat -c %s "$dump") bytes)"

old="$NAME-replaced-$ts"
t0=$(date +%s.%N)
docker stop -t 30 "$NAME" >/dev/null
docker rename "$NAME" "$old"
if "${RUN[@]}" >/dev/null && wait_ready; then
  t1=$(date +%s.%N)
  echo "new $NAME ready; downtime $(awk -v a="$t0" -v b="$t1" 'BEGIN {printf "%.1f", b - a}') s"
  docker rm "$old" >/dev/null
  docker inspect "$NAME" -f 'log={{json .HostConfig.LogConfig}} mem={{.HostConfig.Memory}} restart={{.HostConfig.RestartPolicy.Name}}'
else
  echo "new container failed; rolling back to $old" >&2
  docker logs --tail 30 "$NAME" >&2 || true
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker rename "$old" "$NAME"
  docker start "$NAME" >/dev/null
  wait_ready && echo "rolled back, old container running" >&2
  exit 1
fi
