#!/usr/bin/env bash
# kb uninstaller: removes what scripts/install.sh created, in increasing order of destructiveness.
#
#   scripts/uninstall.sh [options]
#
# Default (no options): removes the embedding systemd user unit, the ops cron block and the --link symlink, and
# prints how to take the hooks out. The database, the configuration and all data are KEPT.
#   --hooks-file PATH    also remove the kb hooks from this settings.json (backup saved as PATH.bak-<time>)
#   --link DIR           also remove DIR/kb if it is a symlink into this repository
#   --remove-container   also stop and remove the Postgres container (the data volume is kept)
#   --purge-data         also delete the data volume, the configuration directory, the state directory, the
#                        export directory (backups are listed, never deleted). IRREVERSIBLE.
#   --yes                do not ask for confirmation (needed together with --purge-data in scripts)
#   --dry-run            print what would be done
#   -h, --help
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
HOOKS_FILE=""; LINK_DIR=""; RM_CONTAINER=0; PURGE=0; YES=0; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --hooks-file) HOOKS_FILE=$2; shift;; --link) LINK_DIR=$2; shift;;
    --remove-container) RM_CONTAINER=1;; --purge-data) PURGE=1; RM_CONTAINER=1;; --yes) YES=1;; --dry-run) DRY=1;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2;;
  esac; shift
done
say()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
run()  { if [ "$DRY" = 1 ]; then printf '    [dry-run] %s\n' "$*"; else "$@"; fi; }

source "$HERE/ops/lib.sh"
KB_VOLUME=${KB_VOLUME:-kb-pgdata}

say "embedding service"
UNIT=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/kb-embed.service
if [ -f "$UNIT" ] && grep -qF "$HERE/bin/kb-embed" "$UNIT"; then
  run systemctl --user disable --now kb-embed 2>/dev/null || true
  run rm -f "$UNIT"; run systemctl --user daemon-reload 2>/dev/null || true; note "removed $UNIT"
else note "no unit of this installation"; fi

say "cron block"
if crontab -l 2>/dev/null | grep -qF "# >>> kb ops"; then
  if [ "$DRY" = 1 ]; then note "[dry-run] would remove the kb block from the crontab"
  else crontab -l | sed '/# >>> kb ops/,/# <<< kb ops/d' | crontab -; note "removed"; fi
else note "none"; fi

say "command link"
if [ -n "$LINK_DIR" ] && [ -L "$LINK_DIR/kb" ] && [ "$(readlink -f "$LINK_DIR/kb")" = "$HERE/bin/kb" ]; then run rm -f "$LINK_DIR/kb"; note "removed $LINK_DIR/kb"
else note "skipped"; fi

say "hooks"
if [ -n "$HOOKS_FILE" ] && [ -f "$HOOKS_FILE" ]; then
  if [ "$DRY" = 1 ]; then note "[dry-run] would remove the kb hooks from $HOOKS_FILE"
  else
    cp "$HOOKS_FILE" "$HOOKS_FILE.bak-$(date +%Y%m%d%H%M%S)"; tmp=$(mktemp "$HOOKS_FILE.XXXXXX")
    jq --arg kb "$HERE/bin/kb " '
      if .hooks then
        .hooks |= (with_entries(.value |= (map(.hooks |= map(select(((.command // "") | contains($kb)) | not))) | map(select((.hooks | length) > 0))))
                   | with_entries(select((.value | length) > 0)))
      else . end
      | if (.hooks // {}) == {} then del(.hooks) else . end' "$HOOKS_FILE" > "$tmp" && mv "$tmp" "$HOOKS_FILE"
    note "kb hooks removed from $HOOKS_FILE (backup saved next to it)"
  fi
else note "not touched: remove the three kb hook entries (core --hook, hook-prompt, subagent-context) from your settings.json, or pass --hooks-file"; fi

say "database container"
if [ "$RM_CONTAINER" = 1 ] && docker inspect "$KB_CONTAINER" >/dev/null 2>&1; then
  if [ "$YES" = 0 ] && [ "$DRY" = 0 ]; then read -r -p "    stop and remove container $KB_CONTAINER (volume kept unless --purge-data)? [y/N] " a; [ "$a" = y ] || { echo "aborted"; exit 1; }; fi
  run docker rm -f "$KB_CONTAINER" >/dev/null; note "container $KB_CONTAINER removed"
else note "kept"; fi

if [ "$PURGE" = 1 ]; then
  say "PURGE: volume $KB_VOLUME, $KB_CONFIG_DIR, $KB_STATE_DIR, $KB_EXPORT_DIR"
  if [ "$YES" = 0 ] && [ "$DRY" = 0 ]; then read -r -p "    this deletes ALL knowledge data irreversibly. Type the volume name ($KB_VOLUME) to continue: " a; [ "$a" = "$KB_VOLUME" ] || { echo "aborted"; exit 1; }; fi
  run docker volume rm "$KB_VOLUME" >/dev/null 2>&1 || note "no such volume (already gone?)"
  for d in "$KB_CONFIG_DIR" "$KB_STATE_DIR" "$KB_EXPORT_DIR"; do run rm -rf "$d"; note "removed $d"; done
  note "backups were NOT touched: $KB_BACKUP_DIR (remove it by hand if you want)"
else note "data kept (config $KB_CONFIG_DIR, state $KB_STATE_DIR, export $KB_EXPORT_DIR, volume $KB_VOLUME)"; fi
