-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,80)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 持久等待属于原 Effect。先挂起两级任务再释放写权，等待期间不占工作槽。
CREATE FUNCTION app.remote_wait(eid uuid,p jsonb) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; w run.tasks; ref text:=coalesce(p->>'handle',p->>'input'); ts timestamptz:=clock_timestamp();
BEGIN
 SELECT t.* INTO STRICT w FROM run.tasks t JOIN run.effects z ON z.root_id=t.root_id WHERE z.id=eid AND t.kind='work';
 w:=app.lock_task_control(w);
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND tool_name='mcp' AND action='child.read' AND state='dispatching'
  AND dispatch_until>clock_timestamp() AND cancel_requested_at IS NULL AND app.work_allowed(root_id) FOR UPDATE;
 IF ref IS NULL OR w.state<>'running' OR w.cancel_epoch<>0 OR NOT EXISTS(SELECT FROM app.remote_permits WHERE effect_id=f.id)
 THEN RAISE insufficient_privilege; END IF;
 UPDATE run.effects SET state='pending',dispatch_until=NULL,dispatch_owner=NULL,external_ref=ref,
  next_check_at=ts+(p->>'delay')::int*interval '1 ms',revision=revision+1,
  continuation_state=p||jsonb_build_object('schema_version',1,'connection',args_ref#>>'{source,slot}',
   'credential_revision',args_ref#>'{source,revision}','schema',args_ref#>>'{source,schema}','args_hash',args_hash,
   'expires',least(w.deadline,(p->>'expires')::timestamptz)) WHERE id=eid;
 UPDATE run.tasks SET state='waiting',wait_generation=wait_generation+1,revision=revision+1,
  wait_spec=jsonb_build_object('type','attention','reason','remote','help_key',eid,'deadline',deadline),next_check_at=deadline
  WHERE id IN (w.id,f.task_id) AND state='running';
 UPDATE run.runs SET state='yielded',ended_at=ts,revision=revision+1 WHERE id=f.originating_run_id AND state='active';
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 UPDATE run.sessions SET writer_owner=NULL,writer_until=NULL,revision=revision+1 WHERE id=f.session_id AND writer_owner=f.originating_run_id;
 RETURN true;
END $$;

CREATE FUNCTION app.remote_card(tok bytea,eid uuid,challenge text,answer text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(tok,'apps.manage'); f run.effects; p jsonb;
BEGIN
 SELECT z.* INTO STRICT f FROM run.effects z JOIN app.remote_permits x ON x.effect_id=z.id
  WHERE z.id=eid AND x.grant_id=g.id AND z.tenant_id=g.tenant_id AND z.state='pending' AND z.cancel_requested_at IS NULL
   AND app.work_allowed(z.root_id) AND (z.continuation_state->>'expires')::timestamptz>clock_timestamp() FOR UPDATE OF z;
 p:=f.continuation_state;
 IF answer<>'' THEN
  IF p->>'nonce' IS DISTINCT FROM challenge OR NOT p ? 'input' OR p ? 'answer' OR p ? 'sent' THEN RAISE insufficient_privilege; END IF;
  UPDATE run.effects SET continuation_state=p||jsonb_build_object('answer',answer),revision=revision+1,next_check_at=clock_timestamp() WHERE id=eid;
  RETURN '{"status":"answered"}';
 END IF;
 RETURN jsonb_build_object('effect',eid,'status',p->>'mode','nonce',p->>'nonce','slot',p->>'connection',
 'url',p->>'url','prompt',p->>'prompt','expires',p->>'expires','choices',p->'choices');
END $$;

-- 轮询可重领。已发送的答复和取消只允许继续查证，不能重发。
CREATE FUNCTION app.remote_due() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects;x app.remote_permits;c app.connections;p jsonb;op text:='get';now_at timestamptz:=clock_timestamp();
BEGIN
 SELECT * INTO f FROM run.effects WHERE state='pending' AND tool_name='mcp' AND next_check_at<=now_at
  ORDER BY next_check_at LIMIT 1 FOR UPDATE SKIP LOCKED;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO STRICT x FROM app.remote_permits WHERE effect_id=f.id;
 SELECT * INTO STRICT c FROM app.connections WHERE id=x.connection_id;
 p:=f.continuation_state;
 IF p->>'args_hash' IS DISTINCT FROM f.args_hash OR p->>'schema' IS DISTINCT FROM x.schema_digest OR
  p->>'connection' IS DISTINCT FROM c.id::text OR p->>'protocol' IS DISTINCT FROM c.protocol OR
  x.revision<>c.credential_revision OR c.state<>'active' OR (p->>'expires')::timestamptz<=now_at THEN op:='expired';
 ELSIF f.cancel_requested_at IS NOT NULL OR NOT app.work_allowed(f.root_id) THEN
  IF NOT p ? 'handle' THEN op:='dismiss';
  ELSIF NOT p ? 'cancel_sent' THEN op:='cancel';p:=p||'{"cancel_sent":true}'; END IF;
 ELSIF p ? 'input' AND NOT p ? 'sent' THEN
  IF p ? 'answer' AND NOT (SELECT draining FROM run.worker_gate) AND EXISTS(
    SELECT FROM run.tasks t JOIN run.root_scopes r ON t.root_id=r.id WHERE t.id=f.task_id AND t.state='waiting'
    AND t.pause_requested_at IS NULL AND t.cancel_epoch=0 AND t.checkpoint->'constraint_revision'=f.args_ref->'version'
    AND r.state='active' AND r.steps_used<r.max_steps AND r.deadline>now_at AND NOT EXISTS(
     SELECT FROM run.tasks w WHERE w.root_id=t.root_id AND w.kind='work' AND
      (w.state<>'waiting' OR w.pause_requested_at IS NOT NULL OR app.pending_input(w) OR w.checkpoint->'constraint_revision'<>f.args_ref->'version')))
  THEN op:='answer';p:=p||'{"sent":true}';
  ELSE UPDATE run.effects SET next_check_at=now_at+interval '500 ms' WHERE id=f.id;RETURN NULL; END IF;
 ELSIF NOT p ? 'handle' THEN op:='expired'; END IF;
 UPDATE run.effects SET continuation_state=p,next_check_at=now_at+interval '15 seconds',revision=revision+1 WHERE id=f.id;
 RETURN app.remote_info(c)||jsonb_build_object('effect',f.id,'operation',f.operation_key,'tool',x.tool,'hash',x.schema_digest,
 'args',x.args,'target',x.id,'step',op,'wait',p,'version',f.revision+1);
END $$;

CREATE FUNCTION app.remote_finish(eid uuid,v bigint,outcome text,proof jsonb,delay_ms int) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects;w run.tasks;data jsonb;
BEGIN
 SELECT t.* INTO STRICT w FROM run.tasks t JOIN run.effects z ON z.root_id=t.root_id WHERE z.id=eid AND t.kind='work';
 w:=app.lock_task_control(w);
 SELECT * INTO f FROM run.effects WHERE id=eid AND state='pending' AND revision=v AND tool_name='mcp' FOR UPDATE;
 IF NOT FOUND THEN RETURN; END IF;
 IF outcome='pending' THEN
  UPDATE run.effects SET next_check_at=clock_timestamp()+greatest(100,delay_ms)*interval '1 ms',revision=revision+1 WHERE id=eid;
  RETURN;
 END IF;
 IF outcome NOT IN ('unknown','succeeded','failed','cancelled') OR outcome='succeeded' AND
  (proof->>'effect' IS DISTINCT FROM eid::text OR proof->>'url' IS DISTINCT FROM f.args_ref#>>'{source,target}' OR octet_length(proof::text)>12288)
 THEN RAISE check_violation; END IF;
 UPDATE run.effects SET state=outcome,receipt=proof,revision=revision+1,next_check_at=NULL,updated_at=clock_timestamp() WHERE id=eid;
 IF w.state<>'waiting' OR w.cancel_epoch<>0 OR f.cancel_requested_at IS NOT NULL OR w.deadline<=clock_timestamp() OR NOT app.work_allowed(w.root_id)
 THEN RETURN; END IF;
 IF outcome='succeeded' THEN
  UPDATE run.tasks SET state='ready',revision=revision+1,next_check_at=NULL WHERE id IN(w.id,f.task_id) AND state='waiting' AND wait_spec->>'help_key'=eid::text;
  data:=jsonb_build_object('schema_version',1,'generation',w.wait_generation,'child',true,'receipt',eid);
  INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,priority,deadline,foreground)
  VALUES(w.tenant_id,w.root_id,w.id,w.tenant_id,w.owner_bot_id,'runtime','dm','task_resume',w.id||'/'||w.wait_generation,
   data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),5,w.deadline,false);
 ELSE
  UPDATE run.tasks SET state=CASE WHEN outcome='unknown' THEN 'waiting' ELSE outcome END,
   wait_spec=jsonb_set(wait_spec,'{reason}',to_jsonb('verification_required'::text)),revision=revision+1
   WHERE id IN(w.id,f.task_id) AND state='waiting' AND wait_spec->>'help_key'=eid::text;
 END IF;
 PERFORM pg_notify('hisuda_ready','');
END $$;

-- 再认领只读原回执，不新建调用。
ALTER FUNCTION app.child_source(run.runs,uuid,uuid,jsonb) RENAME TO child_source_sync;
REVOKE EXECUTE ON FUNCTION app.child_source_sync(run.runs,uuid,uuid,jsonb) FROM hisuda_execution;
CREATE FUNCTION app.child_source(a run.runs,worker uuid,eid uuid,proof jsonb) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects;
BEGIN
 IF eid IS NULL AND proof IS NULL THEN
  SELECT * INTO f FROM run.effects WHERE task_id=a.task_id AND session_id=a.session_id AND root_id=a.root_id AND tool_name='mcp'
    AND action='child.read' AND state='succeeded' AND continuation_state IS NOT NULL AND cancel_requested_at IS NULL;
  IF FOUND THEN
   IF NOT run.child_live(a.id,worker,a.claim_generation) OR NOT EXISTS(SELECT FROM run.tasks t WHERE t.id=a.task_id
     AND t.checkpoint->'constraint_revision'=f.args_ref->'version' AND t.checkpoint->'work_read'=f.args_ref->'source')
    THEN RAISE insufficient_privilege; END IF;
   RETURN jsonb_build_object('ID',f.id,'Kind','mcp','Target',f.args_ref#>>'{source,target}','Until',a.claim_until,
    'Evidence',jsonb_build_object('untrusted',f.receipt)::text)::text;
  END IF;
 END IF;
 RETURN app.child_source_sync(a,worker,eid,proof);
END $$;
REVOKE EXECUTE ON FUNCTION app.remote_wait(uuid,jsonb),app.remote_card(bytea,uuid,text,text),app.remote_due(),
 app.remote_finish(uuid,bigint,text,jsonb,int),app.child_source(run.runs,uuid,uuid,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.remote_wait(uuid,jsonb),app.remote_card(bytea,uuid,text,text),app.remote_due(),
 app.remote_finish(uuid,bigint,text,jsonb,int) TO hisuda_api;
GRANT EXECUTE ON FUNCTION app.child_source(run.runs,uuid,uuid,jsonb) TO hisuda_execution;

-- +goose StatementEnd
