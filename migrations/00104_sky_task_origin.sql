-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,104)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 发起 DM 已关联任务。必须沿用原任务的尝试、暂停和取消围栏。
DO $patch$
DECLARE src text:=pg_get_functiondef('app.sky_hold(app.sky_sessions)'::regprocedure);
BEGIN
 EXECUTE replace(src,'root_id=rt.id AND task_id IS NULL','root_id=rt.id AND task_id=s.task');
 src:=pg_get_functiondef('app.sky(bytea,text,text,jsonb,boolean)'::regprocedure);
 EXECUTE replace(src,$q$state IN ('running','waiting') AND deadline>ts$q$,$q$state='running' AND pause_requested_at IS NULL AND deadline>ts$q$);
END $patch$;
-- +goose StatementEnd
