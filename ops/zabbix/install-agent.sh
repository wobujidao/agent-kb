#!/usr/bin/env bash
# Install the kb UserParameters into zabbix-agent2 on this host (needs sudo). Idempotent.
# The status files written by the ops scripts must live where the zabbix user can read them (it cannot enter $HOME):
# set KB_STATUS_DIR=/var/lib/kb-monitor (the default here) in kb.env, and this script creates that directory
# owned by the user that runs the ops jobs.
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
D=${KB_STATUS_DIR:-/var/lib/kb-monitor}
sudo install -d -o "$(id -un)" -g "$(id -gn)" -m 0755 "$D"
sudo install -d -m 0755 /usr/local/lib/kb-monitor
sudo install -m 0755 "$H/kb-zbx.sh" /usr/local/lib/kb-monitor/kb-zbx.sh
sed "s|/var/lib/kb-monitor|$D|" "$H/kb.conf" | sudo tee /etc/zabbix/zabbix_agent2.d/kb.conf >/dev/null
sudo zabbix_agent2 -T -c /etc/zabbix/zabbix_agent2.conf >/dev/null
sudo systemctl restart zabbix-agent2
sleep 2
for k in "backup,ok" "backup,okage" "drill,ok" "drill,okage" "canary,fails" "canary,age" "db,size" "inbox,days" "inbox,count" "weekly,ok"; do
  printf '%-14s ' "$k"; sudo -u zabbix zabbix_agent2 -c /etc/zabbix/zabbix_agent2.conf -t "kb.state[$k]" | awk '{print $NF}'
done
