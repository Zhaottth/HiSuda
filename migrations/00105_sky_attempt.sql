-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,105)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- API 仅能为本次已预占的本机视觉回合记一次尝试。不扩大执行角色的行级可见范围。
CREATE FUNCTION app.sky_attempt(f run.effects) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks;
BEGIN
 SELECT a.* INTO STRICT t FROM run.tasks a JOIN app.sky_sessions s ON s.task=a.id
 JOIN app.devices d ON d.id=s.device AND d.control_epoch=s.epoch AND d.mode='sky'
 JOIN app.reservations h ON h.effect_id=f.id AND h.root_id=a.root_id AND h.state='open'
 WHERE current_database()='hisuda_test' AND session_user='hisuda_api' AND f.action='skydive'
 AND f.executor='runtime' AND f.kind='model' AND f.dispatch_owner=s.id AND f.task_id=a.id AND f.root_id=a.root_id
 AND s.id::text=h.limit_snapshot->>'session_id' AND s.id::text=f.args_ref->>'session' AND s.state='active'
 AND h.expires_at>clock_timestamp() AND s.expires>clock_timestamp() AND a.revision=s.task_revision
 AND a.state='running' AND a.pause_requested_at IS NULL AND a.cancel_epoch=0 AND a.deadline>clock_timestamp()
 AND NOT app.pending_input(a) FOR UPDATE OF a;
 IF coalesce((t.checkpoint#>>'{limits,steps_used}')::int,0)>=coalesce((t.checkpoint#>>'{limits,max_steps}')::int,0)
 THEN RAISE SQLSTATE 'HS005'; END IF;
 UPDATE run.tasks SET checkpoint=jsonb_set(checkpoint,'{limits}',checkpoint->'limits'||jsonb_build_object(
 'steps_used',(checkpoint#>>'{limits,steps_used}')::int+1,'last_attempt_key',f.operation_key||'/'||f.dispatch_generation)) WHERE id=t.id;
END $$;
REVOKE ALL ON FUNCTION app.sky_attempt(run.effects) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sky_attempt(run.effects) TO hisuda_execution;
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
DO $patch$
DECLARE src text:=pg_get_functiondef('run.task_attempt()'::regprocedure);
BEGIN
 EXECUTE replace(src,'SELECT * INTO STRICT t FROM run.tasks', $q$IF NEW.action='skydive' AND NEW.kind='model' AND session_user='hisuda_api' THEN
 PERFORM app.sky_attempt(NEW); RETURN NEW; END IF;
 SELECT * INTO STRICT t FROM run.tasks$q$);
END $patch$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
