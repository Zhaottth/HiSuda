\set ON_ERROR_STOP on
BEGIN;
DO $$
BEGIN
 IF session_user NOT IN ('hisuda_api','hisuda_runtime') OR current_user<>session_user
 OR has_database_privilege(current_database(),'CREATE,TEMP')
 OR EXISTS(SELECT FROM pg_roles WHERE rolname=current_user AND (rolsuper OR rolbypassrls))
 OR EXISTS(SELECT FROM pg_namespace WHERE has_schema_privilege(oid,'CREATE'))
 OR EXISTS(SELECT FROM pg_class WHERE relnamespace IN ('app'::regnamespace,'run'::regnamespace)
   AND relkind='r' AND (NOT relrowsecurity OR NOT relforcerowsecurity OR has_table_privilege(oid,'INSERT,DELETE,UPDATE')))
 THEN RAISE EXCEPTION 'excess privileges'; END IF;
 BEGIN
  CREATE TABLE app.denied(id integer);
  RAISE EXCEPTION 'DDL unexpectedly allowed';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 BEGIN
  PERFORM body FROM run.history_entries;
  RAISE EXCEPTION 'unrestricted history';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 PERFORM set_config('hisuda.tenant_id',uuidv7()::text,true);
 IF EXISTS(SELECT id FROM app.bots) THEN RAISE EXCEPTION 'foreign bot'; END IF;
END $$;
ROLLBACK;
