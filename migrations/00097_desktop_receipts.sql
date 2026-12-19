-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,97)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 查原回执只重验权限，不重新申请写者。
DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.box_status(bytea,uuid)'::regprocedure);
 EXECUTE replace(src,$q$g:=app.box_authority(tok,(f.args_ref->>'bot')::uuid,f.args_ref->'request');$q$,$q$
 IF f.args_ref#>>'{request,action}'='desktop' THEN
  g:=app.box_base_authority(tok,(f.args_ref->>'bot')::uuid,(f.args_ref->'request')||'{"action":"connect"}');
  IF NOT g.actions @> ARRAY['device.view','desktop.open'] THEN RAISE insufficient_privilege; END IF;
 ELSE g:=app.box_base_authority(tok,(f.args_ref->>'bot')::uuid,f.args_ref->'request'); END IF;$q$);
END $patch$;
-- +goose StatementEnd
