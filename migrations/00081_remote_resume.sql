-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,81)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 回答取出到网络派发之间可能发生 Stop 或修订。最后一刻核对同一租约版本与授权。
CREATE FUNCTION app.remote_current(eid uuid,v bigint) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.effects f JOIN run.tasks t ON t.id=f.task_id JOIN run.tasks w ON t.parent_id=w.id
 JOIN run.root_scopes r ON r.id=f.root_id WHERE f.id=eid AND f.revision=v AND f.tool_name='mcp'
 AND f.state='pending' AND f.cancel_requested_at IS NULL AND app.work_allowed(f.root_id)
 AND t.state='waiting' AND w.state='waiting' AND t.cancel_epoch=0 AND w.cancel_epoch=0
 AND t.pause_requested_at IS NULL AND w.pause_requested_at IS NULL AND NOT app.pending_input(w)
 AND w.checkpoint->'constraint_revision'=f.args_ref->'version' AND r.state='active' AND r.steps_used<r.max_steps
 AND least(t.deadline,r.deadline,(f.continuation_state->>'expires')::timestamptz)>clock_timestamp()
 AND NOT (SELECT draining FROM run.worker_gate))
$$;
REVOKE EXECUTE ON FUNCTION app.remote_current(uuid,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.remote_current(uuid,bigint) TO hisuda_api;

-- +goose StatementEnd
