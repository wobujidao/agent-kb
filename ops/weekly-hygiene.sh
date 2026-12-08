#!/usr/bin/env bash
# kb weekly hygiene: a headless `claude -p` run turns the owner inbox into entries/proposals (several capped passes
# until the inbox is empty), then one full pass: review queue + one area's contradictions + report.
# Output: $KB_STATE_DIR/weekly-report.md (+ weekly-passes.md). Schedule weekly (see README).
#   ops/weekly-hygiene.sh [--dry-run] [--area <area>] [--project <name>]
# --project runs the pass for another project in the same DB (default: $KB_PROJECT). A project other than the
# default gets suffixed files: weekly-report-<p>.md, weekly-passes-<p>.md, status weekly-<p>, metrics <p>.inbox.*,
# lock weekly-hygiene-<p>.lock; an optional ops/weekly-hygiene.<p>.md is appended to the prompt (project-specific rules).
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
DRY=0; AREA=""; P="$KB_PROJECT"; MAX_PASSES=${KB_WEEKLY_MAX_PASSES:-5}
while [ $# -gt 0 ]; do case "$1" in --dry-run) DRY=1;; --area) AREA="$2"; shift;; --project) P="$2"; shift;; *) echo "unknown arg $1" >&2; exit 2;; esac; shift; done
case "$P" in *[!a-z0-9_-]*|"") echo "bad project name" >&2; exit 2;; esac
if [ "$P" = "$KB_PROJECT" ]; then SUF=""; MP=""; else SUF="-$P"; MP="$P."; fi
REPORT="$STATE/weekly-report$SUF.md"; PASSES="$STATE/weekly-passes$SUF.md"

KB="$KB_BIN"; CLAUDE="${KB_CLAUDE:-claude}"     # KB_CLAUDE: a stub for tests (always by explicit path, never by PATH order)
MODEL="${KB_WEEKLY_MODEL:-sonnet}"
OWNER_LANG="${KB_OWNER_LANGUAGE:-English}"
if [ -z "$AREA" ]; then       # rotate through the area vocabulary, one per ISO week; default area if `kb areas` fails
  AREAS=(); mapfile -t AREAS < <("$KB" -p "$P" areas 2>/dev/null | awk '{print $1}') || true
  if [ "${#AREAS[@]}" -gt 0 ]; then AREA="${AREAS[$(( 10#$(date +%V) % ${#AREAS[@]} ))]}"; else AREA=kb; fi
fi
# area of the pointer entry for the next session: "kb" where the project vocabulary has it, else its first area
PTR_AREAS=(); mapfile -t PTR_AREAS < <("$KB" -p "$P" areas 2>/dev/null | awk '{print $1}') || true
PTR_AREA=kb
if [ "${#PTR_AREAS[@]}" -gt 0 ] && ! printf '%s\n' "${PTR_AREAS[@]}" | grep -qx kb; then PTR_AREA="${PTR_AREAS[0]}"; fi

# The agent may run kb and a few read-only system probes, and Read the paths below. It may NOT edit files, use the
# network, or read credentials: extend TOOLS with the read-only probes that make sense on your host, nothing more.
TOOLS=("Bash($KB:*)" "Bash(ls:*)" "Bash(docker ps:*)" "Bash(systemctl status:*)"
       "Bash(systemctl --user status:*)" "Bash(ss:*)" "Bash(df:*)" "Bash(journalctl:*)" "Grep" "Glob")
for p in ${KB_WEEKLY_READ_PATHS:-$KB_STATE_DIR/**}; do TOOLS+=("Read($p)"); done
DENY=("Read(~/.ssh/**)" "Read(~/.config/**)" "Read(~/.claude/**)" "Read(~/.gnupg/**)" "Read($KB_CONFIG_DIR/**)"
      "Read(**/.env*)" "Read(**/*secret*)" "Edit" "Write" "WebFetch" "WebSearch")
render() {   # render <mode> -> prompt text (+ the optional per-project add-on)
  sed -e "s|{{PROJECT}}|$P|g" -e "s|{{DATE}}|$(date +%F)|g" -e "s|{{AREA}}|$AREA|g" -e "s|{{MODE}}|$1|g" \
      -e "s|{{KB}}|$KB|g" -e "s|{{STATE_DIR}}|$KB_STATE_DIR|g" -e "s|{{OWNER_LANG}}|$OWNER_LANG|g" \
      -e "s|{{REPORT}}|$REPORT|g" -e "s|{{PASSES}}|$PASSES|g" -e "s|{{PTR_AREA}}|$PTR_AREA|g" "$HERE/ops/weekly-hygiene.prompt.md"
  if [ -f "$HERE/ops/weekly-hygiene.$P.md" ]; then echo; cat "$HERE/ops/weekly-hygiene.$P.md"; fi
  return 0
}
run_claude() {   # run_claude <mode> <budget usd>  -> model's final message on stdout
  local prompt; prompt="$(render "$1")"
  ( cd "$HERE" && TELEGRAM_BOT_TOKEN= KB_PROJECT="$P" KB_AUTHOR=weekly-hygiene KB_NO_HITS=1 \
      "$CLAUDE" -p "$prompt" --model "$MODEL" --strict-mcp-config --no-session-persistence --max-budget-usd "$2" \
      --permission-mode default --disallowedTools "${DENY[@]}" --allowedTools "${TOOLS[@]}" </dev/null 2>>"$STATE/weekly-hygiene.log" )
}

if [ "$DRY" = 1 ]; then
  echo "cwd: $HERE   env: TELEGRAM_BOT_TOKEN= KB_PROJECT=$P KB_AUTHOR=weekly-hygiene KB_NO_HITS=1   stdin: /dev/null"
  echo "project: $P   area: $AREA   inbox passes (mode=inbox, \$2 each, until \`kb inbox --count\` = 0, max $MAX_PASSES) then one mode=full pass (\$3)"
  printf 'command:'; printf ' %q' claude -p "<prompt: ops/weekly-hygiene.prompt.md, MODE/AREA/DATE filled>" --model "$MODEL" --strict-mcp-config \
    --no-session-persistence --max-budget-usd 3 --permission-mode default --disallowedTools "${DENY[@]}" --allowedTools "${TOOLS[@]}"; echo
  echo "--- prompt head (mode=full) ---"; render full | head -5
  exit 0
fi

# ---- real run: status is written on every exit path
STATUS_DONE=0
status() { write_status "weekly$SUF" "$1" "$2" 2>>"$STATE/weekly-hygiene.log" || true; STATUS_DONE=1; }
metric() { # metric <name> <value>: atomic, world-readable (the zabbix agent cannot enter $HOME)
  local um; um=$(umask); umask 022
  { echo "$2" > "$STATUS_DIR/.$1.tmp" && mv -f "$STATUS_DIR/.$1.tmp" "$STATUS_DIR/$1"; } 2>>"$STATE/weekly-hygiene.log" || true
  umask "$um"
}
inbox_metrics() { metric "${MP}inbox.oldest_age_days" "$("$KB" -p "$P" inbox --oldest-age 2>/dev/null || echo -1)"
                  metric "${MP}inbox.unprocessed" "$("$KB" -p "$P" inbox --count 2>/dev/null || echo -1)"; }
trap 'rc=$?; [ "$STATUS_DONE" = 1 ] || status fail "crashed rc=$rc area=$AREA (see $STATE/weekly-hygiene.log)"' EXIT

exec 9>"$STATE/weekly-hygiene$SUF.lock"; flock -n 9 || { echo "already running" >&2; STATUS_DONE=1; exit 1; }
OUT="$(mktemp "$STATE/weekly-report$SUF.XXXXXX")"; : > "$PASSES"
trap 'rc=$?; rm -f "$OUT"; [ "$STATUS_DONE" = 1 ] || status fail "crashed rc=$rc area=$AREA (see $STATE/weekly-hygiene.log)"' EXIT
inbox_metrics

passes=0; prev=-1
while :; do
  left=$("$KB" -p "$P" inbox --count 2>/dev/null || echo -1)
  [ "$left" = 0 ] && break
  [ "$passes" -ge "$MAX_PASSES" ] && break
  [ "$left" = "$prev" ] && break               # no progress last pass (e.g. voice rows waiting for a transcript)
  prev=$left; passes=$((passes + 1))
  if pass_out="$(run_claude inbox 2)"; then
    printf '## inbox pass %s (before: %s unprocessed)\n%s\n\n' "$passes" "$left" "$pass_out" >> "$PASSES"
  else
    inbox_metrics; status fail "inbox pass $passes failed or hit its budget; remaining=$("$KB" -p "$P" inbox --count 2>/dev/null || echo ?) area=$AREA"; exit 1
  fi
done

if ! run_claude full 3 > "$OUT"; then
  inbox_metrics; status fail "full pass failed or hit its budget; inbox passes=$passes area=$AREA"; exit 1
fi
inbox_metrics
remaining=$("$KB" -p "$P" inbox --count 2>/dev/null || echo ?); oldest=$("$KB" -p "$P" inbox --oldest-age 2>/dev/null || echo ?)
printf '\n---\nINBOX AFTER THIS RUN: %s unprocessed, oldest %s days (passes: %s)\n' "$remaining" "$oldest" "$passes" >> "$OUT"
mv "$OUT" "$REPORT"
status ok "${SUF:+project=$P }area=$AREA passes=$passes inbox_remaining=$remaining oldest_age_d=$oldest"
