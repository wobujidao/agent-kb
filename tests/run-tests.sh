#!/usr/bin/env bash
# Self-contained test run: starts a throw-away pgvector/pgvector:pg18 container on a free localhost port, migrates the
# schema with `kb migrate`, loads the example areas, seeds neutral sample entries, runs the smoke, document, ops
# and install tests, and removes the container (and its volume) and all temp files, whatever happens.
# Needs: docker, the image (pulled on first use), python3, uv (runs bin/kb), curl, jq, psql not required.
# Semantic checks need the embedding service (bin/kb-embed) on KB_EMBED_URL, default http://127.0.0.1:8411 (read-only
# use). Without it vector-dependent tests fail loudly: start it first (README, step 4).
# Usage: tests/run-tests.sh [smoke] [doc] [ops] [install]      (default: all four; `install` has its own sandbox)      KB_TEST_KEEP=1 keeps the container.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${KB_TEST_IMAGE:-pgvector/pgvector:pg18}"
for c in docker python3 uv curl jq; do command -v "$c" >/dev/null || { echo "missing: $c"; exit 2; }; done
curl -fsS -m3 "${KB_EMBED_HEALTH_URL:-http://127.0.0.1:8411/health}" >/dev/null 2>&1 \
  || echo "WARNING: the embedding service does not answer; semantic tests will fail (see README, step 4)"

PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
NAME="kb-test-$$"
T="$(mktemp -d)"
PW="$(python3 -c 'import secrets; print(secrets.token_hex(12))')"
cleanup() { [ -n "${KB_TEST_KEEP:-}" ] && { echo "kept: container $NAME on port $PORT, files in $T"; return; }; docker rm -f -v "$NAME" >/dev/null 2>&1; rm -rf "$T"; }
trap cleanup EXIT

docker run -d --name "$NAME" --memory 512m -p "127.0.0.1:$PORT:5432" \
  -e POSTGRES_USER=kb -e POSTGRES_DB=kb -e POSTGRES_PASSWORD="$PW" "$IMAGE" >/dev/null || { echo "cannot start the test container"; exit 1; }
for _ in $(seq 60); do docker exec "$NAME" pg_isready -U kb -d kb -q 2>/dev/null && break; sleep 1; done
sleep 2   # the entrypoint restarts the server once after init

mkdir -p "$T/conf" "$T/state"
( umask 077; printf '%s\n' "$PW" > "$T/conf/pgpass" )
export KB_ENV_FILE="$T/conf/kb.env" KB_CONFIG_DIR="$T/conf" KB_STATE_DIR="$T/state" KB_EXPORT_DIR="$T/export" \
       KB_BACKUP_DIR="$T/backups" KB_STATUS_DIR="$T/status" \
       KB_DB_HOST=127.0.0.1 KB_DB_PORT="$PORT" KB_DB_NAME=kb KB_DB_ADMIN_USER=kb \
       KB_ADMIN_PGPASS="$T/conf/pgpass" KB_APP_PGPASS="$T/conf/app.pgpass" KB_CONTAINER="$NAME" \
       KB_PROJECT=demo KB_NO_HITS=1 KB_OWNER_IDS=100200 KB_KEYWORDS_REQUIRE_REGEX='[а-яё]' KB_HOME="$ROOT" \
       KB_TEST_CONTAINER="$NAME" KB_TEST_PW="$PW"
unset KB_DSN KB_ADMIN KB_BACKUP_SFTP_HOST KB_PROJECT_MAP

echo "== migrate"
"$ROOT/bin/kb" migrate || { echo "migrate failed"; exit 1; }
echo "== areas + seed"
docker exec -i "$NAME" psql -U kb -d kb -q < "$ROOT/examples/areas.example.sql" || exit 1
"$ROOT/tests/seed.sh" || exit 1

want=("$@"); [ ${#want[@]} -gt 0 ] || want=(smoke doc ops install)
rc=0
for t in "${want[@]}"; do
  echo; echo "== $t"
  case "$t" in
    smoke) "$ROOT/tests/smoke.sh" || rc=1 ;;
    doc)   "$ROOT/tests/doc.sh"   || rc=1 ;;
    ops)   "$ROOT/tests/ops.sh"   || rc=1 ;;
    install) ( "$ROOT/tests/install.sh" ) || rc=1 ;;
    *) echo "unknown test set: $t"; rc=2 ;;
  esac
done
echo; [ $rc = 0 ] && echo "ALL TESTS PASSED" || echo "SOME TESTS FAILED"
exit $rc
