-- Runtime role. Its password is set by `kb migrate` from the file $KB_APP_PGPASS (never in SQL files).
-- Privileges are (re)asserted by schema/grants.sql on every `kb migrate`.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'kb_app') THEN
    CREATE ROLE kb_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT;
  END IF;
END $$;
ALTER ROLE kb_app CONNECTION LIMIT 20;
ALTER ROLE kb_app SET statement_timeout = '8s';
