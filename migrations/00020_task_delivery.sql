-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;



DROP INDEX run.dm_request_mode;
CREATE UNIQUE INDEX dm_request_mode ON run.effects(tenant_id,root_id,(args_ref#>>'{spec,OutputMode}'))
 WHERE kind='model' AND args_ref#>>'{spec,Purpose}'='dm.reply' AND task_id IS NULL;
CREATE UNIQUE INDEX task_request_mode ON run.effects(tenant_id,root_id,(args_ref#>>'{spec,OutputMode}'),
 (args_ref#>>'{spec,SourceSnapshotRef}'),(md5(coalesce(args_ref#>>'{spec,Messages,1,content}',''))))
 WHERE kind='model' AND task_id IS NOT NULL;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.send_message(rid uuid,worker uuid,gen bigint,req uuid,cid text,txt text,head bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
<<receipt_value>>
DECLARE a run.runs:=run.fence(rid,worker,gen); s run.sessions; receipt jsonb;
 key text:='tool_result/'||replace(req::text,'-','')||'/'||cid; input text; t run.tasks;
BEGIN
 SELECT * INTO STRICT s FROM run.sessions WHERE id=a.session_id AND scope_ref->>'purpose'='personal';
 BEGIN
  receipt:=app.publish(a,req,cid,txt,worker,1);
 EXCEPTION WHEN insufficient_privilege OR no_data_found OR check_violation THEN
  receipt:='{"schema_version":1,"code":"send_denied"}';
  UPDATE run.effects SET state='failed',receipt=receipt_value.receipt,revision=revision+1
   WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req AND call_id=cid
   AND executor='product' AND action='SendMessage' AND state='prepared' AND dispatch_generation=0;
  IF NOT FOUND THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT FROM run.history_entries WHERE session_id=s.id AND entry_key=key AND root_id=a.root_id)
 THEN RETURN receipt; END IF;
 IF s.next_seq<>head THEN RAISE SQLSTATE 'HS002'; END IF;
 PERFORM run.write_fact(s,rid,a.root_id,NULL,key,jsonb_build_object('kind','tool_result','request',replace(req::text,'-',''),
 'call',cid,'message',jsonb_build_object('role','tool','tool_call_id',cid,'content',receipt::text)));
 IF a.task_id IS NOT NULL AND receipt->>'code'='send_denied' THEN
  SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id FOR UPDATE;
  IF app.pending_input(t) AND t.wait_spec->>'type'='effects' AND t.state='running' THEN
   UPDATE run.tasks SET state='waiting',wait_generation=wait_generation+1,revision=revision+1,
    updated_at=clock_timestamp() WHERE id=t.id RETURNING * INTO t;
   PERFORM run.wake_task(t);
   RETURN receipt;
  END IF;
 END IF;
 SELECT authority_snapshot->>'source' INTO STRICT input FROM run.root_scopes WHERE id=a.root_id;
 UPDATE run.sessions SET input_watermarks=jsonb_set(input_watermarks,'{processed}',(input_watermarks->'processed')||to_jsonb(input)) WHERE id=s.id;
 RETURN receipt;
END $$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
