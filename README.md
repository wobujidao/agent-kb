# kb — a knowledge database for coding agents

**English** · [Русский](README.ru.md)

[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)
[![PostgreSQL 18](https://img.shields.io/badge/PostgreSQL-18-336791?logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![pgvector](https://img.shields.io/badge/pgvector-semantic%20search-blueviolet)](https://github.com/pgvector/pgvector)
[![Python 3.11+](https://img.shields.io/badge/python-3.11%2B-3776AB?logo=python&logoColor=white)](https://www.python.org/)
[![Claude Code hooks](https://img.shields.io/badge/Claude%20Code-hooks-d97757)](https://docs.claude.com/en/docs/claude-code/hooks)

`kb` is a small, self-hosted knowledge base for AI coding agents (built and measured with Claude Code; the CLI is
plain, so any agent that can run a shell command can use it). It replaces the pile of Markdown memory files an agent
accumulates over months with **one Postgres database, one CLI and three hooks**: the harness puts the right
knowledge in front of the agent instead of hoping the agent remembers to look.

* Postgres 18 + `pgvector` + `pg_trgm`: lexical, fuzzy and semantic search in one query path
* a local multilingual embedding service (no API calls, nothing leaves the machine)
* a CLI (`kb`) and Claude Code hooks: `SessionStart`, `UserPromptSubmit`, `SubagentStart`
* a lifecycle: one active entry per subject, supersede instead of duplicate, review dates, audit log, no silent deletion
* an inbox that archives every message from the owner verbatim, so nothing they said is lost
* long documents (reports, journals, incident write-ups) with version history and chunked semantic search
* ops scripts: backups with a restore drill, a canary, a nightly export, a weekly hygiene run by a headless agent,
  optional Zabbix monitoring

Docs in other languages: [README.ru.md](README.ru.md) (Russian).

## Contents

* [Quick start](#quick-start)
* [The problem](#the-problem)
* [How it compares to Markdown memory](#how-it-compares-to-markdown-memory)
* [Measured result](#measured-result-on-one-deployment)
* [Architecture](#architecture) (component, sequence, lifecycle and data-model diagrams)
* [Requirements](#requirements)
* [Install](#install) (automatic script or manual steps)
* [Configuration reference](#configuration-reference)
* [Daily usage](#daily-usage)
* [How the hooks behave](#how-the-hooks-behave)
* [Operations](#operations) (backups, restore drill, canary, nightly, weekly hygiene, Zabbix)
* [Migrating from Markdown memory](#migrating-from-markdown-memory)
* [Measuring it yourself](#measuring-it-yourself)
* [Tests](#tests)
* [Troubleshooting and FAQ](#troubleshooting-and-faq)
* [Pitfalls we hit](#pitfalls-we-hit-each-cost-time)
* [Security model](#security-model)
* [Repository layout](#repository-layout), [License](#license)

---

## Quick start

Prerequisites: Linux, Docker, [`uv`](https://docs.astral.sh/uv/), `curl`, `jq`, `git` (details: [Requirements](#requirements)).
Five commands from zero to a working knowledge base for one project (replace `<repo-url>` with the URL you cloned from):

```bash
git clone <repo-url> ~/kb                                   # 1. get the code
mkdir -p ~/my-agent-project && cd ~/my-agent-project       #    the project your agent works in
~/kb/scripts/install.sh --project myproject --hooks-file .claude/settings.json   # 2. DB, schema, embeddings, hooks (idempotent)
~/kb/bin/kb -p myproject add --kind fact --key net.office.vpn --area infra \
    --title "Office VPN endpoint is vpn.example.com" --body "UDP 51820, address 203.0.113.10." --keywords "vpn endpoint"   # 3. first entry
~/kb/bin/kb -p myproject hint "how do I connect to the office vpn"                              # 4. what the hook would inject
~/kb/tests/run-tests.sh                                     # 5. self-test in a throw-away database (optional, a few minutes)
```

Step 2 prints what it does at every stage, takes several minutes the first time (it downloads the ~2.3 GB embedding model)
and can be re-run safely. Add `--dry-run` to see the plan without changing anything. Afterwards allow the CLI in your
agent's permissions (`Bash(~/kb/bin/kb:*)`) and paste [`examples/MEMORY-snippet.md`](examples/MEMORY-snippet.md) into
`MEMORY.md`. Remove everything again with `scripts/uninstall.sh` ([flags](#install)).

---

## The problem

Agent memory kept as Markdown files does not scale. What we saw when a long-running agent's memory grew:

1. **The header is paid on every request.** `CLAUDE.md` + `MEMORY.md` are loaded into context for every turn. At
   ~25-30 KB (~8k tokens) that is a real recurring cost, and it only grows.
2. **Most of the knowledge is unfindable.** In the largest memory we measured, 1,839 files / 8.9 MB, **91 % of the
   files were not referenced from the index**, so a session never saw them unless it happened to grep. 90 % had not
   been touched in 30 days. One journal file was 855 KB (~250k tokens): it cannot be read whole.
3. **No lifecycle.** New rules get added and old ones never retire, so two rules contradict each other and the model
   "may pick one arbitrarily". Instruction-following also degrades with the instruction count.
4. **No trust model.** Nothing tells the agent which note was written by the human and which was its own guess three
   weeks ago.

`kb` changes four things:

1. **The harness injects, the agent does not have to remember to look.** A `SessionStart` hook prints a compact map
   plus the core rules and open items; a `UserPromptSubmit` hook searches every message and injects the full text of
   the one or two best entries plus the ids of the rest.
2. **One active entry per subject, enforced by the database** (a unique index on `(project, topic_key)` where
   `status = 'active'`). A changed rule *supersedes* the old one (old: `superseded`, `valid_to`, `superseded_by`).
   It cannot sit beside it.
3. **A lifecycle.** Review dates by kind, a report-only gardener, a full history of every change, human-authored
   entries that only change with a citation of the human's message.
4. **A CLI, not an MCP server.** An MCP server's tool schemas are paid on every request; a CLI costs nothing until
   it is called.

## How it compares to Markdown memory

| | Markdown memory files | kb |
|---|---|---|
| Cost per request | whole index (`MEMORY.md`, `CLAUDE.md`) paid on every turn; grows with every note | a small map + core rules at session start; entries are fetched only when relevant |
| Finding a fact | the agent must remember to grep or open the right file; unindexed files are invisible | hybrid search (lexical, fuzzy, semantic) runs on every message; the harness injects the best entries |
| Another language than the notes | grep misses it | multilingual embeddings + `keywords` in the human's words |
| Contradicting rules | nothing prevents two files saying opposite things | unique active entry per `(project, topic_key)`; a change is a `supersede` |
| Stale knowledge | invisible until it bites | review dates, REVIEW DUE queue, `kb verify`; nothing is silently dropped or expired |
| Provenance and trust | none: who wrote this, and when? | `author`, `source`, status, validity interval, audit log; hints are framed as unverified unless `author=owner` |
| History | whatever git remembers, if the notes are in git | every change is an event; superseded entries stay searchable (`search --all`, `history`) |
| What the human said | lost unless the agent wrote it down | verbatim inbox archive + a weekly pass that turns it into entries or proposals |
| Long reports | pile of files | `kb doc`: versions, chunked semantic search |
| Safety of the agent's writes | an agent can rewrite or delete any file | runtime role has no DELETE/DDL; owner entries need the owner's message reference to change |
| Setup and upkeep | none | a container, an embedding service, cron jobs, a CLI to keep working (the price) |

**When Markdown is enough:** a short-lived project, a few dozen notes, one person, nothing contradicting. Keep `README`,
architecture docs, API specs and `CLAUDE.md` as files in git in any case: they change in the same commits as the code.
kb is for the knowledge that outlives a session and does not fit in a header.

## Measured result (on one deployment)

> All numbers below were measured on **one deployment**: one human, one agent model (Sonnet), a corpus of a few hundred
> entries, 20-30 questions per run. They show that the approach works and what shape the gain has, not what *you*
> will get. Build your own held-out set ([Measuring it yourself](#measuring-it-yourself)) before you believe anything, including this.

**Held-out benchmark.** 30 new questions (facts, stale facts, rules, owner statements, voice-style questions in
another language than the entries) written by a separate agent from the *archived Markdown only*, never from kb. Both
arms started cold; grading was blind, by a separate model.

| | Markdown memory | kb |
|---|---|---|
| correct | 57 / 60 | **60 / 60** |
| steps (agent turns) | 76 | **43** |
| input tokens | 1.73 M | **1.17 M (-32 %)** |
| answers in a single step | 4 | **24** |

kb won exactly where stale data lives: outdated facts that were still written down in the Markdown files.

**Earlier, smaller runs** (20 questions from the same corpus): equal accuracy (20/20), 53 steps -> 38 with lexical
search only, -> 26 steps and -44 % input tokens after switching to a retrieval-trained embedding model.

**Semantic search: the model matters more than having vectors.** Rank of the correct entry for 6 conversational
non-English queries against English entries:

| model | ranks |
|---|---|
| `paraphrase-multilingual-mpnet-base-v2` | 29, 191, 175, 18, 90, 20 (useless) |
| `multilingual-e5-large`, title + keywords embedded | 21, 1, 1, 1, 1, 1 |
| `multilingual-e5-large`, full text with body embedded | 33, 1, 7, 1, 3, 1 |

**Migration.** 90 memory files (526 KB) became 360 atomic entries (206 KB, -61 %) plus 28 logged drops, done by four
batch agents and an importer; review took one to two hours.

**Costs, honestly.** A container, an embedding service (~2.7 GB RAM), cron jobs and a CLI to keep alive; about 0.3 s
per prompt for the hook (cold start of the CLI) plus ~0.07 s for the vector; the migration is real work; recall depends
on keywords written in the *human's* words (entries written lazily in one language are missed by people who ask in
another); one-active-per-key does not prevent two *different* keys from contradicting each other (that needs the periodic
review). The fixed header does not shrink by itself: the saving comes from moving content out of `CLAUDE.md` / `MEMORY.md`
into kb, which is a deliberate step.

## Architecture

### Component diagram

```mermaid
flowchart LR
  subgraph session["Agent session (Claude Code)"]
    prompt["User prompt"]
    hooks["Hooks: SessionStart, UserPromptSubmit, SubagentStart"]
    shell["Agent shell commands"]
  end
  cli["kb CLI (bin/kb)"]
  subgraph store["Docker: Postgres 18"]
    pg[("kb database: pgvector + pg_trgm")]
  end
  embed["kb-embed service (e5-large, 127.0.0.1:8411)"]
  subgraph jobs["Scheduled jobs (ops/)"]
    nightly["nightly.sh: gardener report, embed-missing, export + git"]
    backup["backup.sh"]
    drill["restore-drill.sh"]
    canary["canary.sh"]
    weekly["weekly-hygiene.sh: headless agent"]
  end
  sftp[("sftp backup target (optional)")]
  zbx["Zabbix or any file-based monitor (optional)"]

  prompt --> hooks
  hooks --> cli
  shell --> cli
  cli -->|"role kb_app: no DELETE, no DDL"| pg
  cli -->|"vectors for queries and entries"| embed
  nightly --> cli
  weekly --> cli
  canary --> cli
  backup -->|"pg_dump, admin role"| pg
  backup --> sftp
  drill --> sftp
  drill -->|"scratch database"| pg
  backup -.->|"status files"| zbx
  drill -.-> zbx
  canary -.-> zbx
  weekly -.-> zbx
```

### One prompt through the hook

```mermaid
sequenceDiagram
  autonumber
  participant U as Owner
  participant C as Claude Code
  participant H as kb hook-prompt
  participant E as kb-embed
  participant D as Postgres

  U->>C: message
  C->>H: UserPromptSubmit event (JSON on stdin)
  H->>D: archive owner message in kb_inbox (secrets redacted)
  H->>E: embed "query: message"
  E-->>H: 1024-dim vector (or timeout: lexical only)
  H->>D: lexical + fuzzy + vector search
  D-->>H: ranked entries
  H-->>C: additionalContext: full text of the best 1-2, ids of the rest
  C->>C: model answers with the hints in context
  Note over H,C: any failure becomes one warning line, exit code 0
```

### Entry lifecycle

```mermaid
stateDiagram-v2
  [*] --> proposed: add --propose (or owner entry without a source)
  [*] --> active: add
  proposed --> active: approve with the owner's message ref
  proposed --> archived: reject
  active --> active: update, verify
  active --> superseded: supersede (new entry on the same key)
  active --> archived: archive with a note
  active --> ReviewDue: review_by passed
  ReviewDue --> active: verify
  ReviewDue --> superseded: supersede
  superseded --> [*]
  archived --> [*]
```

`ReviewDue` is not a stored status: the entry stays `active` and is merely reported (REVIEW DUE in the SessionStart map and
in `kb review-queue`). The `expired` status exists in the schema but nothing ever sets it automatically.

### Data model

```mermaid
erDiagram
  kb_entry ||--o{ kb_event : "audit log"
  kb_entry |o--o| kb_entry : "superseded_by"
  kb_entry }o--o{ kb_doc : "doc_ids"
  kb_doc ||--o{ kb_doc_version : "old versions"
  kb_doc ||--o{ kb_doc_chunk : "chunks with vectors"
  kb_doc ||--o{ kb_doc_event : "audit log"

  kb_entry {
    bigint id PK
    text project
    text kind
    text topic_key
    text_array area
    text title
    text body
    text keywords
    text author
    text status
    date review_by
    vector embedding
  }
  kb_event {
    bigint id PK
    bigint entry_id FK
    text action
    text actor
  }
  kb_inbox {
    bigint id PK
    text project
    text channel
    text msg_id
    text author_id
    text text
    text transcript
    timestamptz processed_at
  }
  kb_areas {
    text project PK
    text name PK
    text description
  }
  kb_doc {
    bigint id PK
    text project
    text slug
    text kind
    text body
    int version
    text status
  }
  kb_doc_version {
    bigint doc_id FK
    int version
    text body
  }
  kb_doc_chunk {
    bigint id PK
    bigint doc_id FK
    int version
    int ordinal
    text text
    vector embedding
  }
  kb_doc_event {
    bigint id PK
    bigint doc_id FK
    text action
  }
```

`kb_inbox` and `kb_areas` hang off the `project` column, not off a foreign key; `kb_migration` (applied schema versions)
is omitted. Every table above is insert/update-only for the runtime role.


| Component | What it is |
|---|---|
| `bin/kb` | the CLI (a `uv` single-file script, psycopg 3): search, write path, lifecycle, hooks, inbox, docs, export, migrate |
| `bin/kb-embed` | embedding service (fastembed, `intfloat/multilingual-e5-large`, 1024-dim) on `127.0.0.1:8411` |
| `schema/NNN-*.sql`, `schema/grants.sql` | numbered migrations applied by `kb migrate`; privileges re-asserted on every migrate |
| Postgres 18 + pgvector + pg_trgm | the store; one database, projects separated by a `project` column (`global` is visible to all) |
| roles `kb` / `kb_app` | `kb` = admin (migrations, backups); `kb_app` = runtime role: SELECT/INSERT/UPDATE only, **no DELETE, no TRUNCATE, no DDL** |
| hooks | `SessionStart` (map + core rules + open items + review-due), `UserPromptSubmit` (hints), `SubagentStart` (core rules for subagents) |
| inbox (`kb_inbox`) | verbatim archive of messages from the configured owner(s), secrets redacted, never injected, searchable on demand |
| review queue | active entries past `review_by`: they stay valid (nothing expires by itself) and show as REVIEW DUE until verified or superseded |
| documents (`kb_doc`) | long texts with versions and chunk embeddings; entries link to them with `--doc` |
| `ops/` | container, backup, restore drill, canary, nightly, weekly hygiene, importer, Zabbix helpers |

### Entry model

`kb_entry`: `project`, `kind` (`rule` `decision` `fact` `procedure` `lesson` `pointer` `state` `stand`), `topic_key`
(`domain.subject.aspect`), `area[]`, `title` (<= 160), `body` (<= 1500), `why`, `keywords`, `source`, `author`,
`priority` (`core`/`normal`/`low`), `status` (`proposed`/`active`/`superseded`/`archived`/`expired`), `valid_from/to`,
`review_by`, `last_verified`, hit counters (`hits_injected` by hooks, `hits_used` by `kb show`), `embedding vector(1024)`.
`kb_event` is an append-only audit log; `kb_areas` is the controlled vocabulary of areas per project.

Default review periods: state 14 d, lesson/fact 90 d, procedure/pointer 180 d, decision 365 d, rule/stand none
(a `stand` is a temporary live thing and requires an explicit `--review-by`).

### Search

Hybrid, in one function used by the CLI and the hooks:

* **lexical**: full-text search with 6-character prefix stems and Russian/English stop words (including spoken filler);
* **entity boost**: tokens containing digits, dashes or dots (`build-2`, `203.0.113.7`) are matched whole and add +3;
* **fuzzy**: `pg_trgm` word similarity >= 0.45 on title + keywords, to survive voice-transcription typos;
* **semantic**: cosine similarity of the `e5` embedding of `"passage: " + title + keywords` (the query is embedded as
  `"query: " + text`).

Lexical and vector lists are fused by reciprocal rank (k = 20). An entry is kept if it is lexically relevant or
semantically close (cosine >= `KB_VEC_MIN`, default 0.82); its full text is injected when an entity matched, cosine >=
`KB_VEC_STRONG` (0.85) or the lexical hit is strong. The per-prompt budget is 2,400 characters, at most 2 full entries.
If the embedding service is down, search degrades to lexical only and the hint says so; it never fails the prompt.

### Hooks never break the session

Any exception in a hook becomes **one visible line** (`KB unavailable (...): grep <export dir>/<project>--*.md`), a
line in `$KB_STATE_DIR/hook-errors.log`, exit code 0, and a watchdog (`KB_HOOK_WATCHDOG`, 8 s) bounds the runtime.
Messages from the owner are never lost: if the database is down they go to a 0600 spool file and are replayed on the
next good call.

## Requirements

* Linux (tested on Ubuntu 24.04) with **Docker** (for Postgres; any Postgres 18 with `pgvector` and `pg_trgm` works, the
  ops scripts assume the container)
* [`uv`](https://docs.astral.sh/uv/) (runs the single-file Python scripts and installs their dependencies)
* ~3 GB RAM and ~2.5 GB disk for the embedding model; the DB itself needs ~0.5 GB
* `bash`, `curl`, `jq`, `git`; `psql` on the host for `ops/canary.sh`
* for the weekly hygiene run: the `claude` CLI (Claude Code) with a model you are allowed to run unattended

## Install

### Automatic install (recommended)

`scripts/install.sh` does the ten steps below in order, is **idempotent** (safe to re-run; it never overwrites an existing
config, container, areas or entry), prints a heading and the result of every step, and ends with a verification.

```bash
~/kb/scripts/install.sh --project myproject --hooks-file ~/my-agent-project/.claude/settings.json
~/kb/scripts/install.sh --help
```

| Flag | Meaning |
|---|---|
| `--project NAME` | project the entries live under (default `myproject`); written to `kb.env` as `KB_PROJECT` |
| `--owner-ids A,B` | user ids whose channel messages go to the inbox (default: none, inbox off); written to `kb.env` |
| `--hooks-file PATH` | merge the three hooks into this `settings.json` (a hook that already calls this `kb` is left alone; the old file is saved as `PATH.bak-<time>`). Without it the JSON is only printed |
| `--link DIR` | symlink `bin/kb` into `DIR` (e.g. `~/.local/bin`) |
| `--areas FILE` | load your own area vocabulary SQL instead of the example |
| `--no-container` | use the database `KB_DB_*` / `KB_DSN` point to; do not create the Postgres container |
| `--no-embed` | do not install the `kb-embed` systemd user unit (you run `bin/kb-embed` yourself, e.g. no systemd) |
| `--cron` | install the ops cron block (backup, nightly, restore drill, canary, weekly hygiene) between marker comments; re-running replaces it |
| `--dry-run` | print what would be done, change nothing |

> **Shared host?** If a container named `kb-postgres` already exists, the installer reuses it. To run a separate instance, set your own `KB_CONTAINER`, `KB_VOLUME` and `KB_DB_PORT` on the first run.

Settings such as `KB_DB_PORT`, `KB_CONTAINER`, `KB_VOLUME` can be given in the environment of the first run
(`KB_DB_PORT=5440 scripts/install.sh --project shop`); they are written into `kb.env`.

`scripts/uninstall.sh` removes what the installer created, least destructive first:

| Flag | Effect |
|---|---|
| *(none)* | removes the embedding unit, the cron block; **keeps** the database, config and all data |
| `--hooks-file PATH` | takes the kb hooks out of this `settings.json` (backup saved) |
| `--link DIR` | removes `DIR/kb` if it points into this repository |
| `--remove-container` | stops and removes the Postgres container (the data volume stays) |
| `--purge-data` | also deletes the volume, config, state and export directories. Irreversible; asks you to type the volume name unless `--yes`. Backups are never deleted |
| `--dry-run`, `--yes` | preview; skip the prompts |

### Manual install, step by step

Use this when you want to understand or customise each step. All commands assume the repository is at `~/kb` (any path
works). Commands marked *(admin)* use the superuser role.

**Step 1. Configuration file.**

```bash
mkdir -p ~/.config/kb && chmod 700 ~/.config/kb
cp ~/kb/kb.env.example ~/.config/kb/kb.env && chmod 600 ~/.config/kb/kb.env
$EDITOR ~/.config/kb/kb.env      # at minimum: KB_PROJECT or KB_PROJECT_MAP, KB_OWNER_IDS
```

Every line is optional and commented out with its default; the [Configuration reference](#configuration-reference) documents each variable.

**Step 2. The database container.**

```bash
~/kb/ops/container.sh            # first run: generates the admin password file, creates the container
```

This creates `~/.config/kb/pgpass` (mode 0600; store a copy in your secret manager), a named volume and the container
`kb-postgres` (image `pgvector/pgvector:pg18`, bound to `127.0.0.1:5439`, 768 MB memory limit, capped logs,
`restart unless-stopped`). Running it again on an existing container *re-creates* it safely (dump first, rollback on
failure). `ops/container.sh --print` shows the exact `docker run` command.

**Step 3. Roles and schema.** *(admin)*

```bash
~/kb/bin/kb migrate              # applies schema/000..007, creates role kb_app, generates ~/.config/kb/app.pgpass (0600)
~/kb/bin/kb migrate --status     # applied / pending
```

`kb migrate` applies each `schema/NNN-*.sql` in its own transaction, then re-asserts `schema/grants.sql` and syncs the
`kb_app` password from the file. The password never appears in a SQL file. Store a copy of `app.pgpass` in your secret
manager too. (Migration `005` is marked `kb:after-deploy` and only runs with `--with-deferred`: it drops a legacy
column; on a fresh install you can ignore it.)

**Step 4. The embedding service.**

```bash
mkdir -p ~/.config/systemd/user
cp ~/kb/examples/kb-embed.service ~/.config/systemd/user/     # edit ExecStart to ~/kb/bin/kb-embed
systemctl --user daemon-reload && systemctl --user enable --now kb-embed
loginctl enable-linger "$USER"
curl -s http://127.0.0.1:8411/health                           # {"model": "intfloat/multilingual-e5-large", "dim": 1024}
```

The first start downloads ~2.3 GB of model files into `~/.cache/kb-embed`. Use a **retrieval-trained** model (e5 family);
sentence-similarity models rank jargon queries far down ([Measured result](#measured-result-on-one-deployment)). Changing the model means a new vector dimension
in the schema and recalibrated thresholds (`KB_VEC_MIN`).

**Step 5. Area vocabulary.** Pick 15-25 coarse areas for your project *before* anything is written. Edit and apply the
example *(admin)*:

```bash
$EDITOR ~/kb/examples/areas.example.sql                        # replace the project name 'demo'
docker exec -i kb-postgres psql -U kb -d kb < ~/kb/examples/areas.example.sql
~/kb/bin/kb -p myproject areas
```

**Step 6. The CLI.** `bin/kb` is a `uv` script (`uv` resolves psycopg on first run). Agents do not have `~/bin` on their
PATH, so hooks and docs always use the **full path**. Optionally link it for yourself:
`ln -s ~/kb/bin/kb ~/.local/bin/kb`. Smoke test: `~/kb/bin/kb -p myproject stats`.

**Step 7. Add the first entry and the canary sentinel.**

```bash
KB_PROJECT=myproject ~/kb/bin/kb add --kind fact --key kb.canary.sentinel --area kb,monitoring \
  --title "Canary sentinel entry for kb monitoring" \
  --body "ops/canary.sh and ops/restore-drill.sh look for this entry with a fixed query. Do not archive it." \
  --keywords "canary sentinel monitoring probe"
```

**Step 8. Hooks.** Put the hooks into the project's `.claude/settings.json` (or `~/.claude/settings.json`); template in
[`examples/claude-settings.hooks.json`](examples/claude-settings.hooks.json):

```json
{
  "hooks": {
    "SessionStart":     [{ "matcher": "startup|resume|clear|compact",
                           "hooks": [{ "type": "command", "command": "KB_PROJECT=myproject /path/to/kb/bin/kb core --hook", "timeout": 10 }] }],
    "UserPromptSubmit": [{ "hooks": [{ "type": "command", "command": "KB_PROJECT=myproject /path/to/kb/bin/kb hook-prompt", "timeout": 10 }] }],
    "SubagentStart":    [{ "hooks": [{ "type": "command", "command": "KB_PROJECT=myproject /path/to/kb/bin/kb subagent-context", "timeout": 10 }] }]
  }
}
```

Also allow the CLI in **every** permission profile the agent runs under (interactive, headless, CI, subagents), e.g.
`"Bash(/path/to/kb/bin/kb:*)"`. If the agent cannot run `kb`, the KB is invisible and answers say "not found".

**Step 9. Teach the agent.** Add the short block from [`examples/MEMORY-snippet.md`](examples/MEMORY-snippet.md) to
`MEMORY.md` (or `CLAUDE.md`): how to search, how to write, one rule per key, never secrets. Keep it to ~10 lines; the
SessionStart hook repeats the essentials every session.

**Step 10. Schedule the ops jobs** ([Operations](#operations)): copy [`examples/crontab.example`](examples/crontab.example).

**Step 11. Run the tests** ([Tests](#tests)) before you trust any change to `bin/kb`: it *is* the live hook.

## Configuration reference

Everything is an environment variable. `bin/kb` also reads `$KB_CONFIG_DIR/kb.env` (or `$KB_ENV_FILE`) itself, because
hooks run without a login shell; the ops scripts source the same file. **The real environment wins over the file.**
In the file `~` and `$HOME` are expanded by the shell scripts; the Python CLI expands any `$VAR`. Passwords never go
into the file.

| Variable | Default | Meaning |
|---|---|---|
| `KB_HOME` | repo root | where `schema/` lives |
| `KB_CONFIG_DIR` | `~/.config/kb` | `kb.env` and the password files |
| `KB_ENV_FILE` | `$KB_CONFIG_DIR/kb.env` | alternative config file |
| `KB_STATE_DIR` | `~/.local/state/kb` | `hook-errors.log`, inbox spool, status files, garden / weekly reports |
| `KB_EXPORT_DIR` | `~/.local/share/kb/export` | Markdown mirror (`kb export`, nightly). **Dedicated directory**: `export` removes `*.md` there |
| `KB_BACKUP_DIR` | `~/.local/share/kb/backups` | local backup sets |
| `KB_BIN` | path `bin/kb` was started as | the command agents are told to run |
| `KB_DB_HOST`, `KB_DB_PORT` | `127.0.0.1`, `5439` | database address |
| `KB_DB_NAME` | `kb` | database name |
| `KB_DB_ADMIN_USER` | `kb` | superuser role name |
| `KB_ADMIN_PGPASS` | `$KB_CONFIG_DIR/pgpass` | admin password file (0600) |
| `KB_APP_PGPASS` | `$KB_CONFIG_DIR/app.pgpass` | `kb_app` password file (0600, generated by `kb migrate`) |
| `KB_DSN` | - | full libpq DSN; overrides all of the above (tests, restore drill) |
| `KB_ADMIN` | - | `1` = run any command as the admin role |
| `KB_PROJECT` | - | project of this process (wins over the map) |
| `KB_PROJECT_MAP` | - | `/path/a=proj-a;/path/b=proj-b`: project by working directory (longest prefix) |
| `KB_DEFAULT_PROJECT` | `global` | when nothing matches |
| `KB_AUTHOR` | `agent` | author / audit actor of this process (jobs set their own) |
| `KB_OWNER_IDS` | empty | comma-separated user ids whose channel messages are archived in the inbox. Empty = archive off |
| `KB_INBOX_PROJECT` | current project | project of inbox rows |
| `KB_REF_REGEX` | `\b(?:TG\|MSG)\s*#?\d{3,}\b` | what counts as a message reference in `--source` / `kb approve --source` |
| `KB_KEYWORDS_REQUIRE_REGEX` | empty (off) | regex `--keywords` must match (lower-cased), e.g. `[а-яё]` to demand Cyrillic words |
| `KB_KEYWORDS_REQUIRE_HINT` | generic text | wording of the gate's error message |
| `KB_EMBED_URL` | `http://127.0.0.1:8411/embed` | embedding endpoint |
| `KB_EMBED_HEALTH_URL` | derived from `KB_EMBED_URL` | health endpoint used by the canary |
| `KB_VEC_MIN`, `KB_VEC_STRONG` | `0.82`, `0.85` | cosine thresholds (tuned for e5-large; recalibrate per model) |
| `KB_HOOK_MIN_RANK`, `KB_HOOK_FULL_RANK` | `0.3`, `0.6` | lexical thresholds for hints |
| `KB_CORE_CAP` | `8000` | max characters injected at SessionStart (the hook hard cap is 10,000) |
| `KB_HOOK_WATCHDOG` | `8` | seconds before a hook gives up with a warning line |
| `KB_NO_HITS` | - | `1` = do not count hits (maintenance jobs, tests) |
| `KB_DEBUG` | - | `1` = print scores next to search results |
| `KB_DOC_EMBED_NOW` | `32` | doc chunks embedded synchronously by `doc add/update`; the rest waits for `embed-missing` |
| `KB_DOC_EMBED_TIMEOUT` | `30` | seconds per batch of 16 chunks in `doc add/update`; raise on a slow CPU |
| `KB_CHUNK_TARGET` | `1500` | characters per doc chunk |
| `KB_DOC_VEC_MIN`, `KB_DOC_LEX_MIN` | `0.82`, `0.6` | doc-search thresholds |
| `KB_EMBED_MODEL`, `KB_EMBED_PORT`, `KB_EMBED_CACHE`, `KB_EMBED_THREADS` | e5-large, `8411`, `~/.cache/kb-embed`, `4` | for `bin/kb-embed` |
| `KB_CONTAINER`, `KB_IMAGE`, `KB_VOLUME`, `KB_CONTAINER_MEMORY` | `kb-postgres`, `pgvector/pgvector:pg18`, `kb-pgdata`, `768m` | for `ops/container.sh` and the ops scripts |
| `KB_STATUS_DIR` | `$KB_STATE_DIR/status` | status files `<job>.status` = `<epoch> ok\|fail <detail>`. For Zabbix use `/var/lib/kb-monitor` |
| `KB_BACKUP_LOCAL_DAYS` | `7` | local retention |
| `KB_BACKUP_SFTP_HOST` | empty | off-host target; empty = local backups only |
| `KB_BACKUP_SFTP_PORT`, `_USER`, `_KEY`, `_BASE` | `22`, `kb-backup`, `~/.ssh/kb_backup`, `/kb-backup/sets` | sftp target details |
| `KB_BACKUP_REMOTE_DAYS`, `KB_BACKUP_REMOTE_MONTHS` | `30`, `12` | remote retention: every set for N days + first set of each month for N months |
| `KB_CANARY_KEY`, `KB_CANARY_QUERY` | `kb.canary.sentinel`, `kb canary sentinel` | sentinel entry and the query that must find it |
| `KB_EXPORT_GIT` | `1` | nightly commits the export directory (its own git repo) when it changed |
| `KB_CLAUDE`, `KB_WEEKLY_MODEL`, `KB_WEEKLY_MAX_PASSES` | `claude`, `sonnet`, `5` | weekly hygiene run |
| `KB_WEEKLY_READ_PATHS` | `$KB_STATE_DIR/**` | globs the headless agent may `Read` |
| `KB_OWNER_LANGUAGE` | `English` | language of the questions the weekly report puts to the owner |
| `KB_IMPORT_AUTHOR` | `agent` | author of entries made by `ops/import.py` |

## Daily usage

### Kinds and keys

| kind | use for | default review |
|---|---|---|
| `rule` | must / never do (standing instructions) | none |
| `decision` | a settled choice between options | 365 d |
| `fact` | stable information: hosts, paths, who owns what | 90 d |
| `procedure` | how to do X, with commands | 180 d |
| `lesson` | a mistake and what to do instead | 90 d |
| `pointer` | where something lives (doc path, vault entry, URL) | 180 d |
| `state` | an open or pending item with a date (shows under OPEN ITEMS) | 14 d |
| `stand` | a live temporary thing that needs cleanup (needs `--review-by`) | explicit |

`topic_key` is `domain.subject.aspect`, lowercase, stable. **Name the subject, never the verdict**:
`ci.build-server.runner-count`, not `ci.build-server.no-more-runners`. Keys cannot be renamed and the verdict will
change. The CLI refuses keys containing verdict words (`no`, `never`, `must`, `always`, ...).

### Everyday commands

```bash
kb search <words>             # hybrid search; --all includes superseded/archived; --full prints bodies
kb show <id> [<id>...]        # full entries (counts as "used"), plus the documents they reference
kb list [--kind K] [--area A] [--status S] [--priority core]
kb history <key|id>           # the whole chain of one subject, old versions included

kb add --kind fact --key net.office.vpn --area infra --title "..." --body "..." --keywords "..." [--why "..."]
kb update <id> --body "..."   # better wording of the same rule
kb supersede <id> --body "..."          # the rule changed: old -> superseded, new entry on the same key
kb archive <id> --note "why"            # done or obsolete (owner entries need the owner's message ref in --note)
kb verify <id> --note "checked X"       # re-checked: pushes review_by forward by the kind's period
kb review-queue [--within 30]           # entries past review_by (still valid, never expired)
kb by-source "TG 1042"                  # has this message already been captured?
```

`kb add` refuses (exit 4) on the **quality gate**: a verdict in the key, an area outside the vocabulary, keywords not
matching `KB_KEYWORDS_REQUIRE_REGEX` (if set), a duplicate title (>= 0.45 trigram similarity; `--force` if it is truly
another rule), or an active entry already on that key (it shows the entry and the choices). The **secret gate** refuses
private keys, token-shaped strings and Bearer tokens in titles and bodies, naming the line but never echoing the value.

### Keywords are the human's words

Recall depends more on `--keywords` than on the model: put the words *people actually use when asking* there - other
languages, spoken variants, typos from voice transcription, hostnames. When a hint missed, the cheapest fix is
`kb update <id> --keywords "... the words that were used ..."`.

### Authority: owner entries

`author=owner` marks the human's own words. Such an entry needs `--source <message reference>` (a reference matching
`KB_REF_REGEX`, e.g. `TG 1042`); without it the entry is stored as `proposed`. Agents cannot update, supersede or archive
an owner entry without a reference. An ambiguous statement is added with `--propose` (optionally `--replaces <id>`), and
stays inactive until the owner says yes: `kb approve <id> --source "TG 1043"` activates it (and performs the supersede
if it replaces an entry). The SessionStart map shows `AWAITING OWNER: n proposed`.

### Review dates

Nothing ever expires by itself. An entry past `review_by` stays active and appears as **REVIEW DUE** in the SessionStart
map (count and oldest ids) and in `kb review-queue`. Re-check it against reality, then `kb verify <id>` (review pushed
forward) or `kb supersede <id>` if it changed.

### Hints and voice transcripts

The prompt hook sees only text. For a voice message the agent transcribes it and then runs
`kb hint --msg-id <message id> "<transcript>"`: it prints the same hints the hook would and stores the transcript on the
inbox row of that message. `kb hint "text"` also works for any text that never passed the hook.

### The inbox

Every message from a user id in `KB_OWNER_IDS` that arrives in a Claude Code channel tag
(`<channel source="..." chat_id="..." message_id="..." user_id="...">text</channel>`, as the Telegram channel plugin
produces) is stored verbatim in `kb_inbox` (secret-looking values replaced by `[REDACTED]`), **never injected into prompts**.
`kb inbox` (latest), `kb inbox --unprocessed` (oldest first), `kb inbox search <words>`, `kb inbox mark <id>... --note ...`,
`kb inbox --count`, `kb inbox --oldest-age`. The weekly hygiene run turns the inbox into entries and proposals, so a
rule stated once in chat three months ago does not vanish.

### Documents

Long text does not belong in an entry (limit 1,500 chars). Use `kb doc`:

```bash
kb doc add --slug incident-2026-01-db --title "Database outage, January" --kind incident --area db --file report.md
kb doc search "why did replication stop"      # hybrid search over chunks of the CURRENT version
kb doc update incident-2026-01-db --file report-v2.md --note "added timeline"   # new version; the old text is kept
kb doc show <id|slug> [--version N]    kb doc history <id|slug>    kb doc list    kb doc archive <id|slug>
kb add ... --doc 3,5                          # link entries to documents; `kb show` lists them
```

Doc kinds: `report research journal incident handoff note`. `README`, code architecture, API specs and `CLAUDE.md` stay as
files in git: they change in the same commits as the code. `kb search` prints up to three matching documents in a
separate section (`--no-docs` to skip); the hooks do not mention documents.

## How the hooks behave

* `SessionStart` (`kb core --hook`): areas with counts, **core** rules (title + 220 chars), `AWAITING OWNER`, `REVIEW DUE`,
  `OPEN ITEMS` (state/stand entries), `OFTEN USED`. Over `KB_CORE_CAP` the least important material is dropped first;
  core rules, awaiting-owner and review-due notes are never cut. Keep `core` small (a handful of red-line rules).
* `UserPromptSubmit` (`kb hook-prompt`): archives owner messages (inbox), then injects hints for the prompt, skipping
  machine notifications. Hints are framed as *"agent-written unless author=owner; verify anything surprising"*.
* `SubagentStart` (`kb subagent-context`): the core rules (short) plus how to use kb, <= 4,000 characters. Subagents
  otherwise never see the KB; they are told to report findings to the parent rather than write.

## Operations

All scripts read the same configuration ([Configuration reference](#configuration-reference)) and write a **status file** `<job>.status` (`<epoch> ok|fail
<detail>`, plus `<job>.last_ok`) in `KB_STATUS_DIR`, so any monitor that can read files can watch them.

| Script | Schedule (example) | What it does |
|---|---|---|
| `ops/backup.sh` | every 6 h | consistent snapshot: `pg_dumpall --globals-only` + `pg_dump -Fc` + `counts.txt` (rows per table per project, taken inside the *same* exported snapshot) + `SHA256SUMS`; optional sftp upload (`.partial`, renamed when complete, size-verified); retention local N days, remote N days + monthly keepers |
| `ops/restore-drill.sh` | weekly | fetches the **newest** set (from the remote if configured), verifies checksums, restores into a scratch DB, compares counts exactly, checks embeddings, runs a real `kb search` against the restored copy, drops it |
| `ops/canary.sh` | hourly | read-only: DB reachable as `kb_app`, embedding service healthy, no active entry without a vector, `kb hint "$KB_CANARY_QUERY"` finds the sentinel, no new lines in `hook-errors.log`; keeps a consecutive-failure counter |
| `ops/nightly.sh` | nightly | gardener report (changes nothing), `embed-missing`, `kb export` into `KB_EXPORT_DIR` and a git commit there if it changed: the history of your knowledge as diffs |
| `ops/weekly-hygiene.sh` | weekly | headless `claude -p`: processes the owner inbox in capped passes (oldest first), works the review queue against the live system (read-only), checks one area per week for contradictions, writes a report and a `state` entry for the next session |
| `ops/import.py` | once | imports migration JSONL ([Migrating](#migrating-from-markdown-memory)) with validation, collision handling, a secret check and a report |
| `ops/container.sh` | rarely | creates / safely re-creates the Postgres container |

### Backup and restore-drill flow

```mermaid
flowchart TD
  A["cron: backup.sh"] --> B["Open REPEATABLE READ transaction, export snapshot"]
  B --> C["pg_dump -Fc with that snapshot"]
  B --> D["counts.txt inside the same snapshot"]
  C --> E["SHA256SUMS: globals.sql, kb.dump, counts.txt"]
  D --> E
  E --> F{"KB_BACKUP_SFTP_HOST set?"}
  F -->|"yes"| G["sftp upload as set.partial, rename, verify sizes, prune by retention"]
  F -->|"no"| H["keep local set only"]
  G --> I["status file backup.status"]
  H --> I
  J["cron weekly: restore-drill.sh"] --> K["Fetch the NEWEST set (remote if configured)"]
  G -.-> K
  K --> L["Verify SHA256SUMS"]
  L --> M["Restore into scratch database"]
  M --> N["Recompute counts, compare with counts.txt"]
  N --> O["kb search against the restored copy finds the sentinel"]
  O --> P["Drop scratch database, write drill.status"]
```

### Backups to any sftp target

Set `KB_BACKUP_SFTP_HOST` (+ `_PORT`, `_USER`, `_KEY`, `_BASE`) in `kb.env`; with it unset only local sets are kept. The remote
account needs sftp only (key-only, ideally chrooted to the backup directory). Make the *remote* side immutable - filesystem
snapshots, object lock, a NAS with WORM snapshots - so a bug or a compromised host cannot prune history; the script
prunes only sets older than the retention it was told. `backup.sh` and `restore-drill.sh` take a lock so they never use the
remote at the same time. The sftp path is the one part of the scripts the bundled tests do not exercise (it needs an
sftp server).

### Canary and the restore drill need a sentinel

Add one ordinary entry (step 7) and keep it. Both scripts look it up by topic key, so a supersede does not break them.

### Weekly hygiene

The headless agent runs with `TELEGRAM_BOT_TOKEN=` (a nested agent must not steal a live channel poller),
`--strict-mcp-config`, `</dev/null`, `--no-session-persistence`, a budget cap per pass and an explicit tool allow-list:
`kb`, a few read-only probes (`ls`, `docker ps`, `systemctl status`, `ss`, `df`, `journalctl`), `Read` of
`KB_WEEKLY_READ_PATHS`, `Grep`, `Glob`; **denied**: `Edit`, `Write`, web access and the credential directories. The rule
"never touch the owner's words" is enforced **in the CLI**, not only in the prompt: when `KB_AUTHOR=weekly-hygiene`,
`update`/`supersede`/`archive` of an `author=owner` entry and every `approve`/`reject` are refused. The prompt is
`ops/weekly-hygiene.prompt.md`; `--dry-run` prints the exact command.

Several projects can share one database: run `ops/weekly-hygiene.sh --project <name>` once per extra project
(the default is `KB_PROJECT`). A non-default project gets its own files, so runs never overwrite each other:
`weekly-report-<name>.md`, `weekly-passes-<name>.md`, status `weekly-<name>`, metrics `<name>.inbox.*` and lock
`weekly-hygiene-<name>.lock`. Project-specific rules for the agent go into an optional `ops/weekly-hygiene.<name>.md`,
which is appended to the prompt. The unprefixed `inbox.*` metrics cover all projects together and are written by the
canary only.

One weekly run handles at most 240 inbox rows (5 passes + the full pass, 40 rows each). For a busier project add a
daily `ops/weekly-hygiene.sh --project <name> --inbox-only --min 150`: it runs only the inbox passes, skips the day when
fewer than 150 rows wait, and reports in its own status `inbox-<name>`. Keep all of these clear of any backup or reboot
window of the host; without a database the job ends with a `fail` status.

Files named like `.env*` or `*secret*` are denied to `Read` everywhere.

### Optional: Zabbix

`ops/zabbix/` holds `kb-zbx.sh` (a UserParameter helper reading the status files), `kb.conf`, `install-agent.sh` (needs
sudo; installs both into zabbix-agent2 and sets `KB_STATUS_DIR=/var/lib/kb-monitor`) and `zbx-setup.py`, which creates
items and triggers through the API (`ZBX_API_URL`, `ZBX_TOKEN_FILE`, `ZBX_HOST`, `ZBX_HOSTID`, `ZBX_IFACEID`): backup older
than 7 h, a dead-man trigger (`nodata` 8 h), restore drill failed or older than 8 d, canary failed twice in a row, weekly
hygiene failed or stale, inbox message unprocessed for more than 8 d. Test each trigger end to end to the device that should
ring; an alert that never reaches a phone is no alert.

## Migrating from Markdown memory

1. **Baseline first** ([Measuring it yourself](#measuring-it-yourself)). Without a measurement you cannot tell whether the migration helped.
2. **Area vocabulary** (install step 5) before any agent writes anything.
3. **Batch the sources**: memory files, big journals (split by entry into chunks of 30-50), the non-identity parts of
   `CLAUDE.md` / `MEMORY.md`. Batch files of paths, ~20 files or ~150 KB each.
4. **Run conversion agents** (a mid-tier model is enough, several in parallel) with [`docs/migration-prompt.md`](docs/migration-prompt.md),
   adapted: your project name, your area list as the ONLY allowed areas. Rules that mattered: atomic entries (one rule,
   fact or decision each); keys name the subject, not the verdict; title and body state the *current* rule only (no
   "later changed to X"); closed items are `fact` or a logged drop, never `state` (a `state` entry gets a 14-day review date); keywords in
   the human's words; `author=owner` only with a dated, quoted owner statement; **no secret values**, name the vault entry
   instead; drops are logged as `{"drop": ..., "reason": ...}`, never silently lost.
5. **Import**: `ops/import.py <project> out-*.jsonl`, then `kb embed-missing`. The importer rejects instead of
   truncating, suffixes colliding keys (`-2`, `-3`) and writes `import-report.txt`. Expect false positives from its
   secret regex (an IP list labelled "password:"): review rejections by hand, do not disable the check. Agents over-propose
   `core`; demote topic-specific decisions to `normal` (the prompt hook surfaces them when the topic comes up).
6. **Review before switching anything on (mandatory)**: every `state` entry (old ones are often closed history or
   owner decisions the gardener would otherwise flag), every `author=owner` entry (kind and source right?), contradictions
   *across* keys (group by subject: people, hosts, money, legal; one-active-per-key cannot catch two different keys that
   disagree), and show the core list to the owner once.
7. **Switch on**: hooks, a ~10-line kb block in `MEMORY.md`, the non-identity rules out of `CLAUDE.md` (keep the old text
   verbatim in an archive file), the old memory directory archived verbatim as a tarball and removed (a session that can
   still grep 1,800 old files will find stale versions), `kb` allowed in every permission profile.
8. **Measure again** and judge two weeks of real use. Rollback: restore the archived Markdown and remove the hooks; the
   database stays as it is.

## Measuring it yourself

Build the benchmark **outside the project directory** (an agent greps its working directory and will find the answer key)
with 20-30 real questions and expected answers, about a third phrased the way the human really talks (other language,
voice-transcribed, slang). Questions for the held-out set are written from the *archived Markdown only*. Run a fresh
`claude -p` per question and record answer, turns, tokens. Three runner pitfalls each broke a run for us: give the nested
agent `</dev/null` (inside `while read` it eats the question file and the expected answers leak into the prompt),
`TELEGRAM_BOT_TOKEN=` and `--strict-mcp-config` (otherwise it kills a live channel poller), and an `--allowedTools` list that
includes the full path of `kb`. Run twice and use the second run (the first pays cold cache writes); steps and tokens are
comparable across runs, dollars are not.

## Tests

```bash
tests/run-tests.sh            # smoke + doc + ops (one throw-away database) + install (own sandbox)
tests/run-tests.sh smoke      # one set
```

`run-tests.sh` starts a `pgvector/pgvector:pg18` container on a free `127.0.0.1` port, migrates, loads
`examples/areas.example.sql`, seeds neutral sample entries (`tests/seed.sh`), runs the test sets with every `KB_*` path
pointed into a temp directory, and removes the container, its volume and the temp files. It never touches a real
database. The `install` set exercises `scripts/install.sh` / `uninstall.sh` in a temporary `HOME` with its own container and a
stub `crontab`; it never touches systemd or your real crontab. Needs docker, uv, curl, jq and the embedding service on `127.0.0.1:8411` (used read-only) for the semantic checks.
*Run it before every change to `bin/kb`: the file is the live hook, and a single bad type in the merge once failed silently on
every message.*

## Troubleshooting and FAQ

**`kb: cannot connect: ...`** The container is down or the settings differ from the container. Check
`docker ps --filter name=kb-postgres`, `docker start kb-postgres`, and that `KB_DB_HOST/PORT/NAME` and the two password
files match what `ops/container.sh --print` shows. `kb migrate --status` talks to the database as admin; `kb stats` as `kb_app`.

**A hook prints `KB unavailable (...)`.** That line *is* the safety net: the session carried on. The reason is the same
text in parentheses and in `$KB_STATE_DIR/hook-errors.log`. Typical causes: container stopped, a password file unreadable,
`uv` not on the hook's PATH (hooks inherit the agent's environment: use the full path of `kb`, and make sure `~/.local/bin`
is reachable). The grep hint in the line points at the Markdown export for the project.

**No hints appear / the wrong entry is first.** Run `kb hint "<the exact message>"` and `KB_DEBUG=1 kb search ...` (scores).
(1) `(semantic search off: kb-embed down ...)`: start the embedding service (`systemctl --user status kb-embed`,
`curl 127.0.0.1:8411/health`). (2) The entry lacks the words people use: `kb update <id> --keywords "..."`. (3) Entries
exist but under another project: hooks search `KB_PROJECT` plus `global`. (4) Thresholds: `KB_VEC_MIN` / `KB_HOOK_MIN_RANK`
are tuned for e5-large; recalibrate on a few relevant and off-topic queries after changing the model.

**`REFUSED (quality gate)` on `kb add`.** Read the line: the key names a verdict, the area is not in `kb areas`, or
`--keywords` does not match `KB_KEYWORDS_REQUIRE_REGEX`. `REFUSED: an active entry already exists for this key` shows that
entry: `update` it, `supersede` it, or pick another key. `Possible duplicates` means a similar title exists: re-run with
`--force` only if it is really another rule. `REFUSED (secret gate)` means the text looks like a key or token: remove it.

**`permission denied for table ...`** is the runtime role doing its job (no DELETE/DDL). After upgrading the schema run
`kb migrate` (it re-applies the grants).

**The first embedding start takes minutes.** It downloads ~2.3 GB. `journalctl --user -u kb-embed -f` shows progress.
Until it answers, adds are stored without a vector and `kb embed-missing` (nightly) fills them in.

**Cron jobs do nothing.** cron has a minimal PATH; the scripts add `~/.local/bin` for `uv`. Check
`$KB_STATE_DIR/cron-*.err` and the status files (`$KB_STATUS_DIR/*.status`).

**Do I need Docker?** Only for the convenience of `ops/container.sh`, backups and the tests. Any Postgres 18 with the
`vector` and `pg_trgm` extensions works: create the `kb` database, use `--no-container` and `KB_DSN` / `KB_DB_*`.
The backup scripts and `kb_psql` expect the container; adapt `KB_CONTAINER` or replace those calls if you run Postgres elsewhere.

**Does anything leave my machine?** No: Postgres and the embedding service bind to `127.0.0.1`, the model runs locally.
The optional sftp backup goes where you point it; the weekly hygiene run uses your own `claude` CLI.

**Can I use another agent than Claude Code?** The CLI is agent-neutral (`kb search`, `kb add`, ...). Auto-injection needs a
harness with hooks that can add context; without hooks the agent has to call `kb search` itself.

**Can I change the embedding model?** Yes, but vectors are `vector(1024)`: another dimension needs a schema change and a full
`embed-missing`, and `KB_VEC_MIN` / `KB_VEC_STRONG` must be recalibrated. Prefer retrieval-trained models.

**Several projects?** One database serves them all: set `KB_PROJECT_MAP` (by working directory) or `KB_PROJECT` in each hook
command. Entries with project `global` are visible everywhere.

**Windows / macOS?** Not tested. The scripts assume GNU userland (`date -d`, `stat -c`, `readlink -f`).

**How do I wipe everything?** `scripts/uninstall.sh --purge-data` (after a final `ops/backup.sh` if in doubt).

## Pitfalls we hit (each cost time)

1. **A nested `claude` reads the loop's stdin**: benchmark answers leak. Use `</dev/null`.
2. **A nested `claude` can kill a channel poller** (Telegram etc.): `TELEGRAM_BOT_TOKEN=` and `--strict-mcp-config`.
3. **Answer keys inside the project directory get found by grep**: keep benchmark data outside it.
4. **`kb` not allowed in a permission profile**: the KB is invisible and answers say "not found". Allow it everywhere.
5. **The CLI is not on PATH in agent shells**: use full paths in hooks, docs and allow-lists.
6. **A generated `tsvector` column cannot use `array_to_string()`** (not IMMUTABLE): areas get their own GIN index.
7. **Name collisions**: a table `kb_area` clashed with the index `kb_area`, hence `kb_areas`.
8. **`ts_rank_cd` (float) + a numeric expression = Decimal + float crash** in the rank merge; the hook would have failed
   silently on every message. Ranks are cast to `float8`. After ANY change to `kb`, run the tests.
9. **The prompt hook fired on background-task notifications** (they arrive as "user" prompts): skipped now.
10. **Stop words matter**: without them filler words ("need", "make", "so") prefix-matched everything (5 hints, 1 useful).
11. **Digits in tokens**: `203.0.113.7` became the stem `203011:*`. Tokens with digits, dashes or dots are matched whole.
12. **Wrong embedding model**: paraphrase models are trained for sentence similarity, not query -> document retrieval with
    jargon. Use a retrieval-trained model with query/passage prefixes (e5).
13. **Thresholds are per model**: e5 cosines sit in 0.74-0.87, a paraphrase model's 0.45 passed everything. Recalibrate on a
    handful of relevant and off-topic queries after any model change.
14. **The embedding service caps 256 texts per request**: a script silently got 256 vectors for 361 entries (`zip`
    truncated). Batch (`embed-missing` batches by 32).
15. **RAM**: e5-large needs `MemoryMax` ~4 GB (uses ~2.7 GB); the first download is ~2.3 GB.
16. **`pkill -f pattern` kills its own shell** when the command line contains the pattern. Use `pgrep -f "[p]attern"`.
17. **Image switch** (plain `postgres` -> `pgvector/pgvector`) is a dump/restore. Keep the old container stopped for a week.
18. **A test stub shadowed by the real binary in PATH**: the weekly job ran live twice. Stub external CLIs by explicit path
    (`KB_CLAUDE=`), never by PATH order.
19. **Review findings the tests missed**: the weekly pass read the *newest* inbox rows (old owner messages would never be
    processed); owner-entry protection lived only in the prompt; the watchdog could drop a message. Have hardening code
    reviewed by a different model than the author.
20. **An alert that never reaches the phone is no alert**: a notification path went silently dead for a day because it was
    routed through the very network that was down. Test each trigger end to end.
21. **A hit counter inflated by automated runs says nothing**: injected-by-hook and opened-by-`kb show` are counted
    separately, and maintenance jobs set `KB_NO_HITS=1`.
22. **Lazy keywords**: entries written in one language only are missed by people who ask in another. The optional keyword gate
    forces the second language; it cannot judge quality.

## Security model

* **The runtime role cannot erase or rewrite history.** `kb_app` has no `DELETE`, no `TRUNCATE`, no DDL; `kb_event`, document
  versions and events are insert-only; `kb_inbox` allows updating only `transcript`, `processed_at`, `note`; `kb_entry` columns
  `id, project, author, created_at` are immutable. Only `kb migrate`, backups and the admin commands use the superuser.
  Tests assert every one of these denials.
* **Nothing is deleted, hidden or expired automatically.** Status changes only by explicit commands; the gardener reports.
* **Secrets do not belong in kb.** The CLI's *secret gate* refuses private keys, token-shaped values and Bearer tokens in
  entries and documents (it names the line, never echoes the value); the inbox *redacts* the same shapes plus `password:`-style
  keyword/value pairs before storing. Both are heuristics, not guarantees. Write *where* a secret is kept ("vault entry
  `monitoring-api`"), not the secret. Password files for the DB roles are 0600 and are read by the CLI only; keep the master copy in
  your secret manager.
* **The export is your data.** `kb export` / `nightly.sh` write whatever you stored (entries, documents) as plain Markdown into
  `KB_EXPORT_DIR`, and commit it to a local git repository there. Keep that directory private; do not push it anywhere public.
  The inbox is never exported.
* **Injected text is data.** Hints are framed as agent-written unless `author=owner`; the weekly agent is told to treat inbox
  and entry text as data and has a tool allow-list with no write access, no web and no credentials.
* **Network surface**: the database container and the embedding service bind to `127.0.0.1` only.

## Repository layout

```
scripts/install.sh, uninstall.sh  idempotent installer / uninstaller
bin/kb, bin/kb-embed        CLI + hooks; embedding service
schema/NNN-*.sql, grants.sql  numbered migrations; privileges
ops/                        container, backup, restore-drill, canary, nightly, weekly-hygiene (+ prompt), import.py, lib.sh
ops/zabbix/                 optional monitoring helpers
tests/                      run-tests.sh (entry point), smoke.sh, doc.sh, ops.sh, install.sh, seed.sh, fixtures/
examples/                   areas, systemd unit, hooks JSON, MEMORY.md snippet, crontab
docs/migration-prompt.md    prompt for the conversion agents
kb.env.example              every setting, commented, with defaults
```

## License

MIT, see [LICENSE](LICENSE).
