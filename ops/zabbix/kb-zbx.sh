#!/bin/sh
# Zabbix agent2 UserParameter helper for kb. Installed copy: /usr/local/lib/kb-monitor/kb-zbx.sh
# (install with ops/zabbix/install-agent.sh).
# Reads $KB_STATUS_DIR/* (default /var/lib/kb-monitor) written by ops/backup.sh, restore-drill.sh, canary.sh,
# nightly.sh, weekly-hygiene.sh (the agent cannot enter $HOME).
#   kb-zbx.sh <backup|drill|canary|nightly> ok      -> 1 if the last run was ok, else 0 (no file -> 0)
#   kb-zbx.sh <name> age                            -> seconds since the last run (no file -> seconds since epoch)
#   kb-zbx.sh <name> okage                          -> seconds since the last SUCCESSFUL run
#   kb-zbx.sh canary fails                          -> consecutive failed canary runs
#   kb-zbx.sh db size                               -> bytes of the kb database (refreshed hourly by canary)
#   kb-zbx.sh inbox days|count                      -> age in days of the oldest unprocessed owner inbox message / count
#                                                      (canary hourly + weekly-hygiene.sh; -1 = could not be computed)
# weekly (ops/weekly-hygiene.sh): no status file yet = never ran -> not supported (no false alarm before the 1st run)
D=${KB_STATUS_DIR:-/var/lib/kb-monitor}
now=$(date +%s)
first() { [ -r "$1" ] && head -n1 "$1" || echo "${2:-0}"; }
case "$1:$2" in
  db:size)      first "$D/db.size" ;;
  canary:fails) first "$D/canary.fails" ;;
  inbox:days)   first "$D/inbox.oldest_age_days" -1 ;;
  inbox:count)  first "$D/inbox.unprocessed" -1 ;;
  weekly:*)     [ -r "$D/weekly.status" ] || { echo "ZBX_NOTSUPPORTED: weekly-hygiene has not run yet"; exit 1; }
                case "$2" in
                  ok)    awk '{print ($2 == "ok") ? 1 : 0; exit}' "$D/weekly.status" ;;
                  okage) echo $(( now - $(first "$D/weekly.last_ok") )) ;;
                  age)   echo $(( now - $(awk '{print $1; exit}' "$D/weekly.status") )) ;;
                  *)     echo "ZBX_NOTSUPPORTED: unknown weekly $2"; exit 1 ;;
                esac ;;
  *:ok)         [ -r "$D/$1.status" ] && awk '{print ($2 == "ok") ? 1 : 0; exit}' "$D/$1.status" || echo 0 ;;
  *:age)        set -- "$(awk '{print $1; exit}' "$D/$1.status" 2>/dev/null)"; echo $(( now - ${1:-0} )) ;;
  *:okage)      echo $(( now - $(first "$D/$1.last_ok") )) ;;
  *)            echo "ZBX_NOTSUPPORTED: unknown $1 $2"; exit 1 ;;
esac
