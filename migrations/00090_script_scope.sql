-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,90)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 无执行权不展示脚本专用内置包。工作读取仅限资料，不能绕过脚本入口。
DO $$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.skill_visible(app.documents,app.grants)'::regprocedure);
 EXECUTE replace(src,$q$WHEN 'platform' THEN d.tenant_id$q$,$q$WHEN 'platform' THEN
  (d.title<>'box-sum' OR 'skills.execute'=ANY(g.actions)) AND d.tenant_id$q$);
 src:=pg_get_functiondef('app.skill_bound(app.grants,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$OR v.source='builtin' AND v.resources$q$,
  $q$OR v.source='builtin' AND src->>'resource' ~ '^(assets|references)/' AND v.resources$q$);
END $$;
-- +goose StatementEnd
