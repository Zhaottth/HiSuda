-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;


-- Only explicitly referenced or unambiguous live work in this DM may be changed.
CREATE FUNCTION app.work_target(root uuid) RETURNS run.tasks LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 WITH candidates AS (
 SELECT t FROM run.root_scopes g JOIN app.messages m ON m.id=(g.authority_snapshot->>'source')::uuid
 JOIN run.tasks t ON t.session_id=(g.authority_snapshot->>'session')::uuid AND t.tenant_id=g.tenant_id
 JOIN run.root_scopes parent ON parent.id=t.root_id AND parent.state='active'
 WHERE g.id=root AND g.authority_snapshot->>'purpose'='dm.reply'
 AND t.root_id<>root AND t.kind='work' AND t.state IN ('waiting','ready') AND t.deadline>clock_timestamp()
 AND t.authority_ref-ARRAY['source','source_hash','source_revision']=g.authority_snapshot-ARRAY['source','source_hash','source_revision']
 AND (m.reply_to_id IS NULL OR m.reply_to_id=(t.goal->>'source')::uuid) AND app.work_allowed(t.root_id)
 LIMIT 2)
 SELECT (t).* FROM candidates WHERE (SELECT count(*) FROM candidates)=1
$$;

CREATE FUNCTION app.pending_input(t run.tasks) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM app.messages m JOIN app.messages origin ON origin.id=(t.goal->>'source')::uuid
 JOIN run.sessions s ON s.id=t.session_id
 WHERE m.room_id=origin.room_id AND m.seq>origin.seq AND m.sender_kind='user' AND m.state='published'
 AND NOT (s.input_watermarks->'processed' ? m.id::text))
$$;
GRANT EXECUTE ON FUNCTION app.pending_input(run.tasks) TO hisuda_execution;

CREATE OR REPLACE FUNCTION app.task_context(root uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; f run.effects; c jsonb; m app.messages; h run.history_entries; changes jsonb:='[]'; linked boolean:=false;
BEGIN
 SELECT * INTO t FROM run.tasks WHERE root_id=root AND kind='work';
 IF NOT FOUND THEN
  t:=app.work_target(root);
  IF t.id IS NULL THEN RETURN '{}'; END IF;
  linked:=true;
 END IF;
 IF NOT app.work_allowed(t.root_id) OR t.deadline<=clock_timestamp() OR t.cancel_epoch<>0
 OR NOT linked AND (t.state<>'running' OR t.pause_requested_at IS NOT NULL)
 OR t.request_hash<>encode(sha256(convert_to(t.authority_ref::text,'UTF8')),'hex')
 OR NOT EXISTS(SELECT FROM run.root_scopes g WHERE g.id=t.root_id AND g.authority_snapshot=t.authority_ref AND g.state='active')
 THEN RAISE insufficient_privilege; END IF;
 IF NOT linked AND t.wait_generation=0 THEN RETURN '{"work":true}'; END IF;
 -- Rebuild from authorized immutable references. No private history text or cached summary.
 FOR c IN SELECT * FROM jsonb_array_elements(jsonb_build_array(t.goal)||t.constraints) LOOP
  SELECT * INTO STRICT m FROM app.messages WHERE tenant_id=t.tenant_id AND room_id=(t.authority_ref->>'room')::uuid
   AND sender_kind='user' AND sender_id=(t.authority_ref->>'owner')::uuid AND id=(c->>'source')::uuid
   AND state='published' AND message_revision=(c->>'revision')::bigint
   AND encode(sha256(convert_to(body,'UTF8')),'hex')=c->>'digest' FOR SHARE;
  SELECT * INTO STRICT h FROM run.history_entries WHERE session_id=t.session_id AND entry_key='input/'||m.id
   AND redacted_at IS NULL AND body_hash=encode(sha256(convert_to(body::text,'UTF8')),'hex')
   AND body#>>'{message,content}'=m.body AND entry_kind='user_input';
  IF c<>t.goal THEN changes:=changes||jsonb_build_array(m.body); END IF;
 END LOOP;
 IF linked THEN
  RETURN jsonb_build_object('target',t.id,'context',jsonb_build_object('state',t.state,
   'constraint_revision',t.checkpoint->'constraint_revision','approved_changes',changes,
   'original',(SELECT body FROM app.messages WHERE id=(t.goal->>'source')::uuid))::text);
 END IF;
 IF app.pending_input(t) THEN RAISE insufficient_privilege; END IF;
 SELECT x.* INTO STRICT f FROM run.effects x JOIN run.events e ON e.task_id=t.id AND e.kind='operation_observation'
 AND e.payload->>'effect'=x.id::text AND e.payload->>'state'='succeeded' AND e.state='done'
 AND (e.payload->>'observation_seq')::bigint=(t.checkpoint->>'observation_through')::bigint
 WHERE x.task_id=t.id AND x.id=(t.result_refs->>0)::uuid AND x.state='succeeded'
 AND x.args_hash=x.intent_hash AND x.continuation_state->>'constraint_revision' IS NOT NULL
 AND EXISTS(SELECT FROM run.history_entries h1 JOIN run.history_entries h2 ON h2.parent_entry_id=h1.id
  WHERE h1.session_id=t.session_id AND h1.request_id=x.request_id AND h1.call_id=x.call_id AND h1.entry_kind='tool_call'
  AND h2.session_id=h1.session_id AND h2.call_id=h1.call_id AND h2.request_id=h1.request_id AND h2.entry_kind='tool_result'
  AND h1.redacted_at IS NULL AND h2.redacted_at IS NULL AND (h2.body#>>'{message,content}')::jsonb->>'effect'=x.id::text);
 RETURN jsonb_build_object('resume',true,'context',jsonb_build_object('product',f.receipt->'product',
  'basis',f.continuation_state->'constraint_revision','constraint_revision',t.checkpoint->'constraint_revision',
  'changes_in_order',changes,'main_through',t.checkpoint->'through_seq',
  'instruction','Use the latest requirements. Recheck the result before delivery. Never repeat the operation.')::text);
END $$;

SET LOCAL ROLE hisuda_execution;
CREATE FUNCTION run.apply_task_input(a run.runs,tid uuid,src uuid,expected bigint) RETURNS void
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; g run.root_scopes; h run.history_entries; data jsonb; ref jsonb;
BEGIN
 SELECT * INTO STRICT g FROM run.root_scopes WHERE id=a.root_id AND authority_snapshot->>'source'=src::text;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND tenant_id=a.tenant_id AND session_id=a.session_id
  AND state IN ('ready','waiting') AND cancel_epoch=0 AND deadline>clock_timestamp() FOR UPDATE;
 IF EXISTS(SELECT FROM run.events WHERE task_id=tid AND source='task' AND dedupe_key=src::text) THEN RETURN; END IF;
 IF (t.checkpoint->>'constraint_revision')::bigint<>expected OR NOT app.work_allowed(t.root_id)
 OR t.authority_ref-ARRAY['source','source_revision','source_hash']<>g.authority_snapshot-ARRAY['source','source_revision','source_hash']
 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT h FROM run.history_entries WHERE session_id=a.session_id AND entry_key='input/'||src AND run_id=a.id;
 ref:=jsonb_build_object('source',src,'revision',g.authority_snapshot->'source_revision','digest',g.authority_snapshot->'source_hash');
 IF t.constraints->-1->>'digest'=ref->>'digest' OR t.goal->>'digest'=ref->>'digest' THEN RETURN; END IF;
 data:=jsonb_build_object('schema_version',1,'source',src,'prior_revision',expected,'revision',expected+1,'applied_at',clock_timestamp());
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','task','requirements_changed',src::text,data,
 encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 UPDATE run.tasks SET constraints=constraints||jsonb_build_array(ref),checkpoint=jsonb_set(
 jsonb_set(checkpoint,'{constraint_revision}',to_jsonb(expected+1)),'{requirements}',
 checkpoint->'requirements'||jsonb_build_object('control_seq',h.seq,'changes',(checkpoint#>'{requirements,changes}')||data)),
 revision=revision+1,updated_at=clock_timestamp() WHERE id=t.id;
END $$;
GRANT EXECUTE ON FUNCTION run.apply_task_input(run.runs,uuid,uuid,bigint) TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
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
 ELSE spec->'Messages' IS DISTINCT FROM CASE WHEN work ? 'resume' OR work ? 'target' THEN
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



CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; target run.tasks;
BEGIN
 SELECT * INTO STRICT m FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND kind='model' AND state='succeeded' AND receipt->>'finish'='tool_calls';
 permit:=app.dm_manifest(a.root_id,a.session_id,m.args_ref->'spec')-'body';
 room:=(permit#>>'{request_source_manifest,room}')::uuid;
 src:=(permit#>>'{request_source_manifest,source}')::uuid;
 SELECT * INTO STRICT f FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND call_id=cid AND kind='tool' AND executor='product' AND action='SendMessage'
 AND args_ref->>'model'=m.id::text FOR UPDATE;
 args:=(f.args_ref#>>'{call,Arguments}')::jsonb;
 IF args ? 'amend' THEN
  target:=app.work_target(a.root_id);
  IF target.id IS NULL OR jsonb_typeof(args->'amend') IS DISTINCT FROM 'boolean' THEN RAISE insufficient_privilege; END IF;
  IF args->'amend'='true' THEN
   PERFORM run.apply_task_input(a,target.id,src,(target.checkpoint->>'constraint_revision')::bigint);
  END IF;
  args:=args-'amend';
 END IF;
 IF txt IS NULL OR btrim(txt)='' OR octet_length(txt)>32768 OR args IS DISTINCT FROM jsonb_build_object('body',txt)
 THEN RAISE check_violation; END IF;
 IF f.state='succeeded' THEN RETURN f.receipt; END IF;
 IF f.state<>'prepared' OR f.revision IS DISTINCT FROM expected OR f.cancel_requested_at IS NOT NULL
 OR f.dispatch_generation<>0 OR f.dispatch_evidence->>'reconciliation_only' IS DISTINCT FROM 'false'
 THEN RAISE SQLSTATE 'HS003'; END IF;
 UPDATE run.effects SET state='dispatching',dispatch_owner=worker,dispatch_until=least(a.claim_until,clock_timestamp()+interval '5 seconds'),
 dispatch_generation=dispatch_generation+1,revision=revision+1,
 dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',jsonb_build_array(jsonb_build_object(
 'phase','authorized','generation',1,'run',a.id,'at',clock_timestamp()))) WHERE id=f.id;
 UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id)
 VALUES(a.tenant_id,room,n,'bot',(permit#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),
 txt,'published',f.id,f.originating_run_id,src) RETURNING * INTO msg;
 v:=app.visible(msg,'message.published');
 result:=jsonb_build_object('schema_version',1,'message_id',msg.id,'room_seq',n,'visible_seq',v,'message_revision',msg.message_revision);
 INSERT INTO app.publications(tenant_id,room_id,message_id,effect_id,model_id,stream_key,permit,receipts)
 VALUES(a.tenant_id,room,msg.id,f.id,m.id,f.operation_key,permit||jsonb_build_object('publication_effect_id',f.id,
 'initiating_request_id',req,'model_request_id',req),result);
 UPDATE run.effects SET state='succeeded',dispatch_owner=NULL,dispatch_until=NULL,receipt=result,revision=revision+1
 WHERE id=f.id AND state='dispatching' AND dispatch_owner=worker AND dispatch_generation=1
 AND revision=expected+1 AND dispatch_until>clock_timestamp() AND cancel_requested_at IS NULL;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN result;
END $$;

SET LOCAL ROLE hisuda_execution;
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
 BEGIN
  manifest:=manifest||app.task_context(a.root_id);
 EXCEPTION WHEN no_data_found OR insufficient_privilege THEN
  PERFORM run.step_lease(rid,worker,run_gen,'failed');
  RETURN;
 END;
 RETURN NEXT;
END $$;


SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
