-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;


SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.begin_attempt(rid uuid,worker uuid,gen bigint,op text,rev bigint,p jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.effect_fence(rid,worker,gen); f run.effects; t run.tasks;
BEGIN
 IF a.task_id IS NOT NULL THEN
  SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND state IN ('running','waiting') AND cancel_epoch=0 AND pause_requested_at IS NULL FOR UPDATE;
  IF t.state='waiting' THEN RETURN -1; END IF;
  PERFORM app.dm_manifest(a.root_id,a.session_id,NULL);
  IF NOT app.work_allowed(a.root_id) THEN RAISE insufficient_privilege; END IF;
  IF (t.checkpoint#>>'{limits,steps_used}')::int>=(t.checkpoint#>>'{limits,max_steps}')::int
    OR EXISTS(SELECT FROM run.root_scopes WHERE id=a.root_id AND steps_used>=max_steps) THEN
    PERFORM run.attend(t,'step_limit'); RETURN -1;
  END IF;
 END IF;
 SELECT * INTO STRICT f FROM run.effects WHERE operation_key=op AND tenant_id=a.tenant_id
 AND root_id=a.root_id AND session_id=a.session_id AND state='prepared' AND revision=rev FOR UPDATE;
 IF f.kind='model' THEN
  IF run.model_slot(rid,worker,gen,p) IS NOT TRUE THEN RETURN 0; END IF;
  BEGIN
   PERFORM app.reserve_model(f);
  EXCEPTION WHEN SQLSTATE 'HS005' THEN
   IF a.task_id IS NULL THEN RAISE; END IF;
   PERFORM run.attend(t,'cost_limit'); RETURN -1;
  END;
 END IF;
 UPDATE run.root_scopes SET steps_used=steps_used+1 WHERE id=a.root_id AND steps_used<max_steps;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS005'; END IF;
 RETURN run.dispatch_effect(rid,worker,gen,op,rev);
END $$;




CREATE FUNCTION run.unconfirmed_task() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks;
BEGIN
 SELECT * INTO t FROM run.tasks WHERE id=NEW.task_id AND state='running' FOR UPDATE;
 IF FOUND THEN PERFORM run.attend(t,'verification_required'); END IF;
 RETURN NEW;
END $$;
GRANT EXECUTE ON FUNCTION run.unconfirmed_task() TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
CREATE TRIGGER task_uncertain AFTER UPDATE OF state ON run.effects FOR EACH ROW
 WHEN (NEW.task_id IS NOT NULL AND NEW.state='unknown' AND OLD.state='dispatching')
 EXECUTE FUNCTION run.unconfirmed_task();
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
