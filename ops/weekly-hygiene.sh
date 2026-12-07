#!/usr/bin/env bash
# kb weekly hygiene: a headless `claude -p` run turns the owner inbox into entries/proposals (several capped passes
# until the inbox is empty), then one full pass: review queue + one area's contradictions + report.
# Output: $KB_STATE_DIR/weekly-report.md (+ weekly-passes.md). Schedule weekly (see README).
#   ops/weekly-hygiene.sh [--dry-run] [--area <area>]
# Status for monitoring: $KB_STATUS_DIR/weekly.status ("<epoch> ok|fail <detail>", written on EVERY exit, also on a
# crash) and weekly.last_ok (same writer as ops/lib.sh); metrics: inbox.oldest_age_days, inbox.unprocessed.
# --dry-run prints the exact command and the first lines of the prompt, runs nothing and writes no status.
# Config: KB_CLAUDE (the claude binary; tests use a stub), KB_WEEKLY_MODEL (default sonnet), KB_WEEKLY_MAX_PASSES (5),
# KB_WEEKLY_READ_PATHS (space-separated path globs the agent may Read, default: $KB_STATE_DIR/**),
# KB_OWNER_LANGUAGE (language of the questions put to the owner, default English).
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
source "$HERE/ops/lib.sh"                       # config, write_status, STATUS_DIR
STATE="$KB_STATE_DIR"; mkdir -p "$STATE"
DRY=0; AREA=""; MAX_PASSES=${KB_WEEKLY_MAX_PASSES:-5}
while [ $# -gt 0 ]; do case "$1" in --dry-run) DRY=1;; --area) AREA="$2"; shift;; *) echo "unknown arg $1" >&2; exit 2;; esac; shift; done

KB="$KB_BIN"; CLAUDE="${KB_CLAUDE:-claude}"     # KB_CLAUDE: a stub for tests (always by explicit path, never by PATH order)
MODEL="${KB_WEEKLY_MODEL:-sonnet}"
OWNER_LANG="${KB_OWNER_LANGUAGE:-English}"
if [ -z "$AREA" ]; then       # rotate through the area vocabulary, one per ISO week; default area if `kb areas` fails
  AREAS=(); mapfile -t AREAS < <("$KB" -p "$KB_PROJECT" areas 2>/dev/null | awk '{print $1}') || true
  if [ "${#AREAS[@]}" -gt 0 ]; then AREA="${AREAS[$(( 10#$(date +%V) % ${#AREAS[@]} ))]}"; else AREA=kb; fi
fi

# The agent may run kb and a few read-only system probes, and Read the paths below. It may NOT edit files, use the
# network, or read credentials: extend TOOLS with the read-only probes that make sense on your host, nothing more.
TOOLS=("Bash($KB:*)" "Bash(ls:*)" "Bash(docker ps:*)" "Bash(systemctl status:*)"
       "Bash(systemctl --user status:*)" "Bash(ss:*)" "Bash(df:*)" "Bash(journalctl:*)" "Grep" "Glob")
for p in ${KB_WEEKLY_READ_PATHS:-$KB_STATE_DIR/**}; do TOOLS+=("Read($p)"); done
DENY=("Read(~/.ssh/**)" "Read(~/.config/**)" "Read(~/.claude/**)" "Read(~/.gnupg/**)" "Read($KB_CONFIG_DIR/**)"
      "Edit" "Write" "WebFetch" "WebSearch")
render() {   # render <mode> -> prompt text
  sed -e "s|{{PROJECT}}|$KB_PROJECT|g" -e "s|{{DATE}}|$(date +%F)|g" -e "s|{{AREA}}|$AREA|g" -e "s|{{MODE}}|$1|g" \
      -e "s|{{KB}}|$KB|g" -e "s|{{STATE_DIR}}|$KB_STATE_DIR|g" -e "s|{{OWNER_LANG}}|$OWNER_LANG|g" "$HERE/ops/weekly-hygiene.prompt.md"
}
run_claude() {   # run_claude <mode> <budget usd>  -> model's final message on stdout
  local prompt; prompt="$(render "$1")"
  ( cd "$HERE" && TELEGRAM_BOT_TOKEN= KB_PROJECT="$KB_PROJECT" KB_AUTHOR=weekly-hygiene KB_NO_HITS=1 \
      "$CLAUDE" -p "$prompt" --model "$MODEL" --strict-mcp-config --no-session-persistence --max-budget-usd "$2" \
      --permission-mode default --disallowedTools "${DENY[@]}" --allowedTools "${TOOLS[@]}" </dev/null 2>>"$STATE/weekly-hygiene.log" )
}

if [ "$DRY" = 1 ]; then
  echo "cwd: $HERE   env: TELEGRAM_BOT_TOKEN= KB_PROJECT=$KB_PROJECT KB_AUTHOR=weekly-hygiene KB_NO_HITS=1   stdin: /dev/null"
  echo "area: $AREA   inbox passes (mode=inbox, \$2 each, until \`kb inbox --count\` = 0, max $MAX_PASSES) then one mode=full pass (\$3)"
  printf 'command:'; printf ' %q' claude -p "<prompt: ops/weekly-hygiene.prompt.md, MODE/AREA/DATE filled>" --model "$MODEL" --strict-mcp-config \
    --no-session-persistence --max-budget-usd 3 --permission-mode default --disallowedTools "${DENY[@]}" --allowedTools "${TOOLS[@]}"; echo
  echo "--- prompt head (mode=full) ---"; render full | head -5
  exit 0
fi

# ---- real run: status is written on every exit path
STATUS_DONE=0
status() { write_status weekly "$1" "$2" 2>>"$STATE/weekly-hygiene.log" || true; STATUS_DONE=1; }
metric() { # metric <name> <value>: atomic, world-readable (the zabbix agent cannot enter $HOME)
  local um; um=$(umask); umask 022
  { echo "$2" > "$STATUS_DIR/.$1.tmp" && mv -f "$STATUS_DIR/.$1.tmp" "$STATUS_DIR/$1"; } 2>>"$STATE/weekly-hygiene.log" || true
  umask "$um"
}
inbox_metrics() { metric inbox.oldest_age_days "$("$KB" -p "$KB_PROJECT" inbox --oldest-age 2>/dev/null || echo -1)"
                  metric inbox.unprocessed "$("$KB" -p "$KB_PROJECT" inbox --count 2>/dev/null || echo -1)"; }
trap 'rc=$?; [ "$STATUS_DONE" = 1 ] || status fail "crashed rc=$rc area=$AREA (see $STATE/weekly-hygiene.log)"' EXIT

exec 9>"$STATE/weekly-hygiene.lock"; flock -n 9 || { echo "already running" >&2; STATUS_DONE=1; exit 1; }
OUT="$(mktemp "$STATE/weekly-report.XXXXXX")"; PASSES="$STATE/weekly-passes.md"; : > "$PASSES"
trap 'rc=$?; rm -f "$OUT"; [ "$STATUS_DONE" = 1 ] || status fail "crashed rc=$rc area=$AREA (see $STATE/weekly-hygiene.log)"' EXIT
inbox_metrics

passes=0; prev=-1
while :; do
  left=$("$KB" -p "$KB_PROJECT" inbox --count 2>/dev/null || echo -1)
  [ "$left" = 0 ] && break
  [ "$passes" -ge "$MAX_PASSES" ] && break
  [ "$left" = "$prev" ] && break               # no progress last pass (e.g. voice rows waiting for a transcript)
  prev=$left; passes=$((passes + 1))
  if pass_out="$(run_claude inbox 2)"; then
    printf '## inbox pass %s (before: %s unprocessed)\n%s\n\n' "$passes" "$left" "$pass_out" >> "$PASSES"
  else
    inbox_metrics; status fail "inbox pass $passes failed or hit its budget; remaining=$("$KB" -p "$KB_PROJECT" inbox --count 2>/dev/null || echo ?) area=$AREA"; exit 1
  fi
done

if ! run_claude full 3 > "$OUT"; then
  inbox_metrics; status fail "full pass failed or hit its budget; inbox passes=$passes area=$AREA"; exit 1
fi
inbox_metrics
remaining=$("$KB" -p "$KB_PROJECT" inbox --count 2>/dev/null || echo ?); oldest=$("$KB" -p "$KB_PROJECT" inbox --oldest-age 2>/dev/null || echo ?)
printf '\n---\nINBOX AFTER THIS RUN: %s unprocessed, oldest %s days (passes: %s)\n' "$remaining" "$oldest" "$passes" >> "$OUT"
mv "$OUT" "$STATE/weekly-report.md"
status ok "area=$AREA passes=$passes inbox_remaining=$remaining oldest_age_d=$oldest"
