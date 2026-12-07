#!/usr/bin/env bash
# Tests scripts/install.sh and scripts/uninstall.sh end to end in a sandbox: a temporary HOME, its own container,
# volume and free port (every KB_* variable of the caller is dropped). It never touches systemd (--no-embed) or your
# crontab (no --cron). Usable standalone: tests/install.sh  (also run by tests/run-tests.sh as the set "install").
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
for v in $(env | sed -n 's/^\(KB_[A-Z_0-9]*\)=.*/\1/p'); do unset "$v"; done
command -v docker >/dev/null && command -v jq >/dev/null || { echo "need docker and jq"; exit 2; }
REAL_HOME="$HOME"; T="$(mktemp -d)"; fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
export HOME="$T/home" UV_CACHE_DIR="${UV_CACHE_DIR:-$REAL_HOME/.cache/uv}"
export KB_CONTAINER="kb-inst-test-$$" KB_VOLUME="kb-inst-test-$$" KB_DB_PORT="$PORT"
mkdir -p "$HOME" "$T/proj/.claude" "$T/bin"
echo '{"permissions": {"allow": ["Bash(ls:*)"]}, "hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "echo mine"}]}]}}' > "$T/proj/.claude/settings.json"
cleanup() { docker rm -f -v "$KB_CONTAINER" >/dev/null 2>&1; docker volume rm "$KB_VOLUME" >/dev/null 2>&1; rm -rf "$T"; }
trap cleanup EXIT
S="$T/proj/.claude/settings.json"

out="$("$HERE/scripts/install.sh" --project demo --owner-ids 100200 --hooks-file "$S" --link "$T/bin" --no-embed 2>&1)"; rc=$?
[ $rc = 0 ] && ok "install.sh exits 0" || bad "install rc=$rc: $(printf '%s' "$out" | tail -5)"
CONF="$HOME/.config/kb/kb.env"
{ [ -f "$CONF" ] && grep -q '^KB_PROJECT=demo$' "$CONF" && grep -q '^KB_OWNER_IDS=100200$' "$CONF" && [ "$(stat -c %a "$CONF")" = 600 ]; } && ok "kb.env written (0600) with project and owner ids" || bad "kb.env"
[ "$(stat -c %a "$HOME/.config/kb/pgpass")" = 600 ] && [ "$(stat -c %a "$HOME/.config/kb/app.pgpass")" = 600 ] && ok "password files are 0600" || bad "password file modes"
[ "$(docker inspect -f '{{.State.Running}}' "$KB_CONTAINER" 2>/dev/null)" = true ] && ok "container is running" || bad "container"
[ "$(jq '.hooks | keys | length' "$S")" = 3 ] && [ "$(jq -r '.permissions.allow[0]' "$S")" = "Bash(ls:*)" ] && jq -e '.hooks.SessionStart | map(.hooks[].command) | any(. == "echo mine")' "$S" >/dev/null \
  && ok "hooks merged: 3 events, existing settings and the user's own hook kept" || bad "hooks merge: $(cat "$S")"
[ -L "$T/bin/kb" ] && ok "command link created" || bad "link"
[[ "$out" == *"loaded: "* ]] && [[ "$out" == *"Canary sentinel"* || "$out" == *"kb.canary.sentinel"* ]] && ok "areas loaded and the sentinel entry is searchable" || bad "install output: $(printf '%s' "$out" | tail -15)"
N1=$("$T/bin/kb" stats | awk '$2=="active" {print $3}')

out="$("$HERE/scripts/install.sh" --project demo --hooks-file "$S" --link "$T/bin" --no-embed 2>&1)"; rc=$?
{ [ $rc = 0 ] && [[ "$out" == *"container exists"* && "$out" == *"project already has areas"* ]] && [ "$("$T/bin/kb" stats | awk '$2=="active" {print $3}')" = "$N1" ] \
  && [ "$(jq '[.hooks[][] | .hooks[].command | select(contains("/bin/kb "))] | length' "$S")" = 3 ]; } && ok "second run is idempotent (nothing duplicated)" || bad "re-run rc=$rc: $(printf '%s' "$out" | tail -8)"
ls "$T"/proj/.claude/settings.json.bak-* >/dev/null 2>&1 && ok "settings.json backed up before merging" || bad "no backup of settings.json"

# cron block, through a stub crontab (never the real one): $HOME/.local/bin comes first in the scripts' PATH
mkdir -p "$HOME/.local/bin"; : > "$T/cron"
cat > "$HOME/.local/bin/crontab" <<STUB
#!/usr/bin/env bash
if [ "\$1" = "-l" ]; then cat "$T/cron"; else d=\$(cat); printf "%s\\n" "\$d" > "$T/cron"; fi   # like the real one: read all input first
STUB
chmod +x "$HOME/.local/bin/crontab"; echo "0 1 * * * /usr/bin/true  # somebody else's job" > "$T/cron"
"$HERE/scripts/install.sh" --project demo --no-embed --cron >/dev/null 2>&1; "$HERE/scripts/install.sh" --project demo --no-embed --cron >/dev/null 2>&1
{ [ "$(grep -c 'ops/backup.sh' "$T/cron")" = 1 ] && grep -q "somebody else" "$T/cron" && [ "$(grep -c '# >>> kb ops' "$T/cron")" = 1 ]; } && ok "--cron installs one managed block (replaced on re-run), other jobs kept" || bad "cron: $(cat "$T/cron")"

out="$("$HERE/scripts/install.sh" --project other --dry-run --no-container --no-embed --cron 2>&1)"; rc=$?
{ [ $rc = 0 ] && [[ "$out" == *"[dry-run]"* && "$out" == *"ops/backup.sh"* ]]; } && ok "--dry-run prints the plan and the cron block" || bad "dry-run rc=$rc: ${out:0:300}"

out="$("$HERE/scripts/uninstall.sh" --hooks-file "$S" --link "$T/bin" --dry-run 2>&1)"; [[ "$out" == *"[dry-run]"* && -f "$HOME/.config/kb/kb.env" && -L "$T/bin/kb" ]] && ok "uninstall --dry-run changes nothing" || bad "uninstall dry-run"
out="$("$HERE/scripts/uninstall.sh" --hooks-file "$S" --link "$T/bin" 2>&1)"; rc=$?
{ [ $rc = 0 ] && [ ! -e "$T/bin/kb" ] && [ "$(jq '[.. | .command? // empty | select(contains("/bin/kb "))] | length' "$S")" = 0 ] && jq -e '.hooks.SessionStart[0].hooks[0].command == "echo mine"' "$S" >/dev/null \
  && [ -f "$HOME/.config/kb/kb.env" ] && [ "$(docker inspect -f '{{.State.Running}}' "$KB_CONTAINER")" = true ]; } \
  && ok "default uninstall removes hooks and link, keeps the user's own hook, config and database"
{ ! grep -q 'ops/backup.sh' "$T/cron" && grep -q "somebody else" "$T/cron"; } && ok "uninstall removed the cron block and kept the other job" || bad "uninstall cron: $(cat "$T/cron")" || bad "uninstall rc=$rc: ${out:0:400} $(cat "$S")"
out="$("$HERE/scripts/uninstall.sh" --purge-data --yes 2>&1)"; rc=$?
{ [ $rc = 0 ] && ! docker inspect "$KB_CONTAINER" >/dev/null 2>&1 && ! docker volume inspect "$KB_VOLUME" >/dev/null 2>&1 && [ ! -d "$HOME/.config/kb" ]; } \
  && ok "--purge-data --yes removes container, volume and config" || bad "purge rc=$rc: ${out:0:400}"

echo; [ $fail -eq 0 ] && echo "INSTALL TESTS PASSED" || echo "INSTALL TESTS FAILED"
exit $fail
