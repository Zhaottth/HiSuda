-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;



SET LOCAL ROLE hisuda_execution;
-- A restored worker may durably acquire the original permit before attempting
-- dispatch. begin_attempt still rechecks the exact permit under its own fence.
CREATE FUNCTION run.authorize_effect(rid uuid,worker uuid,gen bigint,op text,expected bigint)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); f run.effects; t run.tasks; aid uuid;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND state='running' AND deadline>clock_timestamp() FOR UPDATE;
 PERFORM app.dm_manifest(a.root_id,a.session_id,NULL);
 IF NOT app.work_allowed(a.root_id) THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT f FROM run.effects WHERE tenant_id=a.tenant_id AND task_id=t.id AND operation_key=op
 AND current_approval_id IS NOT NULL AND kind='tool' AND state='prepared' AND revision=expected FOR UPDATE;
 aid:=app.authorize_effect(t,f);
 IF aid IS NOT NULL THEN
  PERFORM run.attend(t,'approval');
  UPDATE run.tasks SET wait_spec=wait_spec||jsonb_build_object('approval',aid,'effect',f.id) WHERE id=t.id AND state='waiting';
  IF NOT FOUND THEN RAISE check_violation; END IF;
  PERFORM run.step_lease(rid,worker,gen,'yielded');
  RETURN 'waiting';
 END IF;
 RETURN CASE WHEN f.permit_ref IS NULL THEN 'consumed' ELSE 'reused' END;
END $$;
GRANT EXECUTE ON FUNCTION run.authorize_effect(uuid,uuid,bigint,text,bigint) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
