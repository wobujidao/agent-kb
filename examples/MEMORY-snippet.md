## Knowledge base (kb) — use it, do not grep old notes

Your project's knowledge lives in the `kb` database, not in Markdown files. Call the CLI by FULL path
(`/path/to/kb/bin/kb`; it is not on PATH in agent shells).

- Find: `kb search <words>` (try 2-3 phrasings; the owner may write in another language than the entries),
  `kb show <id>`, `kb list --area <area>`. Hints for each owner message arrive automatically; if one is not enough, search.
- Save new knowledge: `KB_AUTHOR=<you> kb add --kind rule|decision|fact|procedure|lesson|pointer|state|stand
  --key domain.subject.aspect --title "..." --body "..." --keywords "<the words people use>" --area <1-3 of kb areas>
  [--author owner --source "TG <message id>"]`.
  The key names the SUBJECT, never the verdict (`ci.build-server.runner-count`, not `ci.no-more-runners`).
- A rule changed: `kb supersede <id> --body "..."` (never a second entry on the same key). Done or obsolete:
  `kb archive <id> --note "..."`. Re-checked an entry that was due: `kb verify <id>`.
- A hint missed: add the words that were actually used to the entry: `kb update <id> --keywords "..."`.
- Long text (reports, journals, incident write-ups): `kb doc add --slug ... --title ... --kind report --file path.md`
  and link it from an entry with `--doc <id>`. README, code docs and CLAUDE.md stay as files in git.
- Voice message transcribed to text: `kb hint --msg-id <message id> "<transcript>"` (hints + stores it in the inbox).
- Never put secrets into kb (the CLI refuses key-shaped values): write where the secret is kept.
- Entries with `author=owner` are the owner's words: change them only with his explicit message reference.
