#!/usr/bin/env bash
# kb installer: idempotent, prints every step, safe to re-run. Does steps 1-9 of the README install section.
#
#   scripts/install.sh --project myproject [options]
#
# Options (all optional):
#   --project NAME       project name entries are stored under (default: myproject)
#   --owner-ids A,B      user ids whose channel messages are archived in the inbox (default: none = inbox off)
#   --hooks-file PATH    merge the three Claude Code hooks into this settings.json (e.g. ./.claude/settings.json);
#                        without it the JSON snippet is only printed. The old file is saved as PATH.bak-<time>
#   --link DIR           symlink bin/kb into DIR (default: none), e.g. --link ~/.local/bin
#   --areas FILE         area vocabulary SQL to load (default: examples/areas.example.sql with 'demo' -> project)
#   --no-container       do not create the Postgres container (use the database KB_DB_* points to)
#   --no-embed           do not install/start the embedding systemd user unit (you run bin/kb-embed yourself)
#   --cron               install the ops cron block (backup, nightly, restore drill, canary, weekly hygiene)
#   --dry-run            print what would be done, change nothing
#   -h, --help
#
# Configuration is read from the environment and $KB_CONFIG_DIR/kb.env (README section 6), e.g.
#   KB_DB_PORT=5440 KB_CONTAINER=my-kb scripts/install.sh --project shop
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
PROJECT=myproject; OWNER_IDS=""; HOOKS_FILE=""; LINK_DIR=""; AREAS_FILE=""
DO_CONTAINER=1; DO_EMBED=1; DO_CRON=0; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project) PROJECT=$2; shift;; --owner-ids) OWNER_IDS=$2; shift;; --hooks-file) HOOKS_FILE=$2; shift;;
    --link) LINK_DIR=$2; shift;; --areas) AREAS_FILE=$2; shift;;
    --no-container) DO_CONTAINER=0;; --no-embed) DO_EMBED=0;; --cron) DO_CRON=1;; --dry-run) DRY=1;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2;;
  esac; shift
done
[[ $PROJECT =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ && $PROJECT != *--* ]] || { echo "bad --project (letters, digits, - and _; no '--')" >&2; exit 2; }

say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
run()  { if [ "$DRY" = 1 ]; then printf '    [dry-run] %s\n' "$*"; else "$@"; fi; }

say "1/10 prerequisites"
missing=()
for c in docker uv curl jq python3 git; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
[ ${#missing[@]} -eq 0 ] || { echo "missing: ${missing[*]} (see README, Requirements)" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "docker is installed but the daemon is not reachable for this user" >&2; exit 1; }
note "ok: docker uv curl jq python3 git"

say "2/10 configuration file"
KB_CONFIG_DIR=${KB_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/kb}
CONF_FILE=${KB_ENV_FILE:-$KB_CONFIG_DIR/kb.env}
if [ -f "$CONF_FILE" ]; then
  note "exists, left untouched: $CONF_FILE"
else
  run mkdir -p "$(dirname "$CONF_FILE")"; run chmod 700 "$KB_CONFIG_DIR" 2>/dev/null || true
  if [ "$DRY" = 0 ]; then
    cp "$HERE/kb.env.example" "$CONF_FILE"; chmod 600 "$CONF_FILE"
    { echo; echo "# ---- written by scripts/install.sh"; echo "KB_PROJECT=$PROJECT"
      [ -z "$OWNER_IDS" ] || echo "KB_OWNER_IDS=$OWNER_IDS"
      [ -z "${KB_DB_PORT:-}" ] || echo "KB_DB_PORT=$KB_DB_PORT"
      [ -z "${KB_CONTAINER:-}" ] || echo "KB_CONTAINER=$KB_CONTAINER"
      [ -z "${KB_VOLUME:-}" ] || echo "KB_VOLUME=$KB_VOLUME"; } >> "$CONF_FILE"
  fi
  note "created $CONF_FILE (0600): KB_PROJECT=$PROJECT${OWNER_IDS:+, KB_OWNER_IDS=$OWNER_IDS}"
fi
export KB_ENV_FILE=$CONF_FILE KB_CONFIG_DIR
# shellcheck source=../ops/lib.sh
source "$HERE/ops/lib.sh"            # loads kb.env (environment still wins), sets defaults
KB_PROJECT=${KB_PROJECT:-$PROJECT}; export KB_PROJECT

say "3/10 database container ($KB_CONTAINER on 127.0.0.1:$KB_DB_PORT)"
if [ "$DO_CONTAINER" = 0 ]; then
  note "skipped (--no-container)"
elif docker inspect "$KB_CONTAINER" >/dev/null 2>&1; then
  docker start "$KB_CONTAINER" >/dev/null 2>&1 || true
  note "container exists, left as it is"
else
  run "$HERE/ops/container.sh"
fi

say "4/10 schema, roles, grants (kb migrate)"
run "$KB_BIN" migrate

say "5/10 area vocabulary for project '$PROJECT'"
if [ "$DRY" = 1 ]; then
  note "[dry-run] would load ${AREAS_FILE:-examples/areas.example.sql} when the project has no areas yet"
elif [ -n "$("$KB_BIN" -p "$PROJECT" areas 2>/dev/null | awk 'NR==1')" ]; then
  note "project already has areas, left as they are"
else
  src=${AREAS_FILE:-$HERE/examples/areas.example.sql}
  if [ -n "$AREAS_FILE" ]; then sql=$(cat "$src"); else sql=$(sed "s/'demo'/'$PROJECT'/g" "$src"); fi
  if [ -n "${KB_DSN:-}" ] || ! docker inspect "$KB_CONTAINER" >/dev/null 2>&1; then
    note "no local container: apply $src to your database by hand (psql)"
  else
    printf '%s\n' "$sql" | docker exec -i "$KB_CONTAINER" psql -U "$KB_DB_ADMIN_USER" -d "$KB_DB_NAME" -q -v ON_ERROR_STOP=1
    note "loaded: $("$KB_BIN" -p "$PROJECT" areas | awk '{printf "%s ", $1}')"
  fi
fi

say "6/10 embedding service"
UNIT_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
if [ "$DO_EMBED" = 0 ]; then
  note "skipped (--no-embed): run $HERE/bin/kb-embed yourself (listens on 127.0.0.1:${KB_EMBED_PORT:-8411})"
elif ! systemctl --user show-environment >/dev/null 2>&1; then
  note "no systemd user session: run $HERE/bin/kb-embed yourself (nohup or your supervisor)"
else
  run mkdir -p "$UNIT_DIR"
  if [ "$DRY" = 0 ]; then
    sed -e "s|^ExecStart=.*|ExecStart=$HERE/bin/kb-embed|" -e "s|^Environment=PATH=.*|Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin|" \
        "$HERE/examples/kb-embed.service" > "$UNIT_DIR/kb-embed.service"
    systemctl --user daemon-reload; systemctl --user enable --now kb-embed
    loginctl enable-linger "$USER" 2>/dev/null || note "could not enable linger (the service stops when you log out)"
  fi
  note "unit: $UNIT_DIR/kb-embed.service (first start downloads ~2.3 GB of model files; this can take minutes)"
fi
HEALTH=${KB_EMBED_HEALTH_URL:-${KB_EMBED_URL:-http://127.0.0.1:8411/embed}}; HEALTH=${HEALTH%/embed}/health
if [ "$DRY" = 0 ] && [ "$DO_EMBED" = 1 ]; then
  for _ in $(seq 1 120); do curl -fsS -m3 "$HEALTH" >/dev/null 2>&1 && break; sleep 5; done
fi
curl -fsS -m3 "$HEALTH" 2>/dev/null && echo || note "embedding service not answering at $HEALTH yet (search falls back to lexical only until it does)"

say "7/10 canary sentinel entry"
if [ "$DRY" = 1 ]; then note "[dry-run] would add $KB_CANARY_KEY if missing"
elif "$KB_BIN" -p "$PROJECT" list --kind fact | grep -qF " $KB_CANARY_KEY: "; then note "exists"
else
  area=kb; "$KB_BIN" -p "$PROJECT" areas | awk '{print $1}' | grep -qx kb || area=$("$KB_BIN" -p "$PROJECT" areas | awk 'NR==1{print $1}')
  KB_AUTHOR=install "$KB_BIN" -p "$PROJECT" add --kind fact --key "$KB_CANARY_KEY" --area "$area" \
    --title "Canary sentinel entry for kb monitoring" \
    --body "ops/canary.sh and ops/restore-drill.sh look for this entry with a fixed query. Do not archive it." \
    --keywords "canary sentinel monitoring probe${KB_KEYWORDS_REQUIRE_REGEX:+ (add words matching KB_KEYWORDS_REQUIRE_REGEX)}"
fi

say "8/10 Claude Code hooks"
HOOKS_JSON=$(jq -n --arg kb "$KB_BIN" --arg p "$PROJECT" '{hooks:{
  SessionStart:[{matcher:"startup|resume|clear|compact",hooks:[{type:"command",command:("KB_PROJECT=\($p) \($kb) core --hook"),timeout:10}]}],
  UserPromptSubmit:[{hooks:[{type:"command",command:("KB_PROJECT=\($p) \($kb) hook-prompt"),timeout:10}]}],
  SubagentStart:[{hooks:[{type:"command",command:("KB_PROJECT=\($p) \($kb) subagent-context"),timeout:10}]}]}}')
if [ -z "$HOOKS_FILE" ]; then
  note "not merged (no --hooks-file). Put this into your project's .claude/settings.json:"; printf '%s\n' "$HOOKS_JSON" | jq .
else
  if [ "$DRY" = 1 ]; then note "[dry-run] would merge the hooks into $HOOKS_FILE"
  else
    mkdir -p "$(dirname "$HOOKS_FILE")"; [ -f "$HOOKS_FILE" ] || echo '{}' > "$HOOKS_FILE"
    cp "$HOOKS_FILE" "$HOOKS_FILE.bak-$(date +%Y%m%d%H%M%S)"
    tmp=$(mktemp "$HOOKS_FILE.XXXXXX")
    jq --argjson add "$HOOKS_JSON" --arg kb "$KB_BIN" '
      reduce ($add.hooks | keys[]) as $ev (.;
        .hooks[$ev] = ((.hooks[$ev] // []) as $cur
          | if any($cur[]?; any((.hooks // [])[]?; ((.command // "") | contains($kb + " ")))) then $cur else $cur + $add.hooks[$ev] end))' \
      "$HOOKS_FILE" > "$tmp" && mv "$tmp" "$HOOKS_FILE"
    note "hooks merged into $HOOKS_FILE (a hook that already calls $KB_BIN was left alone; backup saved next to the file)"
    note "REMINDER: allow the CLI in the agent's permissions, e.g. \"Bash($KB_BIN:*)\""
  fi
fi

say "9/10 command link"
if [ -z "$LINK_DIR" ]; then note "skipped (no --link)"
else run mkdir -p "$LINK_DIR"; run ln -sfn "$HERE/bin/kb" "$LINK_DIR/kb"; note "$LINK_DIR/kb -> $HERE/bin/kb (agents still need the FULL path)"; fi

say "10/10 cron jobs"
CRON_BEGIN="# >>> kb ops (managed by scripts/install.sh) >>>"; CRON_END="# <<< kb ops <<<"
CRON_BLOCK="$CRON_BEGIN
30 2,8,14,20 * * *  $HERE/ops/backup.sh >/dev/null 2>>$KB_STATE_DIR/cron-backup.err
10 3 * * *          $HERE/ops/nightly.sh >/dev/null 2>>$KB_STATE_DIR/cron-nightly.err
0  5 * * 0          $HERE/ops/restore-drill.sh >/dev/null 2>>$KB_STATE_DIR/cron-drill.err
17 * * * *          $HERE/ops/canary.sh >/dev/null 2>>$KB_STATE_DIR/cron-canary.err
0  6 * * 0          $HERE/ops/weekly-hygiene.sh >/dev/null 2>>$KB_STATE_DIR/cron-weekly.err
$CRON_END"
if [ "$DO_CRON" = 0 ]; then note "skipped (no --cron). The block to install by hand:"; printf '%s\n' "$CRON_BLOCK" | sed 's/^/      /'
elif [ "$DRY" = 1 ]; then note "[dry-run] would install this cron block (replacing a previous kb block):"; printf '%s\n' "$CRON_BLOCK" | sed 's/^/      /'
else
  { crontab -l 2>/dev/null | sed "/$(printf '%s' "$CRON_BEGIN" | sed 's/[][\.*^$/]/\\&/g')/,/$(printf '%s' "$CRON_END" | sed 's/[][\.*^$/]/\\&/g')/d" || true; printf '%s\n' "$CRON_BLOCK"; } | crontab -
  note "cron block installed (weekly hygiene needs the claude CLI; remove that line if you do not use it)"
fi

say "verify"
if [ "$DRY" = 0 ]; then
  "$KB_BIN" -p "$PROJECT" stats | sed 's/^/    /'
  "$KB_BIN" -p "$PROJECT" search canary sentinel | head -3 | sed 's/^/    /'
fi
echo
note "done. Next: teach the agent (examples/MEMORY-snippet.md), then run tests/run-tests.sh once."
