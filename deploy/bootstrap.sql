-- Admin only, once on an isolated test cluster. Passwords are supplied separately.
\set ON_ERROR_STOP on
BEGIN;
DO $$
BEGIN
 IF current_database() <> 'postgres' OR inet_server_addr() IS DISTINCT FROM inet '127.0.0.1'
    OR current_setting('server_version_num')::int/10000 <> 18
    OR EXISTS(SELECT FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres') THEN
    RAISE EXCEPTION 'expected fresh local PG18 cluster';
 END IF;
END $$;
CREATE ROLE hisuda_owner NOLOGIN;
CREATE ROLE hisuda_execution NOLOGIN;
CREATE ROLE hisuda_migrator LOGIN NOINHERIT;
CREATE ROLE hisuda_api LOGIN;
CREATE ROLE hisuda_runtime LOGIN;
GRANT hisuda_execution TO hisuda_owner WITH INHERIT FALSE, SET TRUE;
GRANT hisuda_owner TO hisuda_migrator WITH INHERIT FALSE, SET TRUE;
COMMIT;
CREATE DATABASE hisuda_test OWNER hisuda_owner;
REVOKE ALL ON DATABASE hisuda_test FROM PUBLIC;
GRANT CONNECT ON DATABASE hisuda_test TO hisuda_migrator, hisuda_api, hisuda_runtime;
COMMENT ON DATABASE hisuda_test IS 'hisuda v2 isolated test';
