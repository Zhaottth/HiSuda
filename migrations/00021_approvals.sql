-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;



CREATE TABLE app.approvals(
 id uuid PRIMARY KEY DEFAULT uuidv7(), tenant_id uuid NOT NULL, effect_id uuid NOT NULL,
 request_key text NOT NULL,request_generation bigint NOT NULL CHECK(request_generation>0),
 state text NOT NULL CHECK(state IN ('pending','approved','denied','expired','revoked')),
 revision bigint NOT NULL DEFAULT 1,requested_by uuid NOT NULL,allowed_actor uuid NOT NULL,decided_by uuid,
 decision_at timestamptz,decision_key text,decision_receipt jsonb,
 tool_name text NOT NULL,tool_version text NOT NULL,args_hash text NOT NULL,target_refs jsonb NOT NULL,
 grant_revision bigint NOT NULL,policy_epoch bigint NOT NULL,resource_generation bigint NOT NULL,
 amount_micro bigint NOT NULL CHECK(amount_micro=0),expires_at timestamptz NOT NULL,
 consumed_at timestamptz,consumed_effect_id uuid,
 UNIQUE(tenant_id,id),UNIQUE(tenant_id,request_key,request_generation),UNIQUE(tenant_id,effect_id,request_generation),
 UNIQUE(allowed_actor,decision_key),
 FOREIGN KEY(tenant_id,effect_id) REFERENCES run.effects(tenant_id,id),
 FOREIGN KEY(tenant_id,requested_by) REFERENCES app.bots(tenant_id,id),
 FOREIGN KEY(tenant_id,allowed_actor) REFERENCES app.tenant_members(tenant_id,user_id),
 CHECK((consumed_at IS NULL)=(consumed_effect_id IS NULL)),
 CHECK(consumed_effect_id IS NULL OR (consumed_effect_id=effect_id AND decided_by=allowed_actor)),
 CHECK(decided_by IS NULL OR decided_by=allowed_actor)
);
ALTER TABLE app.approvals ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.approvals FORCE ROW LEVEL SECURITY;
CREATE POLICY bootstrap ON app.approvals TO hisuda_owner USING(true);
ALTER TABLE run.effects ADD current_approval_id uuid, ADD permit_ref jsonb,
 ADD FOREIGN KEY(tenant_id,current_approval_id) REFERENCES app.approvals(tenant_id,id);
CREATE UNIQUE INDEX effects_one_approval ON run.effects(tenant_id,current_approval_id) WHERE current_approval_id IS NOT NULL;
CREATE INDEX approval_due ON app.approvals(expires_at) WHERE state='pending';

CREATE FUNCTION app.request_approval(t run.tasks,f run.effects,g app.grants,n bigint)
 RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE aid uuid; until_at timestamptz; seconds int:=(g.constraints->>'approval_seconds')::int;
BEGIN
 IF seconds IS NULL OR seconds NOT BETWEEN 1 AND 3600 OR NOT 'task.approve'=ANY(g.actions)
  OR f.state<>'prepared' OR f.tool_name<>'multiply_integers' OR f.tool_version<>'1'
  OR f.args_ref#>>'{call,ID}' IS DISTINCT FROM f.call_id OR f.cancel_requested_at IS NOT NULL
  OR NOT EXISTS(SELECT FROM run.history_entries h WHERE h.root_id=f.root_id AND h.session_id=f.session_id
   AND h.entry_kind='tool_call' AND h.request_id=f.request_id AND h.call_id=f.call_id
   AND h.body#>'{message,call}'=f.args_ref->'call') THEN RAISE insufficient_privilege; END IF;
 until_at:=least(clock_timestamp()+make_interval(secs=>seconds),g.expires_at,t.deadline);
 INSERT INTO app.approvals(tenant_id,effect_id,request_key,request_generation,state,requested_by,allowed_actor,
 tool_name,tool_version,args_hash,target_refs,grant_revision,policy_epoch,resource_generation,amount_micro,expires_at)
 VALUES(t.tenant_id,f.id,f.operation_key,n,'pending',t.owner_bot_id,g.principal_id,f.tool_name,f.tool_version,f.args_hash,
 jsonb_build_object('task',t.id,'room',t.authority_ref->'room','constraint_revision',t.checkpoint->'constraint_revision'),
 g.revision,g.policy_epoch,(t.authority_ref->>'config')::bigint,0,until_at) RETURNING id INTO aid;
 UPDATE run.effects SET current_approval_id=aid,permit_ref=NULL,revision=revision+1 WHERE id=f.id;
 RETURN aid;
END $$;

-- Called only inside the fenced dispatch transaction. A consumed permit is
-- reusable for the same still-unsent intent, never for a replacement.
CREATE FUNCTION app.authorize_effect(t run.tasks,f run.effects) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants; p app.approvals; permit jsonb;
BEGIN
 SELECT * INTO STRICT g FROM app.grants WHERE id=(t.authority_ref->>'grant')::uuid AND tenant_id=t.tenant_id
  AND revision=(t.authority_ref->>'revision')::bigint AND revoked_at IS NULL AND expires_at>clock_timestamp() FOR SHARE;
 IF NOT g.constraints ? 'approval_seconds' AND f.current_approval_id IS NULL THEN RETURN NULL; END IF;
 IF f.task_id IS DISTINCT FROM t.id OR f.state<>'prepared' OR f.executor<>'runtime' OR f.cancel_requested_at IS NOT NULL
 OR t.state<>'running' OR t.cancel_epoch<>0 OR t.pause_requested_at IS NOT NULL OR app.pending_input(t)
 OR NOT 'task.approve'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
 IF f.current_approval_id IS NULL THEN RETURN app.request_approval(t,f,g,1); END IF;
 SELECT * INTO STRICT p FROM app.approvals WHERE id=f.current_approval_id AND effect_id=f.id AND tenant_id=t.tenant_id FOR UPDATE;
 IF (p.tool_name,p.tool_version,p.request_key,p.args_hash,p.grant_revision,p.policy_epoch,p.resource_generation,p.allowed_actor)
 IS DISTINCT FROM (f.tool_name,f.tool_version,f.operation_key,f.args_hash,g.revision,g.policy_epoch,(t.authority_ref->>'config')::bigint,g.principal_id)
 OR p.target_refs IS DISTINCT FROM jsonb_build_object('task',t.id,'room',t.authority_ref->'room','constraint_revision',t.checkpoint->'constraint_revision')
 OR p.state NOT IN ('approved','pending') THEN RAISE insufficient_privilege; END IF;
 IF p.expires_at<=clock_timestamp() THEN
  UPDATE app.approvals SET state='expired',revision=revision+1 WHERE id=p.id;
  RETURN app.request_approval(t,f,g,p.request_generation+1);
 END IF;
 IF p.state='pending' THEN RETURN p.id; END IF;
 permit:=jsonb_build_object('schema_version',1,'approval',p.id,'generation',p.request_generation,'hash',p.args_hash,
  'effect',p.effect_id,'grant_revision',p.grant_revision,'policy_epoch',p.policy_epoch,
  'resource_generation',p.resource_generation,'expires_at',p.expires_at,'amount_micro',0);
 IF p.consumed_at IS NOT NULL THEN
  IF f.permit_ref IS DISTINCT FROM permit OR p.consumed_effect_id<>f.id THEN RAISE insufficient_privilege; END IF;
  RETURN NULL;
 END IF;
 UPDATE app.approvals SET consumed_at=clock_timestamp(),consumed_effect_id=f.id,revision=revision+1
 WHERE id=p.id AND state='approved' AND consumed_at IS NULL AND expires_at>clock_timestamp();
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 UPDATE run.effects SET permit_ref=permit WHERE id=f.id AND state='prepared' AND current_approval_id=p.id;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN NULL;
END $$;
GRANT EXECUTE ON FUNCTION app.authorize_effect(run.tasks,run.effects) TO hisuda_execution;

CREATE FUNCTION app.decide_approval(token bytea,aid uuid,k text,expected bigint,answer text) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'task.approve',NULL); p app.approvals; t run.tasks; f run.effects;
 data jsonb; result jsonb; decision text; room uuid; fresh uuid;
BEGIN
 SELECT * INTO STRICT p FROM app.approvals WHERE id=aid AND tenant_id=g.tenant_id AND allowed_actor=g.principal_id;
 SELECT * INTO STRICT f FROM run.effects WHERE id=p.effect_id;
 PERFORM app.dm_manifest(f.root_id,f.session_id,NULL);
 PERFORM FROM run.root_scopes WHERE id=f.root_id AND state='active' AND deadline>clock_timestamp() FOR UPDATE;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=f.task_id FOR UPDATE;
 SELECT * INTO STRICT p FROM app.approvals WHERE id=aid FOR UPDATE;
 SELECT * INTO STRICT f FROM run.effects WHERE id=p.effect_id FOR UPDATE;
 IF p.grant_revision<>g.revision OR p.policy_epoch<>g.policy_epoch OR p.args_hash<>f.args_hash THEN RAISE insufficient_privilege; END IF;
 IF answer IS NULL THEN
  RETURN jsonb_build_object('version',1,'id',aid,'revision',p.revision,'state',p.state,'tool',p.tool_name,
   'tool_version',p.tool_version,'arguments',(f.args_ref#>>'{call,Arguments}')::jsonb,'amount_micro',0,
   'expires_at',p.expires_at,'target',p.target_refs,'generation',p.request_generation);
 END IF;
 IF k IS NULL OR length(k) NOT BETWEEN 1 AND 128 OR answer NOT IN ('approve','deny','renew') THEN RAISE check_violation; END IF;
 IF p.decision_key=k AND p.decision_receipt @> jsonb_build_object('decision',answer,'expected_revision',expected) THEN RETURN p.decision_receipt; END IF;
 IF p.state<>'pending' OR p.revision IS DISTINCT FROM expected OR t.state<>'waiting' OR t.wait_spec->>'approval' IS DISTINCT FROM aid::text
 OR t.cancel_epoch<>0 OR t.deadline<=clock_timestamp() OR f.state<>'prepared' OR f.current_approval_id<>aid
 OR f.cancel_requested_at IS NOT NULL OR t.pause_requested_at IS NOT NULL OR p.target_refs->'constraint_revision' IS DISTINCT FROM t.checkpoint->'constraint_revision'
 OR NOT EXISTS(SELECT FROM run.root_scopes WHERE id=t.root_id AND state='active') THEN RAISE SQLSTATE 'HS001'; END IF;
 IF answer='renew' AND p.expires_at<=clock_timestamp() THEN
  decision:='expired';
  fresh:=app.request_approval(t,f,g,p.request_generation+1);
  UPDATE run.tasks SET wait_spec=jsonb_set(wait_spec,'{approval}',to_jsonb(fresh)),wait_generation=wait_generation+1,
   revision=revision+1,updated_at=clock_timestamp() WHERE id=t.id;
 ELSE
  IF p.expires_at<=clock_timestamp() OR answer='renew' THEN RAISE SQLSTATE 'HS001'; END IF;
  decision:=CASE WHEN answer='approve' THEN 'approved' ELSE 'denied' END;
  data:=jsonb_build_object('schema_version',1,'approval',aid,'generation',t.wait_generation,'decision',decision);
  UPDATE run.tasks SET state='ready',next_check_at=NULL,revision=revision+1,updated_at=clock_timestamp() WHERE id=t.id;
  INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,deadline)
  VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',aid::text,data,
    encode(sha256(convert_to(data::text,'UTF8')),'hex'),t.deadline);
  PERFORM pg_notify('hisuda_ready','');
 END IF;
 result:=jsonb_strip_nulls(jsonb_build_object('version',1,'decision',answer,'state',decision,'revision',p.revision+1,
  'expected_revision',expected,'renewed_id',fresh));
 UPDATE app.approvals SET state=decision,revision=revision+1,decided_by=g.principal_id,decision_at=clock_timestamp(),
  decision_key=k,decision_receipt=result WHERE id=p.id;
 RETURN result;
END $$;
GRANT EXECUTE ON FUNCTION app.decide_approval(bytea,uuid,text,bigint,text) TO hisuda_api;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.begin_attempt(rid uuid,worker uuid,gen bigint,op text,rev bigint,p jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.effect_fence(rid,worker,gen); f run.effects; t run.tasks; aid uuid;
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
 IF a.task_id IS NOT NULL AND f.kind='tool' THEN
  aid:=app.authorize_effect(t,f);
  IF aid IS NOT NULL THEN
   PERFORM run.attend(t,'approval');
   UPDATE run.tasks SET wait_spec=wait_spec||jsonb_build_object('approval',aid,'effect',f.id)
    WHERE id=t.id AND state='waiting';
   IF NOT FOUND THEN RAISE check_violation; END IF;
   PERFORM run.step_lease(rid,worker,gen,'yielded');
   RETURN -2;
  END IF;
 END IF;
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





CREATE OR REPLACE FUNCTION run.bind_handle(rid uuid,worker uuid,gen bigint,op text,attempt bigint,handle text,logkey text)
 RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); t run.tasks; f run.effects; s run.sessions; k text;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND state='running' FOR UPDATE;
 IF handle IS NULL OR handle !~ '^[A-Za-z0-9._/-]{1,128}$' OR logkey IS NULL OR logkey !~ '^[A-Za-z0-9._/-]{1,128}$'
 THEN RAISE check_violation; END IF;
 UPDATE run.effects SET state='pending',external_ref=handle,next_check_at=least(dispatch_until,t.deadline),
  continuation_state=jsonb_build_object('schema_version',1,'owner',worker,'generation',attempt,'log_ref',logkey,
   'query',false,'cancel',false,'callback',true,'constraint_revision',t.checkpoint->'constraint_revision'),
  revision=revision+1,updated_at=clock_timestamp()
 WHERE task_id=t.id AND executor='runtime' AND tool_name='multiply_integers' AND tool_version='1' AND operation_key=op
 AND state='dispatching' AND (originating_run_id=rid OR current_approval_id IS NOT NULL AND permit_ref->>'effect'=id::text) AND dispatch_owner=worker AND dispatch_generation=attempt
 AND dispatch_until>clock_timestamp() RETURNING * INTO STRICT f;
 SELECT * INTO STRICT s FROM run.sessions WHERE id=t.session_id;
 k:='tool_result/'||replace(f.request_id::text,'-','')||'/'||f.call_id;
 PERFORM run.write_fact(s,rid,t.root_id,NULL,k,jsonb_build_object('kind','tool_result','call',f.call_id,
  'request',replace(f.request_id::text,'-',''),'message',jsonb_build_object('role','tool','tool_call_id',f.call_id,
  'content',jsonb_build_object('status','Pending','effect',f.id)::text)));
 RETURN f.id;
END $$;

CREATE OR REPLACE FUNCTION run.wait_task(rid uuid,worker uuid,gen bigint,eid uuid) RETURNS void
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); t run.tasks; f run.effects;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND state='running' FOR UPDATE;
 SELECT * INTO STRICT f FROM run.effects WHERE task_id=t.id AND id=eid AND (originating_run_id=rid OR current_approval_id IS NOT NULL AND permit_ref->>'effect'=id::text)
 AND external_ref IS NOT NULL AND continuation_state->>'owner'=worker::text;
 UPDATE run.tasks SET state='waiting',wait_generation=wait_generation+1,
  wait_spec=jsonb_build_object('schema_version',1,'type','effects','predicate','all','effects',jsonb_build_array(eid),
  'consumed',checkpoint->'observation_through','deadline',deadline,'check_by',coalesce(f.next_check_at,deadline)),
  next_check_at=coalesce(f.next_check_at,deadline),revision=revision+1,updated_at=clock_timestamp()
 WHERE id=t.id RETURNING * INTO t;
 PERFORM run.wake_task(t);
 PERFORM run.step_lease(rid,worker,gen,'yielded');
END $$;


CREATE OR REPLACE FUNCTION run.admit_dm(ev uuid,worker uuid,gen bigint,account text)
 RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint,sid uuid,manifest jsonb)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; s run.sessions; a run.runs; t run.tasks; f run.effects;
BEGIN
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND source='dm' AND consumer='runtime' AND state='claimed'
 AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
 s:=run.input_session(ev);
 BEGIN
  manifest:=app.dm_manifest(e.root_id,s.id,NULL);
  IF manifest#>>'{request_source_manifest,account}' IS DISTINCT FROM account
  OR e.kind<>'task_resume' AND (manifest#>>'{request_source_manifest,source}' IS DISTINCT FROM e.dedupe_key
  OR manifest->>'body' IS DISTINCT FROM e.payload#>>'{input,message,content}') THEN RAISE insufficient_privilege; END IF;
 EXCEPTION WHEN insufficient_privilege OR no_data_found THEN
  UPDATE run.events SET state='dead',last_error='dm_authority_changed',claim_owner=NULL,claim_until=NULL
   WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
  UPDATE run.tasks SET state='cancelled',cancel_epoch=cancel_epoch+1,revision=revision+1,updated_at=clock_timestamp()
  WHERE id=e.task_id AND state='ready';
  RETURN;
 END;
 IF e.kind='task_resume' THEN
  SELECT * INTO STRICT t FROM run.tasks WHERE id=e.task_id AND root_id=e.root_id;
  IF app.pending_input(t) THEN
   UPDATE run.events SET state='ready',claim_owner=NULL,claim_until=NULL,available_at=clock_timestamp()+interval '250 ms',
    last_error='input_pending' WHERE id=ev AND claim_owner=worker AND claim_generation=gen;
   RETURN;
  END IF;
 END IF;
 sid:=s.id;
 SELECT x.* INTO STRICT rid,root,run_gen,head FROM run.admit(ev,worker,gen,s.next_seq,NULL,0,NULL) x;
 SELECT * INTO STRICT a FROM run.runs WHERE id=rid;
 IF e.kind='task_resume' THEN
  UPDATE run.tasks SET state='running',checkpoint=checkpoint||jsonb_build_object('observation_through',observation_seq-1,
    'through_seq',s.next_seq-1,'input_watermarks',s.input_watermarks),revision=revision+1,updated_at=clock_timestamp()
   WHERE id=e.task_id AND root_id=a.root_id AND session_id=s.id AND state='ready' AND pause_requested_at IS NULL
   AND wait_generation=(e.payload->>'generation')::bigint AND deadline>clock_timestamp() RETURNING * INTO STRICT t;
  UPDATE run.runs SET task_id=t.id WHERE id=a.id;
 ELSIF app.work_allowed(a.root_id) THEN
  t:=run.ensure_work(a);
 END IF;
 IF e.payload ? 'approval' THEN
  SELECT * INTO STRICT f FROM run.effects WHERE task_id=t.id AND current_approval_id=(e.payload->>'approval')::uuid
   AND state='prepared' AND id=(t.wait_spec->>'effect')::uuid FOR UPDATE;
  IF e.payload->>'decision'='denied' THEN
   UPDATE run.effects SET state='cancelled',receipt='{"schema_version":1,"proof":"unsent","reason":"denied"}',
    revision=revision+1 WHERE id=f.id;
   PERFORM run.write_fact(s,rid,t.root_id,NULL,'tool_result/'||replace(f.request_id::text,'-','')||'/'||f.call_id,
    jsonb_build_object('kind','tool_result','call',f.call_id,'request',replace(f.request_id::text,'-',''),
     'message',jsonb_build_object('role','tool','tool_call_id',f.call_id,'content','{"status":"Denied","code":"approval_denied"}')));
   PERFORM run.step_lease(rid,worker,run_gen,'cancelled');
   RETURN;
  END IF;
  UPDATE run.tasks SET wait_spec=NULL WHERE id=t.id;
  manifest:=manifest||jsonb_build_object('work',true,'approved_call',f.args_ref->'call',
    'approved_request',replace(f.request_id::text,'-',''));
  RETURN NEXT; RETURN;
 END IF;
 BEGIN
  manifest:=manifest||app.task_context(a.root_id);
 EXCEPTION WHEN no_data_found OR insufficient_privilege THEN
  PERFORM run.step_lease(rid,worker,run_gen,'failed');
  RETURN;
 END;
 RETURN NEXT;
END $$;



SET LOCAL ROLE hisuda_owner;
-- Optional review and internal status are evidence-only. They cannot generate
-- a model call, user message, new root or a charge.
CREATE FUNCTION app.task_review() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants; data jsonb;
BEGIN
 SELECT * INTO g FROM app.grants WHERE id=(NEW.authority_ref->>'grant')::uuid
 AND revision=(NEW.authority_ref->>'revision')::bigint AND 'task.review'=ANY(actions)
 AND expires_at>clock_timestamp() AND revoked_at IS NULL;
 IF NOT FOUND OR NEW.state<>'succeeded' OR NEW.checkpoint#>>'{limits,cost_limit}' IS NULL THEN RETURN NEW; END IF;
 data:=jsonb_build_object('schema_version',1,'cost_micro',0,'fact',EXISTS(SELECT FROM run.effects
   WHERE task_id=NEW.id AND executor='runtime' AND kind='tool' AND state='succeeded'),
   'delivery',EXISTS(SELECT FROM run.effects WHERE task_id=NEW.id AND action='SendMessage' AND state='succeeded'));
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(NEW.tenant_id,NEW.root_id,NEW.id,NEW.tenant_id,NEW.owner_bot_id,'runtime','task','review',NEW.id||'/review',data,
  encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 RETURN NEW;
END $$;
CREATE TRIGGER task_review AFTER UPDATE OF state ON run.tasks FOR EACH ROW
 WHEN(NEW.state='succeeded' AND OLD.state<>NEW.state) EXECUTE FUNCTION app.task_review();
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
