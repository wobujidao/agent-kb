#!/usr/bin/env bash
# Seed a throw-away kb database with neutral sample entries (project "demo") through the public CLI, so the write
# path (quality gate, embeddings, supersede) is exercised too. Needs the environment prepared by run-tests.sh
# (KB_* variables, a migrated database, areas loaded). Fictional company, example.com, documentation IP ranges.
set -eu
KB="${KB:-$(cd "$(dirname "$0")/.." && pwd)/bin/kb}"
export KB_AUTHOR=seed KB_NO_HITS=1
add() { local out; out=$("$KB" add "$@" 2>&1) || { echo "seed: kb add failed: $out" >&2; exit 1; }; }

add --kind rule --priority core --key ops.production.change-confirmation --area process,security \
  --title "Ask for explicit confirmation before changing production" \
  --body "Any state-changing action on a production system (restart, config edit, schema migration, deletion) is shown first and executed only after an explicit yes from the owner. Read-only commands need no confirmation." \
  --keywords "production change confirmation yes прод боевой изменение подтверждение разрешение"
add --kind rule --priority core --key security.secrets.storage --area security \
  --title "Secrets live only in the password manager" \
  --body "Passwords, tokens and keys are never written into kb entries, chat or git. Name the password manager entry instead. A secret that shows up in a log or a scratch file is a leak: remove the copy and tell the owner." \
  --keywords "secret password token пароль токен секрет ключ хранилище"
add --kind procedure --key security.vault.fetch-secret --area security \
  --title "Getting a password with vault-cli" \
  --body "Run 'vault-cli get <entry> --field password' into a 0600 scratch file, use it, then shred the file. Never print the value in logs or chat." \
  --keywords "vault cli password manager fetch secret пароль менеджер паролей достать"
add --kind fact --key monitoring.server.access --area monitoring,infra \
  --title "Monitoring server: where the API token lives" \
  --body "The monitoring UI is https://monitoring.example.com (VPN only). The read-only API token is stored in the password manager under 'monitoring-api'. Read-only API calls need no confirmation." \
  --keywords "monitoring api token access мониторинг токен доступ апи где лежит"
add --kind fact --key ci.build-server.runner-count --area ci \
  --title "Build server runs 4 CI runners" \
  --body "Host build-1.example.com runs 4 CI runners; more would starve the disk cache." \
  --keywords "ci build runner count раннер сборка количество"
add --kind fact --key net.office.vpn-endpoint --area infra \
  --title "Office VPN endpoint is vpn.example.com (203.0.113.10)" \
  --body "Clients connect to vpn.example.com, UDP 51820, address 203.0.113.10. Split tunnel: only 198.51.100.0/24 is routed through it." \
  --keywords "vpn endpoint office впн подключение офис"
add --kind decision --key db.main.engine --area db \
  --title "PostgreSQL is the primary database engine" \
  --body "All new services use PostgreSQL. Other engines need a written exception from the owner." \
  --keywords "database postgres engine база данных движок постгрес"
add --kind lesson --key release.schedule.friday-freeze --area process \
  --title "Releases stop on Friday at 14:00" \
  --body "A Friday evening release caused a weekend outage once. Releases after 14:00 on Fridays wait until Monday." \
  --keywords "release friday freeze релиз пятница заморозка"
add --kind pointer --key docs.runbook.location --area process \
  --title "Runbooks live in the wiki" \
  --body "Operational runbooks are at https://wiki.example.com/runbooks (read-only mirror in the docs repository)." \
  --keywords "runbook wiki documentation ранбук вики документация где"
add --kind state --key kb.migration.next-step --area kb \
  --title "Review the imported entries before switching the hooks on" \
  --body "NEXT: read every state and owner entry once, then enable the SessionStart hook." \
  --keywords "migration review next step миграция проверка следующий шаг"
add --kind fact --key kb.canary.sentinel --area kb,monitoring \
  --title "Canary sentinel entry for kb monitoring" \
  --body "ops/canary.sh and ops/restore-drill.sh look for this entry with a fixed query. Do not archive it." \
  --keywords "canary sentinel monitoring probe канарейка сентинел проверка"
add --kind rule --key owner.pref.reply-style --area people --author owner --source "TG 1001" \
  --title "Owner wants short answers: decision first, then one question" \
  --body "Lead with the decision and what was already done; ask at most one question and give a recommendation with it." \
  --keywords "reply style short answer owner preference ответ коротко кратко стиль"

# a superseded pair: history, `search --all`, the one-active-per-key rule
id=$("$KB" list --kind fact | sed -n 's/^#\([0-9]*\).* ci\.build-server\.runner-count: .*/\1/p')
"$KB" supersede "$id" --body "Host build-1.example.com runs 10 CI runners after the disk upgrade." \
  --title "Build server runs 10 CI runners" --keywords "ci build runner count раннер сборка количество десять" >/dev/null
echo "seeded: $("$KB" stats | tr '\n' ';')"
