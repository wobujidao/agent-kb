-- Example area vocabulary for project 'demo'. Areas are the coarse topic tags of entries (1-3 per entry); finer tags
-- go into --keywords. Pick 15-25 for your own project BEFORE importing anything: without a controlled vocabulary an
-- agent invents ~200 free-form tags, half of them used once.
-- Apply (admin role):  docker exec -i kb-postgres psql -U kb -d kb < examples/areas.example.sql
-- Edit the project name first; `global` areas are shared by every project that has no vocabulary of its own.
INSERT INTO kb_areas (project, name, description) VALUES
  ('demo', 'kb',        'the knowledge DB itself: tooling, conventions, hygiene'),
  ('demo', 'infra',     'servers, containers, networks, DNS, certificates'),
  ('demo', 'ci',        'build and release pipelines, runners, artefacts'),
  ('demo', 'db',        'databases: schema, migrations, backups, performance'),
  ('demo', 'security',  'access, keys, secrets handling, hardening, incidents'),
  ('demo', 'monitoring','alerts, dashboards, status checks, on-call'),
  ('demo', 'apps',      'application services and their configuration'),
  ('demo', 'people',    'who owns what, contacts, preferences of the owner'),
  ('demo', 'process',   'how work is done: reviews, releases, communication rules')
ON CONFLICT DO NOTHING;
