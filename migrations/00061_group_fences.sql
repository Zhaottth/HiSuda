-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,61)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- 通知表强制行级策略。客户角色必须经本人授权投影读取，不能直接查表。
ALTER TABLE app.group_quota_notices ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.group_quota_notices FORCE ROW LEVEL SECURITY;
CREATE POLICY group_quota_owner ON app.group_quota_notices TO hisuda_owner USING(true);
-- +goose StatementEnd
