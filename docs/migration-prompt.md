# Task: convert Claude memory files into atomic knowledge-DB entries (JSONL)

You are migrating the notes of a long-running assistant session (project "{{PROJECT}}") from Markdown memory
files into a knowledge database. Read EVERY file listed in your batch file (paths, one per line) with the Read tool
(read whole files; for files > 2000 lines use offset/limit to cover all of it). Write nothing except your output file.

## Output
Write ONE file: the path given in your instructions, JSON Lines, one object per entry:
{"file": "<memory file basename>", "kind": "...", "topic_key": "...", "area": ["..."], "title": "...",
 "body": "...", "why": "...", "keywords": "...", "author": "owner|agent", "source": "...", "priority": "core|normal|low"}
Also, for things you deliberately do NOT carry over, write lines {"file": "...", "drop": "<what>", "reason": "<why>"}.

## Rules
1. ATOMIC: one entry = one rule / fact / decision / procedure. A 20 KB journal file becomes many entries
   (typically 3–25). Do not copy narrative; keep what a future session needs to ACT correctly.
2. kind: rule (must/never do), decision (settled choice, "never raise again" items are decisions, KEEP them),
   fact (stable info: IPs, paths, hardware, who-owns-what), procedure (how to do X, commands), lesson (a mistake
   and what to do instead), pointer (where something lives: doc path, password-manager entry name, URL), state (open/pending
   item with a date), stand (live temporary thing needing cleanup).
3. topic_key: lowercase, dots/dashes, `domain.subject.aspect`, stable and specific, e.g. `net.gateway-1.egress`,
   `ci.build-server.access`, `owner.pref.voice-replies`, `monitoring.api.access`, `storage.node-2.disk-layout`. One key = one
   subject; two different rules must have different keys. The key names the SUBJECT, never the verdict:
   `ci.build-server.runner-count`, not `ci.build-server.no-more-runners` (keys cannot be renamed; the verdict changes).
4. title ≤ 150 chars, a self-contained one-liner. body ≤ 1200 chars: the rule/fact itself with concrete values
   (hosts, IPs, paths, commands, ids, dates). why: the incident/rationale in ≤ 300 chars (optional).
5. keywords: words the OWNER would use when asking: his language(s) if different from the entry's, spoken or
   voice-transcribed variants (e.g. for a Russian-speaking owner: "раннер", "райнер", "сервер", "почта", "ключи"),
   plus English synonyms, hostnames, IPs. 5–15 words.
6. author: "owner" ONLY when the note records an explicit owner decision/instruction (a quote «…» or "owner said/
   asked/decided" with a date); then source must cite it, e.g. "memory:confirm-before-deploy.md, owner 2026-01-12".
   Otherwise author "agent", source "memory:<file>".
7. priority: "core" ONLY for standing red-line rules that matter in almost every session (e.g. never fail network
   over, wait for an explicit yes, "check X" means only check, secrets only in the password manager). At most 3 core per batch.
   "low" for minor/rarely needed trivia. Everything else "normal".
8. NEVER include secret values (passwords, tokens, keys, PSKs). Name the password-manager entry instead.
9a. If a later note changes a rule, the title AND body state the CURRENT rule only. Never append updates in
   parentheses ("(later grew to 10)") to an old rule: that leaves the title saying the opposite of the body.
   Closed/done items are `fact` (history worth keeping) or a drop, never `state` (state gets a 14-day review date).
9. Drop only what is purely historical with no future use (finished one-off work logs, superseded intermediate
   states). If a later line in the file overrides an earlier one, emit only the current version.
10. Dates: write absolute dates (YYYY-MM-DD; the year is the current one unless stated). Drop [[wiki-links]].
11. Write valid JSON (escape quotes/newlines). English for title/body/why; keywords mixed owner-language/English.

When done, reply with: number of files read, entries written, drops written, and any file you could not read fully.
