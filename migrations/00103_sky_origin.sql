-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,103)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 用同根发起会话绑定模型池。仅供隔离靶场的副模型回合，不领取任务内的业务工具。
DO $patch$
DECLARE src text:=pg_get_functiondef('app.sky_hold(app.sky_sessions)'::regprocedure);
BEGIN
 src:=replace(src,'root_id,request_id,action,args_ref','root_id,session_id,originating_run_id,request_id,action,args_ref');
 EXECUTE replace(src,'rt.id,req,''skydive'',args', $q$rt.id,
  (SELECT session_id FROM run.tasks WHERE id=s.task),
  (SELECT id FROM run.runs WHERE root_id=rt.id AND task_id IS NULL AND session_id=(SELECT session_id FROM run.tasks WHERE id=s.task) ORDER BY id LIMIT 1),
  req,'skydive',args$q$);
END $patch$;
-- +goose StatementEnd
