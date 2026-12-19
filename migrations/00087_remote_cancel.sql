-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,87)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- Stop 继续阻止所有新工作。仅保留已交给第三方的原 Effect 等待事件，用于取消和查证。
DO $patch$
DECLARE src text:=pg_get_functiondef('app.request_cancel(run.tasks)'::regprocedure);
BEGIN
 IF strpos(src,$q$AND source<>'dm_cleanup';$q$)=0 THEN RAISE check_violation; END IF;
 EXECUTE replace(src,$q$AND source<>'dm_cleanup';$q$,$q$AND source<>'dm_cleanup'
    AND NOT (consumer='product' AND source='mcp' AND kind='remote_wait' AND state='parked');$q$);
END $patch$;

-- 86 已取消但仍欠远端终态的原键，恢复核查资格。绝不唤醒已停止的工作。
UPDATE run.events ev SET state='parked',revision=ev.revision+1,updated_at=clock_timestamp()
 FROM run.effects f WHERE ev.tenant_id=f.tenant_id AND ev.root_id=f.root_id AND ev.task_id=f.task_id
 AND ev.dedupe_key=f.id::text AND ev.consumer='product' AND ev.source='mcp' AND ev.kind='remote_wait'
 AND ev.state='dead' AND ev.last_error='cancelled' AND f.state='pending' AND f.executor='product'
 AND f.tool_name='mcp' AND f.cancel_requested_at IS NOT NULL;


-- +goose StatementEnd
