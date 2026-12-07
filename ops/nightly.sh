#!/usr/bin/env bash
# kb nightly job. Schedule once a night (see README).
#   1. gardener REPORT (changes nothing) -> $KB_STATE_DIR/garden-latest.txt
#   2. embed-missing (backfill vectors for entries and doc chunks added while kb-embed was down)
#   3. kb export -> $KB_EXPORT_DIR (read-only Markdown mirror) and, when KB_EXPORT_GIT=1 (default), a git commit of
#      that directory if it changed: the history of your knowledge = diffs. The export directory is its own git
#      repository (created on first run); it contains whatever you stored, so keep it private.
# Backups are NOT made here: ops/backup.sh.
# Each step runs even if an earlier one failed; the job exits non-zero if any step failed.
# Status: $KB_STATUS_DIR/nightly.status "<epoch> ok|fail <detail>".
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/lib.sh"

KB=$KB_BIN
LOG=$KB_STATE_DIR/garden-latest.txt
EXPORT_GIT=${KB_EXPORT_GIT:-1}
export KB_PROJECT KB_AUTHOR=gardener KB_NO_HITS=1
failed=()

step() {   # step <name> <cmd...>: run, append output to $LOG, remember failure, never abort the job
  local name=$1; shift
  echo "== $name $(date '+%F %T')" >> "$LOG"
  if ! "$@" >> "$LOG" 2>&1; then failed+=("$name"); echo "!! step $name FAILED" >> "$LOG"; fi
}

commit_export() {
  local i
  [[ $EXPORT_GIT == 1 ]] || { echo "export git commit disabled (KB_EXPORT_GIT=0)"; return 0; }
  cd "$KB_EXPORT_DIR"
  [[ -d .git ]] || git init -q -b main
  git add -A . || return 1
  git diff --cached --quiet && { echo "export unchanged"; return 0; }
  for i in 1 2 3 4 5; do    # wait out a concurrent index.lock
    if git -c user.name=kb -c user.email=kb@localhost commit -q -m "export: nightly knowledge snapshot $(date +%F)"; then
      git log -1 --format='committed %h %s'; git show --stat --format= HEAD | tail -1; return 0
    fi
    sleep 15
  done
  return 1
}

: > "$LOG"
step garden        "$KB" garden
step embed-missing "$KB" embed-missing
mkdir -p "$KB_EXPORT_DIR"
step export        "$KB" export "$KB_EXPORT_DIR"
step git-commit    commit_export

if ((${#failed[@]} == 0)); then
  write_status nightly ok "steps=garden,embed-missing,export,git-commit"
else
  write_status nightly fail "failed=$(IFS=,; echo "${failed[*]}") log=$LOG"
  exit 1
fi
