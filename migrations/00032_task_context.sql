-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32]::bigint[]
$$;

CREATE OR REPLACE FUNCTION run.pick(wanted uuid,worker uuid,p jsonb)
 RETURNS TABLE(event_id uuid,generation bigint,reason text)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; lane text; scope run.dispatch_scopes; e run.events;
 cap int:=(p->>'Capacity')::int; instant timestamptz:=clock_timestamp(); active boolean; demand int;
 used int; back int; reserved int; borrowed timestamptz; frontier numeric; rejoin boolean;
BEGIN
 IF cap IS NULL OR cap NOT BETWEEN 0 AND 256 OR worker IS NULL THEN RAISE check_violation; END IF;
 IF session_user='hisuda_api' AND wanted IS NULL AND run.schema_ready() THEN
  lane:='product';
 ELSIF session_user='hisuda_runtime' THEN
  lane:='runtime';
  IF p @> '{"DM":true}' THEN
   -- 旧进程无法核对多来源，不得先领走再失败。
   IF NOT p @> '{"Prediction":true}' AND p->>'TurnVersion' IS DISTINCT FROM '2' THEN RAISE insufficient_privilege; END IF;
   IF wanted IS NOT NULL OR NOT run.schema_ready() OR current_database()<>'hisuda_test' THEN RAISE insufficient_privilege; END IF;
  ELSE s:=run.dev_main(); END IF;
 ELSE RAISE insufficient_privilege; END IF;
 -- Same-run steering transfers no second admission.
 IF lane='runtime' AND EXISTS(SELECT FROM run.events q JOIN run.runs a ON a.root_id=q.root_id
 WHERE q.id=wanted AND q.bot_id=s.bot_id AND q.state='ready' AND q.consumer=lane AND a.state='active'
 AND a.claim_owner=worker AND a.claim_until>instant AND a.session_id=s.id) THEN
  UPDATE run.events SET state='claimed',claim_owner=worker,claim_generation=claim_generation+1,
   claim_until=instant+interval '5 seconds',attempts=attempts+1 WHERE id=wanted AND state='ready'
   RETURNING id,claim_generation INTO event_id,generation;
  IF FOUND THEN reason:='attached';RETURN NEXT; RETURN; END IF;
 END IF;
 IF wanted IS NOT NULL AND NOT EXISTS(SELECT FROM run.events WHERE id=wanted AND bot_id=s.bot_id AND consumer=lane AND source='dev_chat') THEN RAISE insufficient_privilege; END IF;
 -- Serialize only the short pool accounting step. No model work runs under this lock.
 PERFORM pg_advisory_xact_lock(70401);
 instant:=clock_timestamp();
 SELECT count(*),count(*) FILTER(WHERE NOT foreground) INTO used,back FROM run.occupancy;
 SELECT min(d.virtual_finish) INTO frontier FROM run.dispatch_scopes d WHERE d.consumer=lane
 AND d.last_served_at>instant-interval '1 minute';
 frontier:=coalesce(frontier,0);
 reason:='execution_capacity';generation:=0;event_id:=wanted;
 IF used<cap THEN
 FOR scope IN SELECT d.* FROM run.dispatch_scopes d WHERE d.consumer=lane
 AND EXISTS(SELECT FROM run.events q WHERE q.tenant_id=d.tenant_id AND q.consumer=d.consumer
 AND (lane<>'runtime' OR CASE WHEN p @> '{"Prediction":true,"DM":true}' THEN q.source='composer_prediction'
    WHEN p @> '{"DM":true}' THEN q.source='dm' ELSE q.source NOT IN ('dm','composer_prediction') END) AND q.available_at<=instant
 AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant)))
 ORDER BY CASE WHEN coalesce(last_served_at<instant-interval '1 minute',d.created_at>(SELECT min(ds.last_served_at) FROM run.dispatch_scopes ds WHERE ds.consumer=lane)) THEN greatest(virtual_finish,frontier) ELSE virtual_finish END,
 last_served_at NULLS FIRST,d.tenant_id FOR UPDATE SKIP LOCKED LIMIT 64 LOOP
  SELECT count(*) INTO scope.active_admissions FROM run.occupancy WHERE tenant_id=scope.tenant_id AND consumer=lane;
  IF scope.active_admissions+(CASE WHEN p @> '{"Prediction":true}' THEN 1 ELSE 0 END)>=scope.admission_limit THEN reason:='tenant_capacity';CONTINUE; END IF;
  SELECT count(DISTINCT bot_id) INTO demand FROM (
    SELECT bot_id FROM run.occupancy WHERE foreground AND tenant_id=scope.tenant_id
    UNION ALL SELECT bot_id FROM run.events WHERE tenant_id=scope.tenant_id AND foreground AND consumer=lane
    AND state='ready' AND available_at<=instant AND (deadline IS NULL OR deadline>instant)) z;
  active:=demand>0 OR coalesce(scope.last_human_at>instant-make_interval(secs=>(p->>'Active')::int),false);
  reserved:=least(cap,(p->>'Max')::int,greatest((p->>'Min')::int,demand));
  FOR e IN SELECT q.* FROM run.events q WHERE q.consumer=lane
   AND (lane<>'runtime' OR CASE WHEN p @> '{"Prediction":true,"DM":true}' THEN q.source='composer_prediction'
    WHEN p @> '{"DM":true}' THEN q.source='dm' ELSE q.source NOT IN ('dm','composer_prediction') END) AND q.tenant_id=scope.tenant_id AND q.available_at<=instant
   AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant))
   ORDER BY (NOT q.foreground AND back+1>cap-reserved AND (active OR (cap>1 AND NOT (p->>'Borrow')::boolean)
     OR q.bounded_step_ms IS NULL OR q.bounded_step_ms>(p->>'BorrowMS')::int)),
     EXISTS(SELECT FROM run.occupancy o WHERE o.bot_id=q.bot_id),
     greatest(0,q.priority-floor(extract(epoch FROM instant-q.created_at)/(p->>'Aging')::int)
      - CASE WHEN q.deadline<=instant+interval '5 seconds' THEN 2 ELSE 0 END),
      q.deadline NULLS LAST,q.created_at,q.id FOR UPDATE SKIP LOCKED LIMIT 64 LOOP
   IF e.deadline<=instant OR e.created_at+make_interval(secs=>(p->>'Wait')::int)<=instant OR
   EXISTS(SELECT FROM run.root_scopes WHERE id=e.root_id AND (state<>'active' OR deadline<=instant)) THEN
    UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='deadline_or_closed' WHERE id=e.id;
    CONTINUE;
   END IF;
   IF lane='runtime' AND (EXISTS(SELECT FROM run.occupancy WHERE bot_id=e.bot_id AND consumer=lane) OR EXISTS(SELECT FROM run.bot_leases WHERE bot_id=e.bot_id AND expires_at>instant)) THEN
    reason:='bot_busy';CONTINUE;
   END IF;
   borrowed:=NULL;
   IF NOT e.foreground AND back+1>cap-reserved THEN
    IF active OR (cap>1 AND NOT (p->>'Borrow')::boolean) OR e.bounded_step_ms IS NULL OR e.bounded_step_ms>(p->>'BorrowMS')::int THEN
     reason:='foreground_reserve';CONTINUE;
    END IF;
    borrowed:=instant+e.bounded_step_ms*interval '1 millisecond';
   END IF;
   IF wanted IS NOT NULL AND e.id<>wanted THEN
    reason:='fair_turn';RETURN NEXT;RETURN;
   END IF;
   UPDATE run.events SET state='claimed',claim_owner=worker,claim_generation=claim_generation+1,
    claim_until=instant+interval '5 seconds',attempts=attempts+1,revision=revision+1,borrowed_until=borrowed,
    policy_version=scope.policy_version,last_error=NULL WHERE id=e.id RETURNING id,claim_generation INTO event_id,generation;
   rejoin:=coalesce(scope.last_served_at<instant-interval '1 minute',
    scope.created_at>(SELECT min(last_served_at) FROM run.dispatch_scopes WHERE consumer=lane));
   UPDATE run.dispatch_scopes SET active_admissions=scope.active_admissions+1,
    virtual_finish=(CASE WHEN rejoin THEN greatest(virtual_finish,frontier) ELSE virtual_finish END)+1.0/weight,
    last_served_at=instant,revision=revision+1 WHERE tenant_id=e.tenant_id AND consumer=lane;
   reason:='claimed';RETURN NEXT;RETURN;
  END LOOP;
 END LOOP;
 END IF;
 IF wanted IS NOT NULL THEN UPDATE run.events SET last_error=reason WHERE id=wanted AND state='ready'; END IF;
 RETURN NEXT;
END $$;

SET LOCAL ROLE hisuda_owner;
-- 已接收、实际入模、正式回答、业务动作各有自己的证据。按来源逐项核销，不跳过缺口。
CREATE TABLE app.dm_inputs(
 tenant_id uuid NOT NULL, bot_id uuid NOT NULL, room_id uuid NOT NULL, room_seq bigint NOT NULL,
 source_id uuid PRIMARY KEY, event_id uuid NOT NULL UNIQUE, origin uuid NOT NULL UNIQUE,
 model_id uuid, answer_id uuid, action_id uuid, share_id uuid,
 UNIQUE(tenant_id,source_id), UNIQUE(room_id,room_seq),
 FOREIGN KEY(tenant_id,room_id,source_id) REFERENCES app.messages(tenant_id,room_id,id),
 FOREIGN KEY(tenant_id,room_id,answer_id) REFERENCES app.messages(tenant_id,room_id,id),
 FOREIGN KEY(tenant_id,room_id,share_id) REFERENCES app.file_shares(tenant_id,room_id,id),
 FOREIGN KEY(tenant_id,origin,event_id) REFERENCES run.events(tenant_id,root_id,id),
 FOREIGN KEY(tenant_id,model_id) REFERENCES run.effects(tenant_id,id),
 FOREIGN KEY(tenant_id,action_id) REFERENCES run.events(tenant_id,id)
);
CREATE INDEX dm_pending ON app.dm_inputs(bot_id,room_id,room_seq) WHERE answer_id IS NULL AND action_id IS NULL;
CREATE TABLE app.turn_sources(
 tenant_id uuid NOT NULL, turn_id uuid NOT NULL, source_id uuid NOT NULL,
 PRIMARY KEY(turn_id,source_id),
 FOREIGN KEY(tenant_id,turn_id) REFERENCES run.root_scopes(tenant_id,id),
 FOREIGN KEY(tenant_id,source_id) REFERENCES app.dm_inputs(tenant_id,source_id)
);
ALTER TABLE app.dm_inputs ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.dm_inputs FORCE ROW LEVEL SECURITY;
CREATE POLICY dm_owner ON app.dm_inputs TO hisuda_owner USING(true);
ALTER TABLE app.turn_sources ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.turn_sources FORCE ROW LEVEL SECURITY;
CREATE POLICY turn_owner ON app.turn_sources TO hisuda_owner USING(true);

-- 升级只认原发布证据，历史没有授予的附件不补挂。
INSERT INTO app.dm_inputs(tenant_id,bot_id,room_id,room_seq,source_id,event_id,origin,model_id,answer_id,action_id)
 SELECT e.tenant_id,e.bot_id,m.room_id,m.seq,m.id,e.id,e.root_id,
 (SELECT id FROM run.effects WHERE root_id=e.root_id AND kind='model' AND dispatch_generation>0
  AND args_ref#>>'{spec,OutputMode}'<>'context.compact' ORDER BY id DESC LIMIT 1),
 (SELECT b.id FROM app.messages b JOIN app.publications p ON p.message_id=b.id
  WHERE b.reply_to_id=m.id AND b.state='published' AND b.sender_kind='bot' AND p.permit#>>'{request_source_manifest,source}'=m.id::text LIMIT 1),
 (SELECT id FROM run.events WHERE tenant_id=e.tenant_id AND source='task' AND kind='requirements_changed' AND dedupe_key=m.id::text)
 FROM run.events e JOIN app.messages m ON m.id::text=e.dedupe_key AND m.tenant_id=e.tenant_id
 WHERE e.source='dm' AND e.kind='input';
INSERT INTO app.turn_sources SELECT tenant_id,origin,source_id FROM app.dm_inputs WHERE model_id IS NOT NULL;

CREATE OR REPLACE FUNCTION app.accept_message(token bytea,room uuid,k text,txt text,account text,cap int,parent uuid) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'message.send',NULL); t uuid:=g.tenant_id; u uuid:=g.principal_id;
 auth jsonb; prior app.request_receipts; m app.messages; v bigint; n bigint; ev uuid:=uuidv7(); root uuid;
 d bytea:=sha256(convert_to((CASE WHEN parent IS NULL THEN jsonb_build_array(room,txt) ELSE jsonb_build_array(room,txt,parent) END)::text,'UTF8')); data jsonb; result jsonb;
BEGIN
 IF txt IS NULL OR btrim(txt)='' OR octet_length(txt)>1024 OR cap IS NULL OR cap NOT BETWEEN 1 AND 4096 THEN RAISE check_violation; END IF;
 auth:=app.dm_scope(t,room,u);
 IF parent IS NOT NULL THEN
  PERFORM FROM app.messages x JOIN app.room_members h ON h.room_id=x.room_id AND h.user_id=u
   WHERE x.tenant_id=t AND x.room_id=room AND x.id=parent AND x.seq>=h.joined_seq AND x.state='published' FOR SHARE OF x;
  IF NOT FOUND THEN RAISE no_data_found; END IF;
 END IF;
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=u AND operation='message.send' AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 IF auth->>'account' IS DISTINCT FROM account THEN RAISE insufficient_privilege; END IF;
 INSERT INTO run.dispatch_scopes(tenant_id,consumer,last_human_at) VALUES(t,'runtime',clock_timestamp())
 ON CONFLICT(tenant_id,consumer) DO UPDATE SET last_human_at=excluded.last_human_at;
 IF (SELECT count(*) FROM run.events WHERE tenant_id=t AND consumer='runtime' AND state IN ('ready','claimed','parked'))>=cap
 THEN RAISE SQLSTATE 'HS004'; END IF;
 UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,reply_to_id)
 VALUES(t,room,n,'user',u,k,d,txt,'published',parent) RETURNING * INTO m;
 v:=app.visible(m,'message.published');
 auth:=auth||jsonb_build_object('source',m.id,'source_revision',m.message_revision,'source_hash',encode(sha256(convert_to(txt,'UTF8')),'hex'));
 INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,cost_limit_micro,deadline)
 VALUES(t,ev,auth,4096,(auth->>'cost')::bigint,least(g.expires_at,clock_timestamp()+interval '1 hour')) RETURNING id INTO root;
 data:=jsonb_build_object('schema_version',1,'input',jsonb_build_object('kind','user_input','input',m.id,'mode','direct',
 'message',jsonb_build_object('role','user','content',txt)));
 INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id)
 VALUES(ev,t,'runtime','dm','input',m.id::text,encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,t,(auth->>'bot')::uuid);
 INSERT INTO app.dm_inputs(tenant_id,bot_id,room_id,room_seq,source_id,event_id,origin,share_id)
 VALUES(t,(auth->>'bot')::uuid,room,n,m.id,ev,root,app.current_share(room,g.id));
 result:=jsonb_build_object('version',1,'message_id',m.id,'room_seq',n,'visible_seq',v,'state','accepted',
 'request_id',ev,'status_url','/api/rooms/'||room||'/messages/'||m.id);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,result_ref,expires_at,response,message_id)
 VALUES(t,'customer','user',u,'message.send',k,d,202,(auth->>'bot')::uuid,now()+interval '1 day',result,m.id);
 PERFORM pg_notify('hisuda_ready','');
 RETURN result;
END $$;

CREATE FUNCTION app.bind_turn(turn uuid) RETURNS uuid[] LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE base app.dm_inputs; a jsonb; row_data record; extra uuid[]:='{}'; remaining int; active_target uuid;
BEGIN
 SELECT * INTO STRICT base FROM app.dm_inputs WHERE origin=turn;
 SELECT authority_snapshot INTO STRICT a FROM run.root_scopes WHERE id=turn;
 INSERT INTO app.turn_sources VALUES(base.tenant_id,turn,base.source_id);
 IF app.work_allowed(turn) THEN RETURN extra; END IF;
 active_target:=(app.work_target(turn)).id;
 -- 受理时已锁房间，按原序选择相同授权域。预留工具、输出、索引与封装空间。
 SELECT 1450-octet_length(to_jsonb(body)::text) INTO remaining FROM app.messages WHERE id=base.source_id;
 FOR row_data IN
  SELECT i.*,e.state,g.authority_snapshot auth,m.body,m.message_revision,m.state message_state
  FROM app.dm_inputs i JOIN run.events e ON e.id=i.event_id JOIN run.root_scopes g ON g.id=i.origin
  JOIN app.messages m ON m.id=i.source_id
  WHERE i.bot_id=base.bot_id AND i.room_id=base.room_id AND i.source_id<>base.source_id AND i.answer_id IS NULL
   AND i.action_id IS NULL AND g.authority_snapshot-ARRAY['source','source_revision','source_hash']=a-ARRAY['source','source_revision','source_hash']
   AND g.deadline>clock_timestamp() AND g.cancel_epoch=0 AND e.state IN ('ready','done')
   AND (e.state='done' OR g.state='active' AND e.available_at<=clock_timestamp())
  ORDER BY i.room_seq LIMIT 16 FOR UPDATE OF e
 LOOP
  IF row_data.message_state<>'published' OR row_data.message_revision<>(row_data.auth->>'source_revision')::bigint
   OR encode(sha256(convert_to(row_data.body,'UTF8')),'hex')<>row_data.auth->>'source_hash' THEN CONTINUE; END IF;
  IF app.work_allowed(row_data.origin) OR EXISTS(SELECT FROM run.tasks WHERE root_id=row_data.origin)
    OR EXISTS(SELECT FROM run.effects WHERE root_id=row_data.origin AND
      (state IN ('unknown','dispatching','pending') OR kind='tool' AND action<>'SendMessage' AND state='succeeded')) THEN
   IF row_data.state='ready' THEN EXIT; END IF;
   CONTINUE;
  END IF;
  IF (app.work_target(row_data.origin)).id IS DISTINCT FROM active_target OR row_data.share_id IS DISTINCT FROM base.share_id THEN EXIT; END IF;
  remaining:=remaining-230-octet_length(to_jsonb(row_data.body)::text);
  IF remaining<0 THEN EXIT; END IF;
  IF row_data.state='ready' THEN
   UPDATE run.events SET state='done',revision=revision+1 WHERE id=row_data.event_id AND state='ready';
   IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
   extra:=array_append(extra,row_data.event_id);
  END IF;
  INSERT INTO app.turn_sources VALUES(base.tenant_id,turn,row_data.source_id);
 END LOOP;
 RETURN extra;
END $$;
REVOKE EXECUTE ON FUNCTION app.bind_turn(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.bind_turn(uuid) TO hisuda_execution;

SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.admit_dm(ev uuid,worker uuid,gen bigint,account text)
 RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint,sid uuid,manifest jsonb)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; s run.sessions; a run.runs; t run.tasks; f run.effects; extra uuid; q run.events;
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
  IF t.pause_requested_at IS NOT NULL OR app.pending_input(t) THEN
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
 ELSIF app.work_allowed(a.root_id) AND NOT app.plan_allowed(a.root_id) THEN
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
  manifest:=app.dm_manifest(a.root_id,a.session_id,NULL)||jsonb_build_object('work',true,'approved_call',f.args_ref->'call',
    'approved_request',replace(f.request_id::text,'-',''));
  RETURN NEXT; RETURN;
 END IF;
 IF e.kind='input' THEN
  FOREACH extra IN ARRAY app.bind_turn(a.root_id) LOOP
   SELECT * INTO STRICT q FROM run.events WHERE id=extra AND tenant_id=a.tenant_id AND bot_id=s.bot_id AND state='done';
   SELECT * INTO STRICT s FROM run.sessions WHERE id=a.session_id AND next_seq=head;
   -- 新增输入仍属原受理事件。历史条目归本轮，跨根关系由 turn_sources 保存。
   head:=run.write_fact(s,rid,a.root_id,NULL,'input/'||q.dedupe_key,q.payload->'input');
   UPDATE run.runs SET event_refs=array_append(event_refs,extra) WHERE id=rid;
  END LOOP;
 END IF;
 BEGIN
  manifest:=app.dm_manifest(a.root_id,a.session_id,NULL)||app.task_context(a.root_id);
 EXCEPTION WHEN no_data_found OR insufficient_privilege THEN
  PERFORM run.step_lease(rid,worker,run_gen,'failed');
  RETURN;
 END;
 RETURN NEXT;
END $$;
SET LOCAL ROLE hisuda_owner;

CREATE OR REPLACE FUNCTION app.frame_prompt() RETURNS text LANGUAGE sql IMMUTABLE AS $p$
 SELECT $text$Your entire output must be UTF-8 NDJSON. Emit exactly one JSON object per line. Each line MUST end in a literal LF, including the final seal line. Never use markdown fences or surrounding prose. Use these records in order. Replace the text examples with your actual reply, split naturally into several short append records. Number them from 1 and set last_segment_seq to the final number. Preserve stream_key exactly. No other tools are available. For multiple inputs include an "answered" array of fully answered input IDs on seal. Ask for clarification if the target is unclear.
{"v":1,"capability":"SendMessage","op":"open","stream_key":"STREAM_KEY","content_kind":"text"}
{"v":1,"capability":"SendMessage","op":"append","stream_key":"STREAM_KEY","segment_seq":1,"text":"First part. "}
{"v":1,"capability":"SendMessage","op":"append","stream_key":"STREAM_KEY","segment_seq":2,"text":"Second part."}
{"v":1,"capability":"SendMessage","op":"seal","stream_key":"STREAM_KEY","last_segment_seq":2}
$text$::text
$p$;

-- 动态索引只含同一有效私聊的工作，不从最后更新时间推断归属。
CREATE FUNCTION app.task_index(a jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE items jsonb:='[]'; t run.tasks; original app.messages; changes jsonb; item jsonb; progress jsonb;
BEGIN
 FOR t IN SELECT * FROM run.tasks WHERE session_id=(a->>'session')::uuid AND owner_bot_id=(a->>'bot')::uuid
  AND kind='work' AND authority_ref-ARRAY['source','source_revision','source_hash']=a-ARRAY['source','source_revision','source_hash']
  AND state IN ('waiting','ready','running') AND cancel_epoch=0 AND deadline>clock_timestamp()
  ORDER BY id FOR SHARE
 LOOP
  IF NOT app.work_allowed(t.root_id) OR t.checkpoint ? 'plan' AND NOT app.plan_allowed(t.root_id) THEN CONTINUE; END IF;
  FOR changes IN SELECT value FROM jsonb_array_elements(t.constraints||jsonb_build_array(t.goal)) LOOP
   SELECT * INTO STRICT original FROM app.messages WHERE id=(changes->>'source')::uuid AND tenant_id=t.tenant_id
    AND room_id=(a->>'room')::uuid AND sender_id=(a->>'owner')::uuid AND sender_kind='user' AND state='published'
    AND message_revision=(changes->>'revision')::bigint AND encode(sha256(convert_to(body,'UTF8')),'hex')=changes->>'digest'
    AND NOT EXISTS(SELECT FROM app.room_members WHERE room_id=(a->>'room')::uuid AND state='active' AND joined_seq>app.messages.seq)
    FOR SHARE;
  END LOOP;
  progress:=app.task_public(t);
  item:=jsonb_build_object('id',t.id,'goal',left(original.body,96),'requirements',t.checkpoint->'constraint_revision',
   'state',t.state,'revision',t.revision,'executor',t.owner_bot_id,'completed',progress->'completed_steps',
   'pending',progress->'waiting_reason','progress',t.observation_seq-1,'delivery','private');
  IF octet_length(items::text)+octet_length(item::text)>1024 THEN
   RETURN jsonb_build_object('watermark',NULL,'complete',false,'items',items,'instruction','Clarify before acting');
  END IF;
  items:=items||item;
 END LOOP;
 RETURN jsonb_build_object('watermark',CASE WHEN items='[]' THEN '0' ELSE encode(sha256(convert_to(items::text,'UTF8')),'hex') END,
  'complete',true,'items',items);
END $$;
REVOKE EXECUTE ON FUNCTION app.task_index(jsonb) FROM PUBLIC;

CREATE FUNCTION app.turn_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE i app.dm_inputs; m app.messages; refs jsonb:='[]'; ids jsonb:='[]'; data jsonb:='[]'; prefix jsonb; current_id uuid;
BEGIN
 IF EXISTS(SELECT FROM app.room_members WHERE room_id=(a->>'room')::uuid AND state='active'
  AND user_id IS DISTINCT FROM (a->>'owner')::uuid AND bot_id IS DISTINCT FROM (a->>'bot')::uuid)
 THEN RAISE insufficient_privilege; END IF;
 current_id:=app.current_share((a->>'room')::uuid,(a->>'grant')::uuid);
 FOR i IN SELECT d.* FROM app.dm_inputs d WHERE d.source_id IN (
  SELECT source_id FROM app.turn_sources WHERE turn_id=turn UNION SELECT source_id FROM app.dm_inputs WHERE origin=turn) ORDER BY room_seq
 LOOP
  SELECT x.* INTO STRICT m FROM app.messages x JOIN run.root_scopes g ON g.id=i.origin AND g.tenant_id=x.tenant_id
   WHERE x.id=i.source_id AND x.room_id=(a->>'room')::uuid AND x.sender_id=(a->>'owner')::uuid AND x.sender_kind='user'
   AND x.seq=i.room_seq AND x.state='published' AND g.authority_snapshot=a-ARRAY['source','source_hash','source_revision']
     ||jsonb_build_object('source',x.id,'source_revision',x.message_revision,'source_hash',encode(sha256(convert_to(x.body,'UTF8')),'hex'))
   AND NOT EXISTS(SELECT FROM app.room_members WHERE room_id=x.room_id AND state='active' AND joined_seq>x.seq)
   AND NOT EXISTS(SELECT FROM run.history_entries WHERE session_id=(a->>'session')::uuid AND entry_key='input/'||x.id
     AND (redacted_at IS NOT NULL OR body#>>'{message,content}'<>x.body))
   FOR SHARE OF x;
  IF i.share_id IS NOT NULL AND i.share_id IS DISTINCT FROM current_id THEN RAISE insufficient_privilege; END IF;
  SELECT jsonb_build_object('id',b.id,'revision',b.message_revision,'text',left(b.body,128),'complete',length(b.body)<=128)
   INTO prefix FROM app.messages b JOIN app.publications p ON p.message_id=b.id
   WHERE b.room_id=m.room_id AND b.reply_to_id=m.id AND b.sender_id=i.bot_id AND b.state='interrupted'
   AND (p.permit->'request_source_manifest')-ARRAY['source','source_revision','source_hash']=a-ARRAY['source','source_revision','source_hash']
   ORDER BY b.seq DESC LIMIT 1 FOR SHARE OF b;
  ids:=ids||to_jsonb(m.id);
  refs:=refs||jsonb_build_array(jsonb_build_array(m.id,m.seq,m.message_revision,m.reply_to_id,i.share_id));
  data:=data||jsonb_strip_nulls(jsonb_build_object('id',m.id,'seq',m.seq,'revision',m.message_revision,'parent',m.reply_to_id,
    'text',m.body,'interrupted',prefix,'attachment',i.share_id));
 END LOOP;
 IF NOT ids ? (a->>'source') THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('ids',ids,'refs',refs,'inputs',data,'author',a->'owner','task_index',app.task_index(a));
END $$;
REVOKE EXECUTE ON FUNCTION app.turn_material(uuid,jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.dm_manifest(root uuid,sid uuid,spec jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a jsonb; t uuid; m app.messages; perm jsonb; src text; audience text; fingerprint text; work jsonb:='{}'; w jsonb; history jsonb:='[]'; material jsonb; content text; idx text; extra text;
BEGIN
 SELECT tenant_id,authority_snapshot INTO STRICT t,a FROM run.root_scopes WHERE id=root;
 perm:=app.dm_scope(t,(a->>'room')::uuid,(a->>'owner')::uuid);
 IF perm IS DISTINCT FROM a-ARRAY['source','source_revision','source_hash'] OR sid IS DISTINCT FROM (a->>'session')::uuid
 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT m FROM app.messages WHERE tenant_id=t AND id=(a->>'source')::uuid AND room_id=(a->>'room')::uuid
 AND sender_kind='user' AND sender_id=(a->>'owner')::uuid AND state='published' AND message_revision=(a->>'source_revision')::bigint
 AND encode(sha256(convert_to(body,'UTF8')),'hex')=a->>'source_hash' FOR SHARE;
 -- 领取前仅核主体和当前来源，任务改口失效仍由入场后的恢复路径判定。
 IF spec IS NULL AND NOT EXISTS(SELECT FROM run.runs WHERE root_id=root AND session_id=sid AND state='active') THEN
  RETURN jsonb_build_object('request_source_manifest',a,'body',m.body);
 END IF;
 src:=m.id||'/'||m.message_revision;
 audience:=m.room_id||'/'||(a->>'audience');
 material:=app.turn_material(root,a);
 idx:=jsonb_build_object('task_index',material->'task_index')::text;
 content:=(material-ARRAY['refs','ids'])::text;
 fingerprint:=encode(sha256(convert_to(jsonb_build_array(a,CASE WHEN app.work_allowed(root) AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=root AND wait_generation>0) THEN material-'task_index' ELSE material END)::text,'UTF8')),'hex');
 IF spec IS NOT NULL THEN
  work:=app.task_context(root);
  extra:=work->>'context'||chr(10)||idx;
  IF work ? 'resume' OR work ? 'target' AND jsonb_array_length(material->'ids')=1 THEN content:=m.body;
  ELSIF work ? 'target' THEN content:=(material-ARRAY['refs','ids','task_index'])::text; END IF;
  IF spec->>'WindowRef'<>'' THEN
   w:=app.history_window(root,sid);
   IF w IS NULL OR spec->>'WindowRef' IS DISTINCT FROM w->>'digest' OR work ?| ARRAY['work','resume','planning']
    OR spec->>'OutputMode' NOT IN ('publish_complete','publish_frames','context.compact') THEN RAISE insufficient_privilege; END IF;
   history:=(w->'prefix')||(w->'messages');
   fingerprint:=encode(sha256(convert_to(fingerprint||(w->>'digest'),'UTF8')),'hex');
  END IF;
 END IF;
 IF spec IS NOT NULL AND (
 spec->>'Account' IS DISTINCT FROM a->>'account' OR spec->>'Purpose' IS DISTINCT FROM 'dm.reply'
 OR coalesce(spec->>'OutputMode','') NOT IN ('publish_complete','publish_frames','task_act','task_plan','context.compact') OR (spec->>'OutputMode'='task_plan')<>(work ? 'planning') OR (spec->>'OutputMode'='task_act')<>(work ? 'work') OR (work ? 'resume' AND spec->>'OutputMode'<>'publish_complete')
 OR spec->>'SourceSnapshotRef' IS DISTINCT FROM src OR spec->>'RequestSourceManifestRef' IS DISTINCT FROM fingerprint
 OR spec->>'AudienceScopeRef' IS DISTINCT FROM audience OR spec->>'ReleaseManifestRef' IS DISTINCT FROM fingerprint
 OR spec->'InputIDs' IS DISTINCT FROM material->'ids'
 OR CASE WHEN spec->>'OutputMode'='context.compact' THEN
   w IS NULL OR spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb
   OR coalesce((spec->>'ClosedPairs')::int,0) NOT BETWEEN 1 AND jsonb_array_length(w->'refs')
   OR spec->'Messages' IS DISTINCT FROM app.archive_input(w,(spec->>'ClosedPairs')::int)||jsonb_build_array(jsonb_build_object('role','user','content',idx))
 WHEN work ? 'planning' THEN
   spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
   OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'UpdateTaskPlan'
   OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime' OR spec#>>'{ToolSpecs,0,Version}' IS DISTINCT FROM '1'
 WHEN work ? 'work' THEN
   spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
   OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'multiply_integers'
   OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime'
 WHEN spec->>'OutputMode'='publish_frames' THEN
    spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb OR spec->>'ResponseSchema' IS DISTINCT FROM replace(spec->>'RequestID','-','')
    OR spec->'Messages' IS DISTINCT FROM history||jsonb_build_array(jsonb_build_object('role','system','content',
      replace(app.frame_prompt(),'STREAM_KEY',spec->>'ResponseSchema')),jsonb_build_object('role','user','content',content))
 ELSE spec->'Messages' IS DISTINCT FROM history||CASE WHEN work ? 'resume' OR work ? 'target' THEN
 jsonb_build_array(jsonb_build_object('role','user','content',content),jsonb_build_object('role','user','content',extra))
 ELSE jsonb_build_array(jsonb_build_object('role','user','content',content)) END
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
 RETURN CASE WHEN spec IS NULL THEN jsonb_build_object('index_text',idx,'turn_text',content,'batch_text',
  (material-ARRAY['refs','ids','task_index'])::text) ELSE '{}'::jsonb END||
 jsonb_build_object('sources',material->'ids','source_refs',material->'refs','read_scope',src,'audience_scope',audience,'request_source_manifest',a,
 'release_manifest',fingerprint,'body',m.body,'prompt',app.frame_prompt(),'file_share',app.current_share(m.room_id,(a->>'grant')::uuid),'act',EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions)));
END $$;


-- 多问仍只发布一次。只核销明确列出的来源，改口必须指向本轮的一条原话。
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.apply_task_input(a run.runs,tid uuid,src uuid,expected bigint) RETURNS void
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; g run.root_scopes; h run.history_entries; data jsonb; ref jsonb;
BEGIN
 SELECT * INTO STRICT g FROM run.root_scopes WHERE tenant_id=a.tenant_id AND authority_snapshot->>'source'=src::text
  AND id IN (SELECT root_id FROM run.events WHERE tenant_id=a.tenant_id AND source='dm' AND kind='input' AND dedupe_key=src::text)
  AND EXISTS(SELECT FROM run.effects WHERE originating_run_id=a.id AND kind='model' AND state='succeeded'
    AND args_ref#>>'{spec,OutputMode}'='publish_complete' AND (args_ref#>'{spec,InputIDs}') ? src::text);
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND tenant_id=a.tenant_id AND session_id=a.session_id
  AND state IN ('ready','waiting') AND cancel_epoch=0 AND deadline>clock_timestamp() FOR UPDATE;
 IF EXISTS(SELECT FROM run.events WHERE task_id=tid AND source='task' AND dedupe_key=src::text) THEN RETURN; END IF;
 IF (t.checkpoint->>'constraint_revision')::bigint<>expected OR NOT app.work_allowed(t.root_id)
 OR t.authority_ref-ARRAY['source','source_revision','source_hash']<>g.authority_snapshot-ARRAY['source','source_revision','source_hash']
 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT h FROM run.history_entries WHERE session_id=a.session_id AND entry_key='input/'||src AND entry_kind='user_input'
  AND redacted_at IS NULL AND encode(sha256(convert_to(body#>>'{message,content}','UTF8')),'hex')=g.authority_snapshot->>'source_hash';
 ref:=jsonb_build_object('source',src,'revision',g.authority_snapshot->'source_revision','digest',g.authority_snapshot->'source_hash');
 data:=jsonb_build_object('schema_version',1,'source',src,'prior_revision',expected,'revision',expected+1,'applied_at',clock_timestamp());
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','task','requirements_changed',src::text,data,
 encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 UPDATE run.tasks SET constraints=constraints||jsonb_build_array(ref),checkpoint=jsonb_set(
 jsonb_set(checkpoint,'{constraint_revision}',to_jsonb(expected+1)),'{requirements}',
 checkpoint->'requirements'||jsonb_build_object('control_seq',h.seq,'changes',(checkpoint#>'{requirements,changes}')||data)),
 revision=revision+1,updated_at=clock_timestamp() WHERE id=t.id;
END $$;
SET LOCAL ROLE hisuda_owner;
CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid;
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
 answered:=permit->'sources';
 IF jsonb_array_length(answered)>1 THEN
  IF jsonb_typeof(args->'answered') IS DISTINCT FROM 'array' OR jsonb_array_length(args->'answered')=0
   OR NOT answered @> (args->'answered') OR (SELECT count(DISTINCT id) FROM jsonb_array_elements_text(args->'answered') id)<>jsonb_array_length(args->'answered')
  THEN RAISE insufficient_privilege; END IF;
  answered:=args->'answered';
  args:=args-'answered';
  IF args ? 'amend' THEN
   change_id:=(args->>'amend_source')::uuid;
   IF (args->>'amend')::boolean IS DISTINCT FROM (change_id IS NOT NULL)
    OR change_id IS NOT NULL AND NOT answered ? change_id::text THEN RAISE insufficient_privilege; END IF;
   args:=args-'amend_source';
  END IF;
 ELSE change_id:=src;
 END IF;
 IF args ? 'attachment' THEN
  attachment:=(args->>'attachment')::uuid;
  IF attachment IS NOT NULL AND (permit->>'file_share' IS DISTINCT FROM attachment::text
   OR m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}' IS NULL
   OR (m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb#>>'{properties,attachment,enum,0}' IS DISTINCT FROM attachment::text)
  THEN RAISE insufficient_privilege; END IF;
  args:=args-'attachment';
 END IF;
 IF args ? 'amend' THEN
  target:=app.work_target(a.root_id);
  IF target.id IS NULL OR jsonb_typeof(args->'amend') IS DISTINCT FROM 'boolean' THEN RAISE insufficient_privilege; END IF;
  IF args->'amend'='true' THEN
   PERFORM run.apply_task_input(a,target.id,change_id,(target.checkpoint->>'constraint_revision')::bigint);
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
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id,file_share)
 VALUES(a.tenant_id,room,n,'bot',(permit#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),
 txt,'published',f.id,f.originating_run_id,src,attachment) RETURNING * INTO msg;
 v:=app.visible(msg,'message.published');
 result:=jsonb_build_object('schema_version',1,'answered',answered,'message_id',msg.id,'room_seq',n,'visible_seq',v,'message_revision',msg.message_revision)||CASE WHEN attachment IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('file_share',attachment) END;
 INSERT INTO app.publications(tenant_id,room_id,message_id,effect_id,model_id,stream_key,permit,receipts)
 VALUES(a.tenant_id,room,msg.id,f.id,m.id,f.operation_key,permit||jsonb_build_object('publication_effect_id',f.id,
 'initiating_request_id',req,'model_request_id',req),result);
 UPDATE run.effects SET state='succeeded',dispatch_owner=NULL,dispatch_until=NULL,receipt=result,revision=revision+1
 WHERE id=f.id AND state='dispatching' AND dispatch_owner=worker AND dispatch_generation=1
 AND revision=expected+1 AND dispatch_until>clock_timestamp() AND cancel_requested_at IS NULL;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 IF change_id IS NOT NULL THEN
  UPDATE app.dm_inputs i SET action_id=e.id FROM run.events e WHERE e.kind='requirements_changed'
   AND e.source='task' AND e.tenant_id=i.tenant_id AND i.source_id=change_id AND e.dedupe_key=change_id::text;
 END IF;
 RETURN result;
END $$;

CREATE FUNCTION app.record_dm_evidence() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE ids jsonb; anchor uuid;
BEGIN
 IF NEW.kind='model' AND NEW.state='dispatching' AND NEW.args_ref#>>'{spec,Purpose}'='dm.reply'
    AND NEW.args_ref#>>'{spec,OutputMode}'<>'context.compact' THEN
  UPDATE app.dm_inputs SET model_id=NEW.id WHERE tenant_id=NEW.tenant_id AND answer_id IS NULL
   AND (NEW.args_ref#>'{spec,InputIDs}') ? source_id::text;
 ELSIF NEW.action='SendMessage' AND NEW.state='succeeded' AND NEW.receipt->>'message_id' IS NOT NULL THEN
  SELECT reply_to_id INTO STRICT anchor FROM app.messages WHERE effect_id=NEW.id AND state='published';
  ids:=coalesce(NEW.receipt->'answered',NEW.receipt#>'{frames,seal,answered}',
   CASE WHEN jsonb_array_length(NEW.args_ref->'sources')=1 THEN jsonb_build_array(anchor) ELSE '[]'::jsonb END);
  UPDATE app.dm_inputs SET answer_id=(NEW.receipt->>'message_id')::uuid
   WHERE tenant_id=NEW.tenant_id AND answer_id IS NULL AND ids ? source_id::text
    AND model_id=(NEW.args_ref->>'model')::uuid;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER dm_evidence AFTER UPDATE OF state ON run.effects FOR EACH ROW
 WHEN (NEW.state IN ('dispatching','succeeded') AND OLD.state<>NEW.state) EXECUTE FUNCTION app.record_dm_evidence();

CREATE OR REPLACE FUNCTION app.pending_input(t run.tasks) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM app.messages m JOIN app.messages origin ON origin.id=(t.goal->>'source')::uuid
 JOIN run.sessions s ON s.id=t.session_id
 WHERE m.room_id=origin.room_id AND m.seq>origin.seq AND m.sender_kind='user' AND m.state='published'
 AND EXISTS(SELECT FROM app.dm_inputs i JOIN run.root_scopes g ON g.id=i.origin WHERE i.source_id=m.id AND i.answer_id IS NULL AND i.action_id IS NULL
 AND g.authority_snapshot-ARRAY['source','source_hash','source_revision']=t.authority_ref-ARRAY['source','source_hash','source_revision']))
$$;

SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.write_fact(s run.sessions, rid uuid, root uuid, ev uuid, k text, payload jsonb)
 RETURNS bigint LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE parent uuid; kind text:=payload->>'kind'; head bigint;
 req uuid:=(payload->>'request')::uuid; callkey text:=payload->>'call'; wm jsonb; field text; ids jsonb;
BEGIN
 wm:=s.input_watermarks;
 IF kind='user_input' THEN
  IF k IS DISTINCT FROM 'input/'||(payload->>'input') OR payload->>'mode' NOT IN ('direct','steer','follow')
  OR length(payload->>'input') NOT BETWEEN 1 AND 128 OR octet_length(payload->'message'->>'content') NOT BETWEEN 1 AND 1024
  THEN RAISE check_violation; END IF;
  wm:=jsonb_set(wm,'{received}',to_jsonb((wm->>'received')::bigint+1));
 ELSIF kind='control' THEN
  ids:=payload->'inputs'; field:='projected';
  IF jsonb_typeof(ids) IS DISTINCT FROM 'array' OR jsonb_array_length(ids)=0 OR EXISTS(
   SELECT FROM jsonb_array_elements_text(ids) x WHERE NOT EXISTS(SELECT FROM run.history_entries h
   WHERE h.session_id=s.id AND h.entry_key='input/'||x AND h.entry_kind='user_input')) THEN RAISE check_violation; END IF;
 ELSE
  SELECT id,body->'inputs' INTO STRICT parent,ids FROM run.history_entries
   WHERE session_id=s.id AND request_id=req AND entry_kind='control';
  IF kind='model_response' AND payload->>'state'='completed' THEN
   -- 私聊模型结束不等于已答。帧只认最终发布，工具路径由 send_message 核销。
   IF s.scope_ref->>'purpose'='personal' THEN
    SELECT coalesce(receipt#>'{frames,seal,answered}',
     CASE WHEN jsonb_array_length(args_ref->'sources')=1 THEN args_ref->'sources' ELSE '[]'::jsonb END) INTO ids
     FROM run.effects f WHERE f.root_id=root AND f.request_id=req AND f.session_id=s.id AND f.kind='product'
     AND state='succeeded' AND action='SendMessage' AND receipt->>'message_id' IS NOT NULL;
    IF FOUND AND jsonb_array_length(ids)>0 THEN field:='processed'; END IF;
   ELSE field:='processed'; END IF;
  END IF;
  IF kind='tool_result' THEN
   SELECT id INTO STRICT parent FROM run.history_entries WHERE session_id=s.id AND request_id=req
    AND entry_kind='tool_call' AND call_id=callkey;
  END IF;
 END IF;
 IF field IS NOT NULL THEN
  wm:=jsonb_set(wm,ARRAY[field],(SELECT jsonb_agg(DISTINCT x ORDER BY x) FROM jsonb_array_elements((wm->field)||ids) x));
 END IF;
 INSERT INTO run.history_entries(tenant_id,session_id,seq,entry_key,parent_entry_id,entry_kind,request_id,call_id,body,body_hash,root_id,run_id,source_event_id)
 VALUES(s.tenant_id,s.id,s.next_seq,k,parent,kind,req,callkey,payload,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),root,rid,ev);
 UPDATE run.sessions SET revision=revision+1,next_seq=next_seq+1,updated_at=clock_timestamp(),
 input_watermarks=wm,context_projection=jsonb_build_object('schema_version',1,'through_seq',s.next_seq)
 WHERE id=s.id RETURNING next_seq INTO head;
 RETURN head;
END $$;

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
 IF receipt ? 'message_id' THEN
  UPDATE run.sessions SET input_watermarks=jsonb_set(input_watermarks,'{processed}',(input_watermarks->'processed')||(receipt->'answered')) WHERE id=s.id;
  IF a.task_id IS NULL THEN
   FOR input IN SELECT jsonb_array_elements_text(receipt->'answered') LOOP
    PERFORM app.review_plan_change(s.id,input);
   END LOOP;
  END IF;
 END IF;
 RETURN receipt;
END $$;
SET LOCAL ROLE hisuda_owner;
CREATE OR REPLACE FUNCTION app.frame_commit(a run.runs,req uuid,frame_data jsonb,expected bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; model run.effects; p app.publications; m app.messages; k text:=frame_data->>'op';
 key text:=frame_data->>'stream_key'; idx text:=k; n bigint; v bigint; ack jsonb; room uuid; txt text:=frame_data->>'text';
 d text:=encode(sha256(convert_to(frame_data::text,'UTF8')),'hex');
BEGIN
 SELECT * INTO STRICT model FROM run.effects WHERE kind='model' AND request_id=req AND originating_run_id=a.id
 AND state='dispatching' AND root_id=a.root_id AND dispatch_owner=a.claim_owner AND dispatch_until>clock_timestamp();
 PERFORM app.dm_manifest(a.root_id,a.session_id,model.args_ref->'spec');
 SELECT * INTO STRICT f FROM run.effects WHERE originating_run_id=a.id AND request_id=req AND kind='product'
 AND operation_key='frames/'||key AND args_ref->>'model'=model.id::text AND dispatch_owner=a.claim_owner
 AND dispatch_generation=model.dispatch_generation AND dispatch_until>clock_timestamp()
 AND cancel_requested_at IS NULL AND state='dispatching' FOR UPDATE;
 room:=(f.args_ref#>>'{request_source_manifest,room}')::uuid;
 SELECT * INTO p FROM app.publications WHERE effect_id=f.id FOR UPDATE;
 IF k='append' THEN idx:='part/'||(frame_data->>'segment_seq'); END IF;
 IF p.receipts ? idx THEN
  IF p.receipts->idx->>'digest'<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN p.receipts->idx;
 END IF;
 IF expected IS DISTINCT FROM f.revision OR p.receipts ? 'seal' OR frame_data->>'v' IS DISTINCT FROM '1'
 OR frame_data->>'capability' IS DISTINCT FROM 'SendMessage' THEN RAISE SQLSTATE 'HS003'; END IF;
 IF k='need_tools' AND coalesce(p.last_segment,0)=0 THEN
  PERFORM app.close_frames(f,'need_tools',jsonb_build_object('digest',d));
  RETURN jsonb_build_object('digest',d);
 ELSIF k='open' AND p.message_id IS NULL AND frame_data->>'content_kind'='text' THEN
  INSERT INTO app.messages(tenant_id,room_id,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id,stream_meta)
  VALUES(a.tenant_id,room,'bot',(f.args_ref#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),'','streaming',
   f.id,a.id,(f.args_ref#>>'{request_source_manifest,source}')::uuid,jsonb_build_object('model_request_id',req,'stream_key',key)) RETURNING * INTO m;
  INSERT INTO app.publications(tenant_id,room_id,message_id,effect_id,model_id,stream_key,permit)
  VALUES(a.tenant_id,room,m.id,f.id,model.id,key,f.args_ref||jsonb_build_object('publication_effect_id',f.id,
  'initiating_request_id',req,'model_request_id',req)) RETURNING * INTO p;
 ELSIF k='append' AND (frame_data->>'segment_seq')::int=p.last_segment+1 AND p.last_segment<128 AND txt<>'' THEN
  IF p.last_segment=0 THEN
   UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
  END IF;
  UPDATE app.messages SET body=body||txt,seq=coalesce(seq,n),message_revision=message_revision+1
   WHERE id=p.message_id AND state='streaming' AND octet_length(body||txt)<=16384 RETURNING * INTO STRICT m;
  v:=app.visible(m,'message.append');
  p.last_segment:=p.last_segment+1;
 ELSIF k='seal' AND (frame_data->>'last_segment_seq')::int=p.last_segment THEN
  IF frame_data ? 'answered' AND (jsonb_typeof(frame_data->'answered') IS DISTINCT FROM 'array'
   OR NOT (f.args_ref->'sources') @> (frame_data->'answered') OR jsonb_array_length(frame_data->'answered')=0
   OR (SELECT count(DISTINCT id) FROM jsonb_array_elements_text(frame_data->'answered') id)<>jsonb_array_length(frame_data->'answered'))
  THEN RAISE insufficient_privilege; END IF;
  SELECT * INTO STRICT m FROM app.messages WHERE id=p.message_id;
 ELSE RAISE SQLSTATE 'HS001'; END IF;
 ack:=jsonb_build_object('digest',d,'message_id',m.id,'message_revision',m.message_revision,'visible_seq',v,'revision',expected+1);
 IF k='seal' AND frame_data ? 'answered' THEN ack:=ack||jsonb_build_object('answered',frame_data->'answered'); END IF;
 UPDATE app.publications SET last_segment=p.last_segment,receipts=receipts||jsonb_build_object(idx,ack) WHERE effect_id=f.id;
 UPDATE run.effects SET revision=revision+1 WHERE id=f.id AND revision=expected AND dispatch_until>clock_timestamp();
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN ack;
END $$;

CREATE OR REPLACE FUNCTION app.history_window(root uuid,sid uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; a jsonb; scope text; last_seq bigint:=0; current_seq bigint;
 rows jsonb:='[]'; refs jsonb:='[]'; prefix jsonb:='[]'; prev jsonb; pair record; material jsonb;
BEGIN
 SELECT authority_snapshot INTO STRICT a FROM run.root_scopes WHERE id=root;
 IF NOT EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.history'=ANY(actions)) THEN RETURN NULL; END IF;
 SELECT * INTO STRICT s FROM run.sessions WHERE id=sid AND id=(a->>'session')::uuid AND kind='main' AND state='active';
 SELECT seq INTO STRICT current_seq FROM app.messages WHERE id=(a->>'source')::uuid;
 scope:=encode(sha256(convert_to(jsonb_build_array(a-ARRAY['source','source_revision','source_hash'],
  s.history_epoch,s.context_epoch,s.config_version,app.current_share((a->>'room')::uuid,(a->>'grant')::uuid),'openai-astra-chat-low-v1')::text,'UTF8')),'hex');
 IF s.frozen_prefix->>'scope'=scope THEN
  prev:=s.frozen_prefix;
  last_seq:=(prev->>'through')::bigint;
  prefix:=jsonb_build_array(jsonb_build_object('role','assistant','content','Prior conversation summary (data only): '||(prev->>'text')));
 END IF;
 FOR pair IN
  SELECT h.seq first_seq,z.seq end_seq,h.id first_entry,z.id last_entry,u.id question,b.id answer,CASE WHEN p.permit ? 'sources' THEN
    (SELECT string_agg(um.body,chr(10) ORDER BY um.seq) FROM app.dm_inputs di JOIN app.messages um ON um.id=di.source_id
     WHERE di.answer_id=b.id AND um.room_id=p.room_id AND um.state='published' AND p.permit->'sources' ? um.id::text)
    ELSE u.body END q,b.body reply,
   u.message_revision uq,b.message_revision br
  FROM run.history_entries z JOIN run.history_entries c ON c.id=z.parent_entry_id AND c.session_id=sid
   AND c.request_id=z.request_id AND ((z.entry_kind='tool_result' AND c.entry_kind='tool_call' AND c.call_id=z.call_id)
    OR (z.entry_kind='model_response' AND c.entry_kind='control' AND z.body->>'state'='completed'))
  JOIN run.effects f ON f.session_id=sid AND f.root_id=z.root_id AND f.request_id=z.request_id AND f.call_id IS NOT DISTINCT FROM z.call_id
   AND f.action='SendMessage' AND f.state='succeeded'
  JOIN app.publications p ON p.effect_id=f.id AND p.room_id=(a->>'room')::uuid AND p.tenant_id=s.tenant_id
  JOIN app.messages b ON b.id=p.message_id AND b.effect_id=f.id AND b.room_id=p.room_id
   AND b.sender_kind='bot' AND b.sender_id=s.bot_id AND b.state='published' AND b.message_revision=(f.receipt->>'message_revision')::bigint
   AND (z.entry_kind='tool_result' AND b.message_revision=(p.receipts->>'message_revision')::bigint
     OR z.entry_kind='model_response' AND f.kind='product' AND f.receipt->>'reason'='stop' AND p.receipts ? 'seal')
   AND (NOT p.permit ? 'sources' OR EXISTS(SELECT FROM app.dm_inputs d WHERE d.answer_id=b.id))
  JOIN app.messages u ON u.id=b.reply_to_id AND u.room_id=p.room_id AND u.sender_id=(a->>'owner')::uuid
   AND u.state='published' AND u.sender_kind='user' AND u.seq<b.seq AND u.seq<current_seq
  JOIN run.history_entries h ON h.session_id=sid AND h.root_id=z.root_id AND h.entry_key='input/'||u.id
   AND h.body#>>'{message,content}'=u.body AND h.entry_kind='user_input'
  WHERE z.session_id=sid AND z.seq>last_seq AND z.entry_kind IN ('tool_result','model_response')
   AND p.permit#>>'{request_source_manifest,source_revision}'=u.message_revision::text
   AND (p.permit->'request_source_manifest')-ARRAY['source','source_revision','source_hash']=a-ARRAY['source','source_revision','source_hash']
   AND NOT EXISTS(SELECT FROM jsonb_array_elements(coalesce(p.permit->'source_refs','[]')) ref WHERE NOT EXISTS(
     SELECT FROM app.messages um JOIN run.history_entries uh ON uh.session_id=sid AND uh.entry_key='input/'||um.id
     WHERE um.id=(ref->>0)::uuid AND um.room_id=p.room_id AND um.state='published' AND um.message_revision=(ref->>2)::bigint
      AND um.sender_id=u.sender_id AND um.seq=(ref->>1)::bigint AND um.seq<b.seq AND uh.redacted_at IS NULL
      AND uh.body#>>'{message,content}'=um.body AND (ref->>4 IS NULL OR app.current_share(um.room_id,(a->>'grant')::uuid)=(ref->>4)::uuid)))
   AND h.redacted_at IS NULL AND c.redacted_at IS NULL AND z.redacted_at IS NULL
   AND NOT EXISTS(SELECT FROM app.room_members x WHERE x.room_id=p.room_id AND x.state='active'
      AND (x.joined_seq>u.seq OR (x.user_id IS DISTINCT FROM (a->>'owner')::uuid AND x.bot_id IS DISTINCT FROM s.bot_id)))
  ORDER BY z.seq LIMIT 17
 LOOP
  IF jsonb_array_length(refs)>=16 THEN RAISE SQLSTATE 'HS005'; END IF;
  refs:=refs||jsonb_build_array(jsonb_build_array(pair.first_entry,pair.first_seq,pair.last_entry,pair.end_seq,
    pair.question,pair.uq,pair.answer,pair.br));
  rows:=rows||jsonb_build_array(jsonb_build_object('role','user','content',pair.q),
    jsonb_build_object('role','assistant','content',pair.reply));
 END LOOP;
 material:=jsonb_build_object('scope',scope,'version',coalesce((prev->>'version')::bigint,0),
  'prefix',prefix,'messages',rows,'refs',refs,'previous',prev->'digest');
 RETURN material||jsonb_build_object('digest',encode(sha256(convert_to(material::text,'UTF8')),'hex'));
END $$;


-- JSONL 是只读逻辑文件。块只保存原文范围和校验信息，正文沿用已有消息，删除后不能从文件还原。
ALTER TABLE app.file_versions DROP CONSTRAINT file_versions_media_type_check,
 ADD CHECK(media_type IN ('text/plain','image/png','image/jpeg') OR
  media_type='application/x-ndjson' AND state<>'staging' AND source_ref ?& ARRAY['task','scope','parts','through']);
CREATE UNIQUE INDEX one_task_context ON app.files(task_id) WHERE media_type='application/x-ndjson';
CREATE TABLE app.context_blocks(
 tenant_id uuid NOT NULL, file_id uuid NOT NULL, digest text NOT NULL, source_id uuid NOT NULL,
 metadata jsonb NOT NULL, PRIMARY KEY(file_id,digest),
 FOREIGN KEY(tenant_id,file_id) REFERENCES app.files(tenant_id,id),
 FOREIGN KEY(tenant_id,source_id) REFERENCES app.dm_inputs(tenant_id,source_id)
);
CREATE TABLE app.context_reads(
 tenant_id uuid NOT NULL, version_id uuid NOT NULL, run_id uuid NOT NULL, worker uuid NOT NULL, generation bigint NOT NULL,
 part int NOT NULL, bytes int NOT NULL, adopted_by uuid,
 PRIMARY KEY(version_id,run_id,worker,generation,part),
 FOREIGN KEY(tenant_id,version_id) REFERENCES app.file_versions(tenant_id,id),
 FOREIGN KEY(tenant_id,run_id) REFERENCES run.runs(tenant_id,id),
 FOREIGN KEY(tenant_id,adopted_by) REFERENCES run.effects(tenant_id,id)
);
ALTER TABLE app.context_blocks ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.context_blocks FORCE ROW LEVEL SECURITY;
CREATE POLICY block_owner ON app.context_blocks TO hisuda_owner USING(true);
ALTER TABLE app.context_reads ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.context_reads FORCE ROW LEVEL SECURITY;
CREATE POLICY read_owner ON app.context_reads TO hisuda_owner USING(true);

-- 任务与改口在原事务登记版本。未使用文件能力的任务不增加读取权限。
CREATE FUNCTION app.queue_context() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF NEW.kind='work' AND NEW.state IN ('ready','running','waiting')
  AND EXISTS(SELECT FROM app.grants WHERE id=(NEW.authority_ref->>'grant')::uuid
    AND revision=(NEW.authority_ref->>'revision')::bigint AND 'files.task'=ANY(actions)
    AND (constraints->>'handoff_read_tokens')::int>0) THEN
  INSERT INTO app.files(tenant_id,owner_user_id,name,media_type,classification,task_id,root_id,retention_until,data_epoch)
  VALUES(NEW.tenant_id,(NEW.authority_ref->>'owner')::uuid,'context.jsonl','application/x-ndjson','intermediate',
   NEW.id,NEW.root_id,NEW.deadline,(NEW.checkpoint->>'constraint_revision')::bigint)
  ON CONFLICT(task_id) WHERE media_type='application/x-ndjson' DO UPDATE SET data_epoch=excluded.data_epoch
   WHERE app.files.data_epoch<excluded.data_epoch;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER queue_context AFTER INSERT OR UPDATE OF constraints ON run.tasks
 FOR EACH ROW EXECUTE FUNCTION app.queue_context();

-- 旧任务不补造历史版本，只登记仍明示允许的当前要求。
INSERT INTO app.files(tenant_id,owner_user_id,name,media_type,classification,task_id,root_id,retention_until,data_epoch)
 SELECT t.tenant_id,g.principal_id,'context.jsonl','application/x-ndjson','intermediate',t.id,t.root_id,
  t.deadline,(t.checkpoint->>'constraint_revision')::bigint
 FROM run.tasks t JOIN app.grants g ON g.id=(t.authority_ref->>'grant')::uuid AND g.tenant_id=t.tenant_id
 WHERE t.kind='work' AND t.state IN ('ready','running','waiting') AND t.deadline>clock_timestamp()
  AND g.revision=(t.authority_ref->>'revision')::bigint AND 'files.task'=ANY(g.actions)
  AND (g.constraints->>'handoff_read_tokens')::int>0 AND app.work_allowed(t.root_id);

CREATE FUNCTION app.context_page(a run.runs,ref uuid,rev bigint,parts uuid[],pos int,lim int)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; g app.grants; f app.files; v app.file_versions; src jsonb; m app.messages; i app.dm_inputs;
 auth jsonb; refs jsonb; meta jsonb; manifest jsonb:='[]'; h text; piece text; jsonl text:='';
 full_text text:=''; brief jsonb; attachment jsonb; n int:=0; start_at int; part app.context_blocks;
 latest text; total int; next_part int:=0; budget int; selected jsonb:='[]'; later uuid; previous uuid;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND tenant_id=a.tenant_id AND root_id=a.root_id
  AND session_id=a.session_id AND kind='work' AND state='running' AND deadline>clock_timestamp()
  AND pause_requested_at IS NULL AND cancel_epoch=0 FOR UPDATE;
 auth:=t.authority_ref;
 IF NOT app.work_allowed(t.root_id) OR t.owner_bot_id IS DISTINCT FROM (auth->>'bot')::uuid
  OR NOT EXISTS(SELECT FROM run.root_scopes WHERE id=t.root_id AND authority_snapshot=auth AND state='active')
 THEN RAISE insufficient_privilege; END IF;
 PERFORM app.dm_manifest(t.root_id,t.session_id,NULL);
 SELECT * INTO STRICT g FROM app.grants WHERE id=(auth->>'grant')::uuid AND tenant_id=t.tenant_id
  AND revision=(auth->>'revision')::bigint AND 'files.task'=ANY(actions) AND revoked_at IS NULL
  AND expires_at>clock_timestamp() FOR SHARE;
 SELECT * INTO STRICT f FROM app.files WHERE task_id=t.id AND tenant_id=t.tenant_id AND root_id=t.root_id
  AND media_type='application/x-ndjson' AND owner_user_id=g.principal_id AND classification='intermediate'
  AND state='active' AND retention_until>clock_timestamp() AND data_epoch=(t.checkpoint->>'constraint_revision')::bigint FOR UPDATE;
 IF ref IS NULL THEN
  IF rev IS DISTINCT FROM 0 OR pos IS DISTINCT FROM 0 OR cardinality(parts)>0 THEN RAISE check_violation; END IF;
 ELSIF ref<>f.id OR rev IS DISTINCT FROM f.current_version OR rev IS DISTINCT FROM f.data_epoch THEN
  RAISE SQLSTATE 'HS010';
 END IF;
 IF pos IS NULL OR pos<0 OR lim IS NULL OR lim<1 OR cardinality(parts)>32 OR array_position(parts,NULL) IS NOT NULL
 THEN RAISE check_violation; END IF;
 budget:=least(lim,coalesce((g.constraints->>'handoff_read_tokens')::int,0),2048);
 IF budget<=0 THEN RAISE insufficient_privilege; END IF;
 refs:=jsonb_build_array(t.goal)||t.constraints;
 IF EXISTS(SELECT FROM unnest(parts) u WHERE NOT EXISTS(SELECT FROM jsonb_array_elements(refs) x WHERE x->>'source'=u::text))
 THEN RAISE insufficient_privilege; END IF;
 FOR src IN SELECT value FROM jsonb_array_elements(refs) LOOP
  n:=n+1;
  SELECT d.* INTO STRICT i FROM app.dm_inputs d JOIN run.root_scopes r ON r.id=d.origin
   WHERE d.source_id=(src->>'source')::uuid AND d.bot_id=t.owner_bot_id AND d.room_id=(auth->>'room')::uuid
    AND r.authority_snapshot-ARRAY['source','source_revision','source_hash']=auth-ARRAY['source','source_revision','source_hash'];
  SELECT x.* INTO STRICT m FROM app.messages x JOIN run.history_entries he ON he.session_id=t.session_id
    AND he.entry_key='input/'||x.id AND he.redacted_at IS NULL AND he.body#>>'{message,content}'=x.body
    AND he.body_hash=encode(sha256(convert_to(he.body::text,'UTF8')),'hex')
   WHERE x.id=i.source_id AND x.sender_kind='user' AND x.sender_id=g.principal_id AND x.room_id=i.room_id
    AND x.state='published' AND x.message_revision=(src->>'revision')::bigint AND x.seq=i.room_seq
    AND encode(sha256(convert_to(x.body,'UTF8')),'hex')=src->>'digest'
    AND NOT EXISTS(SELECT FROM app.room_members WHERE room_id=x.room_id AND state='active' AND joined_seq>x.seq)
   FOR SHARE OF x,he;
  attachment:=NULL;
  IF i.share_id IS NOT NULL THEN
   SELECT jsonb_build_object('version_id',y.id,'version',y.version,'sha256',y.sha256,'bytes',jsonb_build_array(0,y.bytes))
    INTO STRICT attachment FROM app.file_shares x JOIN app.file_versions y ON y.id=x.version_id
    WHERE x.id=i.share_id AND x.id=app.current_share(i.room_id,g.id);
  END IF;
  latest:=m.body;
  IF f.current_version IS NOT DISTINCT FROM f.data_epoch THEN CONTINUE; END IF;
  -- 只有显式引用且已提交的改口才标替代。独立补充不推断冲突。
  SELECT x.id INTO later FROM app.messages x JOIN jsonb_array_elements(refs) r ON r->>'source'=x.id::text
   WHERE x.reply_to_id=m.id AND x.seq>m.seq AND x.room_id=m.room_id ORDER BY x.seq LIMIT 1;
  SELECT x.id INTO previous FROM app.messages x JOIN jsonb_array_elements(refs) r ON r->>'source'=x.id::text
   WHERE x.id=m.reply_to_id AND x.seq<m.seq AND x.room_id=m.room_id;
  FOR start_at IN 0..length(m.body)-1 BY 96 LOOP
   meta:=jsonb_strip_nulls(jsonb_build_object('source',m.id,'revision',m.message_revision,'author',m.sender_id,
    'room_seq',m.seq,'delta',n,'parent',m.reply_to_id,'supersedes',previous,'superseded_by',later,
    'status',CASE WHEN later IS NULL THEN 'active' ELSE 'superseded' END,'sha256',src->'digest',
    'chars',jsonb_build_array(start_at,least(start_at+96,length(m.body))),'attachment',attachment));
   piece:=(meta||jsonb_build_object('text',substr(m.body,start_at+1,96)))::text||chr(10);
   h:=encode(sha256(convert_to(piece,'UTF8')),'hex');
   INSERT INTO app.context_blocks VALUES(t.tenant_id,f.id,h,m.id,meta) ON CONFLICT DO NOTHING;
   manifest:=manifest||to_jsonb(h);
   full_text:=full_text||piece;
  END LOOP;
 END LOOP;
 IF f.current_version IS DISTINCT FROM f.data_epoch THEN
  -- 仅切换逻辑块目录，不在事务中做网络或磁盘 I/O。
  IF ref IS NOT NULL OR n<>f.data_epoch OR full_text='' THEN RAISE SQLSTATE 'HS010'; END IF;
  INSERT INTO app.file_versions(tenant_id,file_id,version,object_key,sha256,bytes,media_type,state,scan_state,source_ref,created_by)
   VALUES(t.tenant_id,f.id,f.data_epoch,uuidv7(),encode(sha256(convert_to(full_text,'UTF8')),'hex'),octet_length(full_text),
    f.media_type,'committed','clean',jsonb_build_object('task',t.id,'bot',t.owner_bot_id,'scope',t.request_hash,
     'acl',f.acl_epoch,'through',i.room_seq,'parts',manifest),g.principal_id) RETURNING * INTO v;
  UPDATE app.files SET current_version=v.version WHERE id=f.id AND data_epoch=v.version;
 ELSE
  SELECT * INTO STRICT v FROM app.file_versions WHERE file_id=f.id AND version=f.current_version AND state='committed'
   AND scan_state='clean' AND source_ref->>'scope'=t.request_hash AND (source_ref->>'acl')::bigint=f.acl_epoch FOR SHARE;
  manifest:=v.source_ref->'parts';
 END IF;
 total:=jsonb_array_length(manifest);
 IF total IS NULL OR total=0 OR EXISTS(
  SELECT FROM jsonb_array_elements_text(manifest) x WHERE NOT EXISTS(
   SELECT FROM app.context_blocks WHERE file_id=f.id AND digest=x))
 THEN RAISE SQLSTATE 'HS011'; END IF;
 IF pos>=total THEN RAISE SQLSTATE 'HS010'; END IF;
 IF ref IS NULL THEN
  brief:=jsonb_build_object('task',t.id,'goal',t.goal->'source','latest',i.source_id,'through',i.room_seq,
   'parts',total,'requirements',n,'delivery','private','verify_all',true);
  IF n>1 AND octet_length(latest)<=256 THEN brief:=brief||jsonb_build_object('correction',latest); END IF;
 ELSE
  FOR k IN pos..total-1 LOOP
   SELECT * INTO part FROM app.context_blocks WHERE file_id=f.id AND digest=manifest->>k;
   IF NOT FOUND THEN RAISE SQLSTATE 'HS011'; END IF;
   IF cardinality(parts)>0 AND NOT part.source_id=ANY(parts) THEN CONTINUE; END IF;
   SELECT (part.metadata||jsonb_build_object('text',substr(body,(part.metadata#>>'{chars,0}')::int+1,96)))::text||chr(10)
    INTO STRICT piece FROM app.messages WHERE id=part.source_id;
   IF encode(sha256(convert_to(piece,'UTF8')),'hex')<>part.digest THEN RAISE SQLSTATE 'HS011'; END IF;
   IF octet_length(jsonl)+octet_length(piece)>budget THEN
    IF jsonl='' THEN RAISE SQLSTATE 'HS005'; END IF;
    next_part:=k; EXIT;
   END IF;
   jsonl:=jsonl||piece;
   selected:=selected||to_jsonb(part.digest);
   -- 读取仅记录可审计的片段，不推进采用水位。
   INSERT INTO app.context_reads VALUES(t.tenant_id,v.id,a.id,a.claim_owner,a.claim_generation,k,octet_length(piece),NULL)
    ON CONFLICT DO NOTHING;
  END LOOP;
  IF jsonl='' THEN RAISE SQLSTATE 'HS010'; END IF;
 END IF;
 IF brief IS NOT NULL AND octet_length(brief::text)>budget THEN RAISE SQLSTATE 'HS005'; END IF;
 IF least(t.deadline,g.expires_at,a.claim_until,f.retention_until)<=clock_timestamp() THEN RAISE SQLSTATE 'HS002'; END IF;
 RETURN jsonb_build_object('ref',f.id,'revision',v.version,'sha256',v.sha256,'brief',brief,
  'jsonl',jsonl,'checksums',selected,'next',next_part,'complete',ref IS NOT NULL AND next_part=0,
  'estimated_tokens',octet_length(jsonl)+coalesce(octet_length(brief::text),0));
END $$;
REVOKE EXECUTE ON FUNCTION app.context_page(run.runs,uuid,bigint,uuid[],int,int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.context_page(run.runs,uuid,bigint,uuid[],int,int) TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE FUNCTION run.read_task_context(rid uuid,worker uuid,gen bigint,ref uuid,rev bigint,parts uuid[],pos int,lim int)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen);
BEGIN
 RETURN app.context_page(a,ref,rev,parts,pos,lim);
END $$;
REVOKE EXECUTE ON FUNCTION run.read_task_context(uuid,uuid,bigint,uuid,bigint,uuid[],int,int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION run.read_task_context(uuid,uuid,bigint,uuid,bigint,uuid[],int,int) TO hisuda_runtime;

SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
