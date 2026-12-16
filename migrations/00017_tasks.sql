-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;


-- Reuse the task identity, lineage and session FK from the baseline.
ALTER TABLE run.tasks DROP CONSTRAINT tasks_wait_spec_check,
 ADD CHECK(wait_spec IS NULL OR (wait_spec @> '{"type":"effects"}'
 AND wait_spec->>'predicate' IN ('any','all') AND jsonb_array_length(wait_spec->'effects') BETWEEN 1 AND 8
 AND wait_spec ?& ARRAY['predicate','effects','consumed','deadline','check_by'])
 OR (wait_spec->>'type'='attention' AND wait_spec ?& ARRAY['reason','help_key','deadline']));
ALTER TABLE run.effects ADD task_id uuid, ADD FOREIGN KEY(tenant_id,root_id,session_id,task_id)
 REFERENCES run.tasks(tenant_id,root_id,session_id,id);
ALTER TABLE run.events ADD task_id uuid, ADD FOREIGN KEY(tenant_id,root_id,task_id)
 REFERENCES run.tasks(tenant_id,root_id,id);
CREATE UNIQUE INDEX one_work ON run.tasks(tenant_id,root_id) WHERE kind='work';
GRANT SELECT,INSERT,UPDATE ON run.tasks TO hisuda_execution;
CREATE POLICY local_execution ON run.tasks TO hisuda_execution
 USING(session_user='hisuda_runtime' AND current_database()='hisuda_test');

-- The grant names a specific authorized input, never a keyword in free text.
CREATE FUNCTION app.work_allowed(root uuid) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.root_scopes g JOIN app.grants p ON p.tenant_id=g.tenant_id
 AND p.id=(g.authority_snapshot->>'grant')::uuid WHERE g.id=root AND p.revision=(g.authority_snapshot->>'revision')::bigint
 AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp() AND 'task.work'=ANY(p.actions)
 AND p.constraints->>'work_hash'=g.authority_snapshot->>'source_hash')
$$;
GRANT EXECUTE ON FUNCTION app.work_allowed(uuid) TO hisuda_execution;

SET LOCAL ROLE hisuda_execution;
CREATE FUNCTION run.ensure_work(a run.runs) RETURNS run.tasks LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; g run.root_scopes; auth jsonb; s run.sessions;
BEGIN
 SELECT * INTO STRICT g FROM run.root_scopes WHERE id=a.root_id AND tenant_id=a.tenant_id FOR UPDATE;
 SELECT * INTO STRICT s FROM run.sessions WHERE id=a.session_id AND state='active';
 auth:=g.authority_snapshot;
 IF a.mode<>'act' OR a.state<>'active' OR g.state<>'active' OR a.root_cancel_epoch<>g.cancel_epoch
 OR a.task_id IS NOT NULL OR NOT app.work_allowed(g.id) OR auth->>'session' IS DISTINCT FROM s.id::text
 OR g.deadline<=clock_timestamp() OR g.cost_limit_micro<=0 THEN RAISE insufficient_privilege; END IF;
 INSERT INTO run.tasks(tenant_id,root_id,owner_bot_tenant_id,owner_bot_id,session_id,kind,goal,constraints,
  authority_ref,state,checkpoint,request_hash,deadline)
 VALUES(a.tenant_id,a.root_id,a.tenant_id,s.bot_id,s.id,'work',
  jsonb_build_object('source',auth->'source','revision',auth->'source_revision','digest',auth->'source_hash'),
  '[]',auth,'running',jsonb_build_object('schema_version',1,'constraint_revision',1,
  'requirements',jsonb_build_object('original',auth->'source','room',auth->'room','audience',auth->'audience',
    'acceptance','verified_result_and_delivery','changes','[]'::jsonb,'control_seq',0),
  'input_watermarks',s.input_watermarks,'through_seq',s.next_seq-1,'observation_through',0,
  'limits',jsonb_build_object('max_steps',least(25,g.max_steps),'steps_used',g.steps_used,
   'cost_limit',g.cost_limit_micro,'unit',g.cost_unit,'policy_version',g.policy_version,'failure_streak',0)),
  encode(sha256(convert_to(auth::text,'UTF8')),'hex'),g.deadline) RETURNING * INTO t;
 UPDATE run.runs SET task_id=t.id WHERE id=a.id AND task_id IS NULL;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 RETURN t;
END $$;

CREATE FUNCTION run.attend(t run.tasks,why text) RETURNS void LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE key text:=t.id||'/'||(t.wait_generation+1); data jsonb;
BEGIN
 data:=jsonb_build_object('schema_version',1,'type','attention','reason',why,'help_key',key,'deadline',t.deadline);
 UPDATE run.tasks SET state='waiting',wait_spec=data,wait_generation=wait_generation+1,next_check_at=deadline,
 revision=revision+1,updated_at=clock_timestamp() WHERE id=t.id AND state IN ('running','waiting')
 AND coalesce(wait_spec->>'type','')<>'attention';
 IF NOT FOUND THEN RETURN; END IF;
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','task','attention',key,data,
 encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 PERFORM pg_notify('hisuda_ready','');
END $$;

-- The original claim, the new Run and all tool attempts share one counter.
CREATE FUNCTION run.task_attempt() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks;
BEGIN
 IF TG_OP='INSERT' THEN
  SELECT task_id INTO NEW.task_id FROM run.runs WHERE id=NEW.originating_run_id AND root_id=NEW.root_id;
  RETURN NEW;
 END IF;
 IF OLD.task_id IS DISTINCT FROM NEW.task_id THEN RAISE check_violation; END IF;
 IF NEW.task_id IS NULL OR OLD.state<>'prepared' OR NEW.state<>'dispatching' THEN RETURN NEW; END IF;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=NEW.task_id AND state='running' AND pause_requested_at IS NULL
 AND deadline>clock_timestamp() FOR UPDATE;
 IF NEW.executor='runtime' THEN
  IF (t.checkpoint#>>'{limits,steps_used}')::int>=(t.checkpoint#>>'{limits,max_steps}')::int THEN RAISE SQLSTATE 'HS005'; END IF;
  UPDATE run.tasks SET checkpoint=jsonb_set(checkpoint,'{limits}',checkpoint->'limits'||jsonb_build_object(
   'steps_used',(checkpoint#>>'{limits,steps_used}')::int+1,'last_attempt_key',NEW.operation_key||'/'||NEW.dispatch_generation))
   WHERE id=t.id;
 END IF;
 RETURN NEW;
END $$;
GRANT EXECUTE ON FUNCTION run.task_attempt() TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
CREATE TRIGGER task_attempt BEFORE INSERT OR UPDATE ON run.effects FOR EACH ROW EXECUTE FUNCTION run.task_attempt();

-- App-owned immutable input and release manifest, including the verified result on resume.
CREATE FUNCTION app.task_context(root uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; f run.effects;
BEGIN
 SELECT * INTO t FROM run.tasks WHERE root_id=root AND kind='work';
 IF NOT FOUND THEN RETURN '{}'; END IF;
 IF NOT app.work_allowed(root) OR t.state<>'running' OR t.pause_requested_at IS NOT NULL THEN RAISE insufficient_privilege; END IF;
 IF t.wait_generation=0 THEN RETURN '{"work":true}'; END IF;
 SELECT * INTO STRICT f FROM run.effects WHERE task_id=t.id AND id=(t.result_refs->>0)::uuid AND state='succeeded';
 RETURN jsonb_build_object('resume',true,'context',jsonb_build_object('product',f.receipt->'product',
 'constraint_revision',t.checkpoint->'constraint_revision')::text);
END $$;
GRANT EXECUTE ON FUNCTION app.task_context(uuid) TO hisuda_execution;
CREATE OR REPLACE FUNCTION app.dm_manifest(root uuid,sid uuid,spec jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a jsonb; t uuid; m app.messages; perm jsonb; src text; audience text; fingerprint text; work jsonb:='{}';
BEGIN
 SELECT tenant_id,authority_snapshot INTO STRICT t,a FROM run.root_scopes WHERE id=root;
 perm:=app.dm_scope(t,(a->>'room')::uuid,(a->>'owner')::uuid);
 IF perm IS DISTINCT FROM a-ARRAY['source','source_revision','source_hash'] OR sid IS DISTINCT FROM (a->>'session')::uuid
 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT m FROM app.messages WHERE tenant_id=t AND id=(a->>'source')::uuid AND room_id=(a->>'room')::uuid
 AND sender_kind='user' AND sender_id=(a->>'owner')::uuid AND state='published' AND message_revision=(a->>'source_revision')::bigint
 AND encode(sha256(convert_to(body,'UTF8')),'hex')=a->>'source_hash' FOR SHARE;
 src:=m.id||'/'||m.message_revision;
 audience:=m.room_id||'/'||(a->>'audience');
 fingerprint:=encode(sha256(convert_to(a::text,'UTF8')),'hex');
 IF spec IS NOT NULL THEN work:=app.task_context(root); END IF;
 IF spec IS NOT NULL AND (
 spec->>'Account' IS DISTINCT FROM a->>'account' OR spec->>'Purpose' IS DISTINCT FROM 'dm.reply'
 OR coalesce(spec->>'OutputMode','') NOT IN ('publish_complete','publish_frames','task_act') OR (spec->>'OutputMode'='task_act')<>(work ? 'work') OR (work ? 'resume' AND spec->>'OutputMode'<>'publish_complete')
 OR spec->>'SourceSnapshotRef' IS DISTINCT FROM src OR spec->>'RequestSourceManifestRef' IS DISTINCT FROM fingerprint
 OR spec->>'AudienceScopeRef' IS DISTINCT FROM audience OR spec->>'ReleaseManifestRef' IS DISTINCT FROM fingerprint
 OR spec->'InputIDs' IS DISTINCT FROM jsonb_build_array(m.id)
 OR CASE WHEN work ? 'work' THEN
   spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
   OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'multiply_integers'
   OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime'
 WHEN spec->>'OutputMode'='publish_frames' THEN
    spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb OR spec->>'ResponseSchema' IS DISTINCT FROM replace(spec->>'RequestID','-','')
    OR spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','system','content',
      replace(app.frame_prompt(),'STREAM_KEY',spec->>'ResponseSchema')),jsonb_build_object('role','user','content',m.body))
 ELSE spec->'Messages' IS DISTINCT FROM CASE WHEN work ? 'resume' THEN
 jsonb_build_array(jsonb_build_object('role','user','content',m.body),jsonb_build_object('role','user','content',work->>'context'))
 ELSE jsonb_build_array(jsonb_build_object('role','user','content',m.body)) END
 OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'SendMessage'
 OR spec#>>'{ToolSpecs,0,Target}' IS DISTINCT FROM audience OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'product' END)
 THEN RAISE insufficient_privilege; END IF;
 IF spec->>'OutputMode'='publish_complete' AND EXISTS(
  SELECT FROM run.effects WHERE root_id=root AND args_ref#>>'{spec,OutputMode}'='publish_frames')
 AND NOT EXISTS(SELECT FROM run.effects f JOIN run.effects parent ON parent.id=(f.args_ref->>'model')::uuid
 WHERE f.root_id=root AND f.kind='product' AND f.receipt->>'reason'='need_tools' AND parent.state='succeeded'
 AND EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions))
 AND parent.receipt->>'act'='true' AND parent.receipt->>'finish'='stop')
 THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('read_scope',src,'audience_scope',audience,'request_source_manifest',a,
 'release_manifest',fingerprint,'body',m.body,'prompt',app.frame_prompt(),'act',EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions)));
END $$;


CREATE OR REPLACE FUNCTION app.seal_send() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE m run.effects; c jsonb:=NEW.body#>'{message,call}'; d text; args jsonb;
BEGIN
 SELECT * INTO m FROM run.effects WHERE kind='model' AND root_id=NEW.root_id AND session_id=NEW.session_id
 AND request_id=NEW.request_id AND originating_run_id=NEW.run_id AND args_ref#>>'{spec,Purpose}'='dm.reply';
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF m.args_ref#>>'{spec,OutputMode}'='task_act' AND c->>'Name'='multiply_integers'
 AND c->>'ID'=NEW.call_id AND m.state='succeeded' AND m.receipt->>'finish'='tool_calls' THEN RETURN NEW; END IF;
 IF m.state<>'succeeded' OR m.receipt->>'finish' IS DISTINCT FROM 'tool_calls'
 OR c->>'Name' IS DISTINCT FROM 'SendMessage' OR c->>'ID' IS DISTINCT FROM NEW.call_id THEN RAISE check_violation; END IF;
 args:=jsonb_build_object('schema_version',1,'model',m.id,'call',c);
 d:=encode(sha256(convert_to(args::text,'UTF8')),'hex');
 INSERT INTO run.effects(tenant_id,executor,kind,operation_key,intent_hash,root_id,session_id,request_id,call_id,
 originating_run_id,action,tool_name,tool_version,args_ref,args_hash,replay_policy)
 VALUES(m.tenant_id,'product','tool','send/'||m.request_id||'/'||NEW.call_id,d,m.root_id,m.session_id,
 m.request_id,NEW.call_id,m.originating_run_id,'SendMessage','SendMessage','1',args,d,'query');
 RETURN NEW;
END $$;

SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.input_session(ev uuid) RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions;
BEGIN
 SELECT v.* INTO s FROM run.events e JOIN run.root_scopes g ON g.id=e.root_id AND (g.origin_event_id=e.id OR e.kind='task_resume' AND e.task_id IS NOT NULL)
 JOIN run.sessions v ON v.id=(g.authority_snapshot->>'session')::uuid AND v.bot_id=e.bot_id AND v.tenant_id=e.tenant_id
 WHERE e.id=ev AND e.source='dm' AND e.consumer='runtime' AND v.state='active' AND v.kind='main'
 AND v.scope_ref->>'purpose'='personal' AND g.authority_snapshot->>'purpose'='dm.reply';
 IF FOUND THEN RETURN s; END IF;
 RETURN run.dev_main();
END $$;

CREATE OR REPLACE FUNCTION run.admit(ev uuid, worker uuid, gen bigint, expected bigint, current_run uuid, current_gen bigint, pending text)
RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.input_session(ev); g run.root_scopes; e run.events; b run.bot_leases; a run.runs;
 expiry timestamptz; h run.history_entries; data jsonb; resume boolean:=ev IS NULL;
BEGIN
 IF resume THEN
  SELECT * INTO STRICT h FROM run.history_entries WHERE session_id=s.id AND entry_key='input/'||pending
  AND NOT (s.input_watermarks->'processed' ? pending);
  ev:=h.source_event_id;
  IF ev IS NULL THEN
   -- A v2 input predates events. Bind a recovery event without rewriting its history.
   data:=jsonb_build_object('schema_version',1,'legacy',h.id);
   SELECT id INTO ev FROM run.events WHERE tenant_id=s.tenant_id AND source='legacy' AND dedupe_key=pending;
   IF NOT FOUND THEN
    ev:=uuidv7();
    INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,deadline)
    VALUES(s.tenant_id,ev,'{"schema_version":1,"development":true}',4096,clock_timestamp()+interval '1 hour') RETURNING id INTO root;
    INSERT INTO run.dispatch_scopes(tenant_id,consumer) VALUES(s.tenant_id,'runtime') ON CONFLICT DO NOTHING;
    INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id,state)
    VALUES(ev,s.tenant_id,'runtime','legacy','resume',pending,encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,s.bot_tenant_id,s.bot_id,'done');
   END IF;
  END IF;
 END IF;
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND tenant_id=s.tenant_id AND bot_id=s.bot_id AND consumer='runtime';
 root:=e.root_id;
 IF current_run IS NULL THEN
  g:=run.lock_scope(s,root);
  IF g.state<>'active' OR g.deadline<=clock_timestamp() THEN RAISE SQLSTATE 'HS002'; END IF;
  SELECT * INTO STRICT s FROM run.sessions WHERE id=s.id;
  IF s.next_seq<>expected THEN RAISE SQLSTATE 'HS002'; END IF;
  IF s.writer_until>clock_timestamp() THEN RAISE lock_not_available; END IF;
  IF resume AND s.input_watermarks->'processed' ? pending THEN RAISE SQLSTATE 'HS002'; END IF;
  expiry:=least(clock_timestamp()+interval '15 seconds',g.deadline);
  rid:=uuidv7();
  INSERT INTO run.bot_leases(bot_tenant_id,bot_id,owner_run_id,epoch,expires_at)
  VALUES(s.bot_tenant_id,s.bot_id,rid,1,expiry) ON CONFLICT(bot_id) DO UPDATE
  SET owner_run_id=excluded.owner_run_id,epoch=run.bot_leases.epoch+1,expires_at=expiry,revision=run.bot_leases.revision+1
  WHERE run.bot_leases.expires_at IS NULL OR run.bot_leases.expires_at<=clock_timestamp() RETURNING * INTO b;
  IF NOT FOUND THEN RAISE lock_not_available; END IF;
  UPDATE run.sessions SET writer_epoch=writer_epoch+1,writer_owner=rid,writer_until=expiry,revision=revision+1 WHERE id=s.id RETURNING * INTO s;
  UPDATE run.runs SET state='interrupted',ended_at=clock_timestamp(),revision=revision+1
  WHERE session_id=s.id AND state='active' AND claim_until<=clock_timestamp();
  run_gen:=b.epoch;
  INSERT INTO run.runs(id,tenant_id,root_id,session_id,event_refs,claim_owner,claim_generation,claim_until,
  session_writer_epoch,bot_lease_epoch,root_cancel_epoch,checkpoint)
  VALUES(rid,s.tenant_id,root,s.id,ARRAY[ev],worker,run_gen,expiry,s.writer_epoch,b.epoch,g.cancel_epoch,'{"schema_version":1}');
 ELSE
  a:=run.fence(current_run,worker,current_gen);
  IF a.root_id<>root OR resume THEN RAISE SQLSTATE 'HS002'; END IF;
  SELECT * INTO STRICT s FROM run.sessions WHERE id=s.id AND next_seq=expected;
  rid:=a.id; run_gen:=a.claim_generation;
  UPDATE run.runs SET event_refs=array_append(event_refs,ev) WHERE id=a.id;
 END IF;
 head:=s.next_seq;
 IF NOT resume THEN
  IF e.kind<>'task_resume' THEN
   head:=run.write_fact(s,rid,root,ev,'input/'||e.dedupe_key,e.payload->'input');
  END IF;
  UPDATE run.events SET state='done',claim_owner=NULL,claim_until=NULL,revision=revision+1
  WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
  IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 END IF;
 RETURN NEXT;
END $$;

CREATE OR REPLACE FUNCTION run.admit_dm(ev uuid,worker uuid,gen bigint,account text)
 RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint,sid uuid,manifest jsonb)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; s run.sessions; a run.runs; t run.tasks;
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
 manifest:=manifest||app.task_context(a.root_id);
 RETURN NEXT;
END $$;

CREATE OR REPLACE FUNCTION run.begin_attempt(rid uuid,worker uuid,gen bigint,op text,rev bigint,p jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.effect_fence(rid,worker,gen); f run.effects; t run.tasks;
BEGIN
 IF a.task_id IS NOT NULL THEN
  SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND state='running' AND cancel_epoch=0 AND pause_requested_at IS NULL FOR UPDATE;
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



-- Both paths lock the parent after its root and before consulting the effect.
CREATE FUNCTION run.wake_task(t run.tasks) RETURNS void LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE data jsonb; f run.effects;
BEGIN
 IF t.state<>'waiting' OR t.wait_spec->>'type'<>'effects' THEN RETURN; END IF;
 SELECT * INTO STRICT f FROM run.effects WHERE task_id=t.id AND id=(t.wait_spec#>>'{effects,0}')::uuid;
 IF f.state IN ('pending','dispatching') THEN RETURN; END IF;
 IF f.state='unknown' THEN PERFORM run.attend(t,'verification_required'); RETURN; END IF;
 IF (t.checkpoint#>>'{limits,failure_streak}')::int>=3 THEN PERFORM run.attend(t,'repeated_tool_error'); RETURN; END IF;
 IF f.state<>'succeeded' THEN
  UPDATE run.tasks SET state=CASE WHEN f.state='cancelled' THEN 'cancelled' ELSE 'failed' END,
   next_check_at=NULL,revision=revision+1,updated_at=clock_timestamp() WHERE id=t.id;
  RETURN;
 END IF;
 data:=jsonb_build_object('schema_version',1,'generation',t.wait_generation,'observation_seq',t.observation_seq-1);
 UPDATE run.tasks SET state='ready',result_refs=jsonb_build_array(f.id),next_check_at=NULL,
 revision=revision+1,updated_at=clock_timestamp() WHERE id=t.id;
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
 payload,payload_hash,priority,deadline,foreground)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',
 t.id||'/'||t.wait_generation,data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),5,t.deadline,false);
 PERFORM pg_notify('hisuda_ready','');
END $$;

CREATE FUNCTION run.bind_handle(rid uuid,worker uuid,gen bigint,op text,attempt bigint,handle text,logkey text)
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
 AND state='dispatching' AND originating_run_id=rid AND dispatch_owner=worker AND dispatch_generation=attempt
 AND dispatch_until>clock_timestamp() RETURNING * INTO STRICT f;
 SELECT * INTO STRICT s FROM run.sessions WHERE id=t.session_id;
 k:='tool_result/'||replace(f.request_id::text,'-','')||'/'||f.call_id;
 PERFORM run.write_fact(s,rid,t.root_id,NULL,k,jsonb_build_object('kind','tool_result','call',f.call_id,
  'request',replace(f.request_id::text,'-',''),'message',jsonb_build_object('role','tool','tool_call_id',f.call_id,
  'content',jsonb_build_object('status','Pending','effect',f.id)::text)));
 RETURN f.id;
END $$;

CREATE FUNCTION run.wait_task(rid uuid,worker uuid,gen bigint,eid uuid) RETURNS void
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); t run.tasks; f run.effects;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND state='running' FOR UPDATE;
 SELECT * INTO STRICT f FROM run.effects WHERE task_id=t.id AND id=eid AND originating_run_id=rid
 AND external_ref IS NOT NULL AND continuation_state->>'owner'=worker::text;
 UPDATE run.tasks SET state='waiting',wait_generation=wait_generation+1,
  wait_spec=jsonb_build_object('schema_version',1,'type','effects','predicate','all','effects',jsonb_build_array(eid),
  'consumed',checkpoint->'observation_through','deadline',deadline,'check_by',coalesce(f.next_check_at,deadline)),
  next_check_at=coalesce(f.next_check_at,deadline),revision=revision+1,updated_at=clock_timestamp()
 WHERE id=t.id RETURNING * INTO t;
 PERFORM run.wake_task(t);
 PERFORM run.step_lease(rid,worker,gen,'yielded');
END $$;

CREATE FUNCTION run.record_task_result(eid uuid,worker uuid,attempt bigint,handle text,outcome text,value bigint)
 RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; f run.effects; g run.root_scopes; evidence jsonb; data jsonb; args jsonb;
BEGIN
 SELECT r.* INTO STRICT g FROM run.root_scopes r JOIN run.effects x ON x.root_id=r.id WHERE x.id=eid FOR UPDATE OF r;
 SELECT * INTO STRICT t FROM run.tasks WHERE root_id=g.id AND kind='work' FOR UPDATE;
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND task_id=t.id AND tool_name='multiply_integers'
  AND external_ref=handle AND continuation_state->>'owner'=worker::text AND dispatch_generation=attempt FOR UPDATE;
 IF outcome IS NULL OR outcome NOT IN ('succeeded','failed','cancelled','unknown') OR (outcome='succeeded')<>(value IS NOT NULL)
 THEN RAISE check_violation; END IF;
 IF value IS NOT NULL THEN
  args:=(f.args_ref#>>'{call,Arguments}')::jsonb;
  IF value IS DISTINCT FROM (args->>'a')::bigint*(args->>'b')::bigint THEN RAISE check_violation; END IF;
 END IF;
 evidence:=jsonb_strip_nulls(jsonb_build_object('schema_version',1,'state',outcome,'product',value,'generation',attempt));
 IF f.state<>'pending' THEN
  IF f.receipt=evidence THEN RETURN false; END IF;
  RAISE SQLSTATE 'HS003';
 END IF;
 IF f.dispatch_until<=clock_timestamp() AND outcome<>'unknown' THEN RAISE SQLSTATE 'HS002'; END IF;
 UPDATE run.effects SET state=outcome,receipt=evidence,dispatch_owner=NULL,dispatch_until=NULL,next_check_at=NULL,
  dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||jsonb_build_object(
    'phase',outcome,'generation',attempt,'observed_at',clock_timestamp())),revision=revision+1,updated_at=clock_timestamp()
 WHERE id=eid;
 data:=jsonb_build_object('schema_version',1,'effect',eid,'state',outcome,'observation_seq',t.observation_seq);
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','task','operation_observation',
 eid||'/'||attempt,data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 UPDATE run.tasks SET observation_seq=observation_seq+1,revision=revision+1,updated_at=clock_timestamp()
 WHERE id=t.id RETURNING * INTO t;
 IF g.state='active' AND t.deadline>clock_timestamp() AND t.cancel_epoch=0 THEN PERFORM run.wake_task(t); END IF;
 RETURN true;
END $$;
CREATE FUNCTION run.complete_task(eid uuid,worker uuid,attempt bigint,handle text,outcome text,value bigint)
 RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT run.record_task_result(eid,worker,attempt,handle,outcome,value)
$$;

CREATE FUNCTION run.check_tasks() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects;
BEGIN
 FOR f IN SELECT * FROM run.effects WHERE task_id IS NOT NULL AND state='pending' AND next_check_at<=clock_timestamp()
  ORDER BY next_check_at LIMIT 8 LOOP
  BEGIN
   PERFORM run.record_task_result(f.id,f.dispatch_owner,f.dispatch_generation,f.external_ref,'unknown',NULL);
  EXCEPTION WHEN SQLSTATE 'HS003' THEN CONTINUE; END;
 END LOOP;
 UPDATE run.tasks SET state='failed',next_check_at=NULL,revision=revision+1,updated_at=clock_timestamp()
 WHERE id IN(SELECT id FROM run.tasks WHERE deadline<=clock_timestamp() AND state IN ('ready','waiting')
  ORDER BY deadline FOR UPDATE SKIP LOCKED LIMIT 8) AND state IN ('ready','waiting');
END $$;

-- Error identity excludes transport text, random IDs and argument order.
CREATE FUNCTION run.task_failures() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; key text; n int;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=NEW.task_id FOR UPDATE;
 key:=NEW.tool_name||'/'||NEW.tool_version||'/'||coalesce(NEW.args_ref->>'target',t.id::text);
 IF NEW.state='failed' THEN
  key:=key||'/'||coalesce(NEW.receipt#>>'{result,code}','process_exit');
  n:=CASE WHEN t.checkpoint#>>'{limits,failure_key}'=key THEN (t.checkpoint#>>'{limits,failure_streak}')::int+1 ELSE 1 END;
 ELSIF NEW.state='succeeded' AND starts_with(t.checkpoint#>>'{limits,failure_key}',key||'/') THEN n:=0;
 ELSE RETURN NEW; END IF;
 UPDATE run.tasks SET checkpoint=jsonb_set(checkpoint,'{limits}',checkpoint->'limits'||jsonb_build_object(
  'failure_key',key,'failure_streak',n)),revision=revision+1,updated_at=clock_timestamp() WHERE id=t.id;
 IF n>=3 AND OLD.state<>'pending' THEN PERFORM run.attend(t,'repeated_tool_error'); END IF;
 RETURN NEW;
END $$;
CREATE FUNCTION run.finish_task() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 UPDATE run.tasks SET state=CASE WHEN NEW.state='succeeded' AND EXISTS(SELECT FROM run.effects
   WHERE task_id=NEW.task_id AND action='SendMessage' AND state='succeeded') THEN 'succeeded'
   WHEN NEW.state='cancelled' THEN 'cancelled' ELSE 'failed' END,
   revision=revision+1,updated_at=clock_timestamp(),next_check_at=NULL WHERE id=NEW.task_id AND state='running';
 RETURN NEW;
END $$;
GRANT EXECUTE ON FUNCTION run.task_failures(),run.finish_task() TO hisuda_owner;
GRANT EXECUTE ON FUNCTION run.bind_handle(uuid,uuid,bigint,text,bigint,text,text),run.wait_task(uuid,uuid,bigint,uuid),
 run.complete_task(uuid,uuid,bigint,text,text,bigint),run.check_tasks() TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
CREATE TRIGGER task_failures AFTER UPDATE OF state ON run.effects FOR EACH ROW
 WHEN (NEW.task_id IS NOT NULL AND NEW.kind='tool' AND OLD.state IN ('dispatching','pending')
 AND NEW.state IN ('failed','succeeded')) EXECUTE FUNCTION run.task_failures();
CREATE TRIGGER finish_task AFTER UPDATE OF state ON run.runs FOR EACH ROW
 WHEN (NEW.task_id IS NOT NULL AND OLD.state='active' AND NEW.state NOT IN ('active','yielded')) EXECUTE FUNCTION run.finish_task();
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
