-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,91)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


DO $$
DECLARE src text:=pg_get_functiondef('app.box_authority(bytea,uuid,jsonb)'::regprocedure);
BEGIN
 src:=replace(src,$q$CASE WHEN a IN ('skill_trial','skill_run')$q$,$q$CASE WHEN a IN ('skill_trial','skill_run','stdio')$q$);
 EXECUTE replace(src,'RETURN g;', $q$
 IF a='stdio' AND NOT 'box.stdio'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
 RETURN g;$q$);
END $$;
-- +goose StatementEnd
