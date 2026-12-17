-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,49)::bigint)
$$;

CREATE OR REPLACE FUNCTION run.read_task_context(rid uuid,worker uuid,gen bigint,ref uuid,rev bigint,parts uuid[],pos int,lim int)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); assignment int; page jsonb;
BEGIN
 IF a.mode='work' THEN
  SELECT t.id,t.session_id,(c.checkpoint->>'part')::int INTO STRICT a.task_id,a.session_id,assignment FROM run.tasks c JOIN run.tasks t ON t.id=c.parent_id
   WHERE c.id=a.task_id AND c.kind='child' AND t.checkpoint->'constraint_revision'=c.checkpoint->'constraint_revision'
    AND t.authority_ref=c.authority_ref AND t.owner_bot_id=c.owner_bot_id;
 END IF;
 page:=app.context_page(a,ref,rev,parts,pos,lim);
 IF ref IS NULL AND assignment IS NOT NULL THEN
  page:=jsonb_set(page,'{brief,part}',to_jsonb(assignment));
  IF octet_length((page->'brief')::text)>lim THEN RAISE SQLSTATE 'HS005'; END IF;
  page:=jsonb_set(page,'{estimated_tokens}',to_jsonb(octet_length((page->'brief')::text)));
 END IF;
 RETURN page;
END $$;

SET LOCAL ROLE hisuda_owner;

-- 分项须由专门授权绑定整条原文。只在原根创建时确定总量，费用上限不变。
CREATE OR REPLACE FUNCTION app.accept_message(token bytea,room uuid,k text,txt text,account text,cap int,parent uuid) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'message.send',NULL); t uuid:=g.tenant_id; u uuid:=g.principal_id;
 auth jsonb; prior app.request_receipts; m app.messages; v bigint; n bigint; ev uuid:=uuidv7(); root uuid;
 d bytea:=sha256(convert_to((CASE WHEN parent IS NULL THEN jsonb_build_array(room,txt) ELSE jsonb_build_array(room,txt,parent) END)::text,'UTF8')); data jsonb; result jsonb;
BEGIN
 IF txt IS NULL OR btrim(txt)='' OR octet_length(txt)>1024 OR cap IS NULL OR cap NOT BETWEEN 1 AND 4096 THEN RAISE check_violation; END IF;
 IF EXISTS(SELECT FROM app.rooms WHERE id=room AND tenant_id=t AND kind='group') THEN
  RETURN app.accept_message(token,room,k,txt,account,cap,parent,'{}'::uuid[]);
 END IF;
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
 VALUES(t,ev,auth,CASE WHEN 'task.parts'=ANY(g.actions) AND g.constraints ? 'work_parts'
   AND g.constraints->>'work_hash'=auth->>'source_hash' AND g.constraints->>'bot'=auth->>'bot'
   AND g.id::text=auth->>'grant' AND g.revision::text=auth->>'revision'
   AND g.constraints->>'work_tokens' ~ '^[0-9]{1,5}$'
   THEN least((g.constraints->>'work_tokens')::int,32768) ELSE 4096 END,(auth->>'cost')::bigint,least(g.expires_at,clock_timestamp()+interval '1 hour')) RETURNING id INTO root;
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

CREATE OR REPLACE FUNCTION app.queue_work(a run.runs,brief text,g app.grants) RETURNS run.tasks LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; data jsonb; total int; cid uuid; sid uuid; k text;
BEGIN
 IF NOT 'task.child'=ANY(g.actions) AND NOT EXISTS(SELECT FROM jsonb_each(g.constraints->'proofs') p WHERE p.value->>'kind'='tool')
  THEN RAISE insufficient_privilege; END IF;
 t:=run.create_work(a,true);
 data:=jsonb_build_object('schema_version',1,'generation',0);
 IF 'task.child'=ANY(g.actions) THEN
  IF NOT 'files.task'=ANY(g.actions) OR coalesce((g.constraints->>'handoff_read_tokens')::int,0)<1024
     OR (SELECT draining FROM run.worker_gate) OR NOT EXISTS(SELECT FROM run.dispatch_scopes
        WHERE tenant_id=a.tenant_id AND consumer='runtime' AND admission_limit>=2)
     OR NOT EXISTS(SELECT FROM jsonb_each(g.constraints->'proofs') x WHERE x.value->>'kind'='delivery')
  THEN RAISE insufficient_privilege; END IF;
  UPDATE run.root_scopes SET max_children=least(8,coalesce((g.constraints->>'root_starts')::int,8))
   WHERE id=t.root_id AND children_started=0 AND children_created=0;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  data:=data||'{"child":true}';
 END IF;
 UPDATE run.tasks SET state='ready',checkpoint=checkpoint||jsonb_build_object('description',brief)||CASE WHEN data ? 'child' THEN '{"worker":true}'::jsonb ELSE '{}' END,
  wait_spec=jsonb_build_object('type','attention','reason','queued','help_key',id||'/0','deadline',deadline)
 WHERE id=t.id RETURNING * INTO STRICT t;
 -- 只接受本次获准的分项计划。一次 start，先持久化独立会话和分配，不取得工作写权。
 IF data ? 'child' AND g.constraints ? 'work_parts' THEN
  IF NOT 'task.parts'=ANY(g.actions) OR t.authority_ref ? 'personal_group'
     OR g.constraints#>>'{work_parts,goal}' IS DISTINCT FROM brief
     OR coalesce(g.constraints#>>'{work_parts,count}','') !~ '^[2-8]$'
     OR g.constraints->>'work_hash' IS DISTINCT FROM t.goal->>'digest' THEN RAISE insufficient_privilege; END IF;
  total:=(g.constraints#>>'{work_parts,count}')::int;
  UPDATE run.root_scopes SET children_created=total WHERE id=t.root_id AND max_children>=total
    AND children_started=0 AND children_created=0 AND max_steps-steps_used>=total;
  IF NOT FOUND OR (SELECT count(*) FROM run.events WHERE tenant_id=t.tenant_id AND consumer='runtime'
      AND state IN ('ready','claimed','parked'))+total>128 THEN RAISE insufficient_privilege; END IF;
  UPDATE run.tasks SET checkpoint=checkpoint||jsonb_build_object('parts',total) WHERE id=t.id RETURNING * INTO t;
  FOR i IN 1..total LOOP
   cid:=uuidv7(); k:=t.id||'/0/'||i;
   INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,kind,config_version,scope_ref)
    SELECT tenant_id,tenant_id,bot_id,'child',config_version,jsonb_build_object('schema_version',1,
      'purpose','work','root',t.root_id,'task',cid) FROM run.sessions WHERE id=t.session_id RETURNING id INTO STRICT sid;
   INSERT INTO run.tasks(id,tenant_id,root_id,parent_id,owner_bot_tenant_id,owner_bot_id,session_id,kind,goal,constraints,
    authority_ref,state,checkpoint,request_hash,deadline,wait_spec,spawn_key)
   VALUES(cid,t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,sid,'child',t.goal,t.constraints,t.authority_ref,
    'ready',t.checkpoint||jsonb_build_object('part',i),t.request_hash,t.deadline,
    jsonb_build_object('type','attention','reason','queued','help_key',k,'deadline',t.deadline),k);
   data:=data||jsonb_build_object('assignment',cid,'part',i);
   INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
    payload,payload_hash,priority,deadline,foreground)
   VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',k,
    data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),5,t.deadline,false);
  END LOOP;
  PERFORM pg_notify('hisuda_ready','');
  RETURN t;
 END IF;
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
  payload,payload_hash,priority,deadline,foreground)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',t.id||'/0',
  data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),5,t.deadline,false);
 PERFORM pg_notify('hisuda_ready','');
 RETURN t;
END $$;

CREATE OR REPLACE FUNCTION app.reserve_model(f run.effects) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE
 g run.root_scopes; en app.entitlements; q app.quota_periods; a app.ledger_accounts; h app.reservations;
 working boolean:=EXISTS(SELECT FROM run.runs WHERE id=f.originating_run_id AND mode='work');
 prediction boolean:=f.args_ref#>>'{spec,Purpose}'='composer_prediction';
 output_cap int:=CASE WHEN prediction THEN 128 ELSE 512 END;
 s jsonb:=f.args_ref->'spec'; price jsonb; bound int; amount bigint; held bigint; used bigint; tokens bigint;
 expiry timestamptz; now_at timestamptz:=clock_timestamp();
BEGIN
 IF session_user<>'hisuda_runtime' OR f.state<>'prepared' OR f.kind<>'model'
 OR s->>'ModelConfigVersion' IS DISTINCT FROM (CASE WHEN jsonb_typeof(s->'ToolSpecs')='array' AND s->'ToolSpecs'<>'[]'::jsonb
 AND s->>'Purpose'='dm.reply' THEN 'openai-astra-chat-low-v1+responses-send-v1'
 WHEN jsonb_typeof(s->'ToolSpecs')='array' AND s->'ToolSpecs'<>'[]'::jsonb THEN 'openai-astra-chat-low-v1+responses-multiply-v1' ELSE 'openai-astra-chat-low-v1' END)
 OR (s->>'ModelRef',s->>'Purpose',s->>'OutputLimit')
 IS DISTINCT FROM ('gpt-6.3-astra'::text,(SELECT CASE WHEN working THEN 'work' WHEN authority_snapshot->>'purpose' IN ('dm.reply','composer_prediction') THEN authority_snapshot->>'purpose' ELSE 'dev_chat' END FROM run.root_scopes WHERE id=f.root_id),output_cap::text)
 OR (s->>'RequestID')::uuid IS DISTINCT FROM f.request_id OR (s->>'RootID')::uuid IS DISTINCT FROM f.root_id
 OR coalesce(s->>'Account','') !~ '^[a-f0-9]{64}$' OR (NOT prediction AND jsonb_typeof(s->'Messages') IS DISTINCT FROM 'array')
 THEN RAISE SQLSTATE 'HS005'; END IF;
 SELECT * INTO STRICT g FROM run.root_scopes WHERE tenant_id=f.tenant_id AND id=f.root_id AND state='active' AND deadline>now_at;
 IF working THEN
  IF s->>'Account' IS DISTINCT FROM g.authority_snapshot->>'account' OR s->>'OutputMode' IS DISTINCT FROM 'text'
    OR coalesce(s->'ToolSpecs','null') NOT IN ('null','[]') OR NOT EXISTS(
    SELECT FROM run.tasks c JOIN run.tasks t ON t.id=c.parent_id JOIN app.files x ON x.task_id=t.id
    JOIN app.file_versions v ON v.file_id=x.id AND v.version=x.current_version
    WHERE c.id=f.task_id AND c.kind='child' AND c.checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision'
     AND x.data_epoch=(t.checkpoint->>'constraint_revision')::bigint AND v.version=x.data_epoch
     AND s->>'SourceSnapshotRef'=x.id::text AND s->'InputIDs'=jsonb_build_array(t.goal->'source')
     AND jsonb_array_length(s->'Messages')=2
     AND CASE WHEN c.checkpoint ? 'part' THEN
        split_part(s#>>'{Messages,1,content}',chr(10),1)='{"part":'||(c.checkpoint->>'part')||'}'
        AND encode(sha256(convert_to(substr(s#>>'{Messages,1,content}',strpos(s#>>'{Messages,1,content}',chr(10))+1),'UTF8')),'hex')=v.sha256
        ELSE encode(sha256(convert_to(s#>>'{Messages,1,content}','UTF8')),'hex')=v.sha256 END
     AND NOT app.pending_input(t)
     AND (SELECT count(*) FROM app.context_reads WHERE run_id=f.originating_run_id AND version_id=v.id)
        =jsonb_array_length(v.source_ref->'parts')) THEN RAISE insufficient_privilege; END IF;
  PERFORM app.dm_manifest(g.id,(g.authority_snapshot->>'session')::uuid,NULL);
  UPDATE app.context_reads SET adopted_by=f.id WHERE run_id=f.originating_run_id AND adopted_by IS NULL;
 ELSIF s->>'Purpose'='dm.reply' THEN
  PERFORM app.dm_manifest(f.root_id,f.session_id,s);
 END IF;
 SELECT * INTO STRICT en FROM app.entitlements WHERE tenant_id=f.tenant_id AND grant_key='dev-model' AND state='active'
 AND effective_from<=now_at AND effective_until>now_at AND source_kind=CASE WHEN prediction OR working OR s->>'Purpose'='dm.reply' THEN 'dm_test' ELSE 'dev' END;
 SELECT * INTO STRICT a FROM app.ledger_accounts WHERE tenant_id=f.tenant_id AND owner_id=en.beneficiary_id AND kind='payer' AND unit=g.cost_unit;
 SELECT * INTO STRICT q FROM app.quota_periods WHERE tenant_id=f.tenant_id AND beneficiary_id=en.beneficiary_id
 AND quota_key='advanced.week' AND unit='tokens' AND period_start<=now_at AND period_end>now_at AND effective_policy_digest=en.policy_digest;
 price:=en.benefits_snapshot;
 -- Conservative input envelope in bytes, plus framing and full output. Never use it as measured usage.
 IF prediction THEN
  IF f.foreground OR s->'ToolSpecs' IS DISTINCT FROM '[]'::jsonb OR s ? 'Messages' OR
    NOT EXISTS(SELECT FROM app.composer_predictions c WHERE c.root_id=g.id AND c.request_id=f.request_id
     AND c.state='pending' AND encode(c.sources,'hex')=s->>'SourceSnapshotRef' AND c.user_id=en.beneficiary_id
     AND c.deadline>clock_timestamp() AND g.authority_snapshot->>'account'=s->>'Account'
     AND c.deadline=(s->>'Deadline')::timestamptz AND app.composer_snapshot(c) IS NOT NULL)
   THEN RAISE insufficient_privilege; END IF;
  bound:=2048;
  SELECT coalesce(sum(CASE WHEN state='settled' THEN consumed_amount ELSE reserved_amount END),0)
   INTO used FROM app.reservations WHERE tenant_id=f.tenant_id AND quota_period_id=q.id
   AND state<>'released' AND limit_snapshot->>'purpose'='composer_prediction';
  IF (q.limit_units-q.used_units-q.reserved_units)::numeric*100<q.limit_units::numeric*15
   OR used+bound*(price->>'input')::bigint+output_cap*(price->>'output')::bigint>(g.authority_snapshot->>'budget')::bigint
   THEN RAISE SQLSTATE 'HS005'; END IF;
 ELSE
  bound:=octet_length((s->'Messages')::text)+coalesce(octet_length((s->'ToolSpecs')::text),0)+256;
 END IF;
 amount:=bound*(price->>'input')::bigint+output_cap*(price->>'output')::bigint;
 expiry:=least(g.deadline,en.effective_until,q.period_end,(s->>'Deadline')::timestamptz);
 IF expiry<=now_at OR amount IS NULL OR amount<=0 OR g.cost_limit_micro<=0 OR
 (g.payer_account_id IS NOT NULL AND g.payer_account_id<>a.id) OR
 (s->>'Deadline') IS NULL OR (s->>'Deadline')::timestamptz>expiry THEN RAISE SQLSTATE 'HS005'; END IF;
 SELECT * INTO h FROM app.reservations WHERE tenant_id=f.tenant_id AND effect_id=f.id;
 IF FOUND THEN
  IF h.request_hash<>f.intent_hash OR h.state<>'open' OR h.expires_at<=now_at OR h.payer_account_id<>a.id OR h.quota_period_id<>q.id
   OR h.price_ref<>price->>'price' THEN RAISE SQLSTATE 'HS005'; END IF;
  RETURN h.id;
 END IF;
 SELECT coalesce(sum(reserved_amount),0) INTO held FROM app.reservations
 WHERE tenant_id=f.tenant_id AND payer_account_id=a.id AND state IN ('open','disputed');
 SELECT coalesce(sum(CASE WHEN state='settled' THEN consumed_amount ELSE reserved_amount END),0),
 coalesce(sum(CASE WHEN state='settled' THEN (SELECT (v.measurement->>'Input')::bigint+(v.measurement->>'Output')::bigint
 FROM app.usage u JOIN app.usage_revisions v ON v.usage_id=u.id AND v.revision=u.current_revision
 WHERE u.effect_id=reservations.effect_id) ELSE reserved_tokens END),0)
 INTO used,tokens FROM app.reservations WHERE tenant_id=f.tenant_id AND root_id=f.root_id AND state<>'released';
 IF held+amount>a.balance_micro OR used+amount>g.cost_limit_micro OR tokens+bound+output_cap>g.token_limit
 OR q.used_units+q.reserved_units+bound+output_cap>q.limit_units THEN RAISE SQLSTATE 'HS005'; END IF;
 UPDATE run.root_scopes SET payer_account_id=a.id WHERE id=g.id AND payer_account_id IS NULL;
 INSERT INTO app.reservations(tenant_id,payer_account_id,root_id,effect_id,request_key,request_hash,unit,
 reserved_amount,reserved_tokens,price_ref,limit_snapshot,state,expires_at,quota_period_id)
 VALUES(f.tenant_id,a.id,g.id,f.id,f.operation_key,f.intent_hash,g.cost_unit,amount,bound+output_cap,price->>'price',
 jsonb_build_object('price',price,'account',s->>'Account','purpose',s->>'Purpose','config',s->>'ModelConfigVersion',
 'cost_limit_micro',g.cost_limit_micro,'token_limit',g.token_limit,'quota_allocations',jsonb_build_array(jsonb_build_object(
 'quota_period_id',q.id,'reserved_units',bound+output_cap,'unit',q.unit,'quota_key',q.quota_key))),'open',expiry,q.id) RETURNING id INTO h.id;
 UPDATE app.quota_periods SET reserved_units=reserved_units+bound+output_cap WHERE id=q.id;
 RETURN h.id;
END $$;

-- 全部有同一要求版本的成功证据才能合并。只插入换行，原工作历史逐份保留。
CREATE FUNCTION app.part_output(t run.tasks) RETURNS text LANGUAGE sql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT string_agg(h.body#>>'{message,content}',chr(10) ORDER BY (c.checkpoint->>'part')::int)
 FROM run.tasks c JOIN run.runs a ON a.task_id=c.id AND a.state='succeeded' AND a.mode='work'
 JOIN run.effects f ON f.originating_run_id=a.id AND f.kind='model' AND f.state='succeeded' AND f.receipt->>'finish'='stop'
 JOIN run.history_entries h ON h.run_id=a.id AND h.request_id=f.request_id AND h.entry_kind='model_response'
 WHERE c.parent_id=t.id AND c.kind='child' AND c.state='succeeded' AND c.root_id=t.root_id AND c.tenant_id=t.tenant_id
  AND c.owner_bot_id=t.owner_bot_id AND c.authority_ref=t.authority_ref AND c.request_hash=t.request_hash
  AND c.checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' AND c.checkpoint->'parts'=t.checkpoint->'parts'
  AND (c.checkpoint->>'part')::int BETWEEN 1 AND (t.checkpoint->>'parts')::int
  AND h.redacted_at IS NULL AND h.body->>'state'='completed' AND btrim(h.body#>>'{message,content}')<>''
  AND h.body_hash=encode(sha256(convert_to(h.body::text,'UTF8')),'hex')
 HAVING count(*)=(t.checkpoint->>'parts')::int AND count(DISTINCT c.checkpoint->'part')=count(*)
$$;
REVOKE EXECUTE ON FUNCTION app.part_output(run.tasks) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid; batch jsonb; quiet boolean:=false; reaction text;
BEGIN
 SELECT * INTO STRICT m FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND kind='model' AND state='succeeded' AND (receipt->>'finish'='tool_calls' OR (a.mode='work' AND a.state='succeeded'
  AND receipt->>'finish'='stop' AND args_ref#>>'{spec,Purpose}'='work' AND originating_run_id=a.id));
 SELECT * INTO STRICT f FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND call_id=cid AND kind='tool' AND executor='product' AND action='SendMessage'
 AND args_ref->>'model'=m.id::text FOR UPDATE;
 IF f.state='succeeded' THEN RETURN run.send_receipt(a.id,worker,a.claim_generation,req,cid); END IF;
 IF a.mode='work' THEN
  SELECT * INTO STRICT target FROM run.tasks WHERE id=(SELECT parent_id FROM run.tasks WHERE id=a.task_id AND state='succeeded')
   AND state='running' AND cancel_epoch=0 AND pause_requested_at IS NULL AND deadline>clock_timestamp();
  IF app.pending_input(target) OR NOT app.work_allowed(a.root_id) OR NOT EXISTS(
    SELECT FROM run.history_entries h WHERE h.run_id=a.id AND h.request_id=req AND h.entry_kind='model_response'
    AND h.redacted_at IS NULL AND (CASE WHEN target.checkpoint ? 'parts' THEN app.part_output(target)
      ELSE h.body#>>'{message,content}' END)=txt AND h.body_hash=encode(sha256(convert_to(h.body::text,'UTF8')),'hex'))
    THEN RAISE insufficient_privilege; END IF;
  permit:=(app.dm_manifest(a.root_id,target.session_id,NULL)-'body')||jsonb_build_object('sources',jsonb_build_array(target.goal->'source'));
 ELSE
  permit:=app.dm_manifest(a.root_id,a.session_id,m.args_ref->'spec')-'body';
 END IF;
 room:=(permit#>>'{request_source_manifest,room}')::uuid;
 src:=(permit#>>'{request_source_manifest,source}')::uuid;
 answered:=permit->'sources';
 IF txt IS NULL OR NOT (f.args_ref#>>'{call,Arguments}' IS JSON OBJECT WITH UNIQUE KEYS) THEN RAISE check_violation; END IF;
 args:=(f.args_ref#>>'{call,Arguments}')::jsonb;
 IF f.args_ref#>>'{call,Name}'='TaskAction' THEN
  IF txt IS DISTINCT FROM args->>'reply' OR NOT app.can_decide(a.root_id) THEN RAISE check_violation; END IF;
  IF args->'actions'<>'[]' THEN
   batch:=app.submit_actions(a,m,permit,args);
   txt:=batch->>'reply';
   -- 分项失败时只发送服务端状态，其他问题保留为未答。
   IF batch->>'confirmed'='false' AND jsonb_array_length(answered)>1 THEN
    SELECT jsonb_agg(x ORDER BY ord) INTO answered FROM jsonb_array_elements(answered) WITH ORDINALITY v(x,ord)
     WHERE EXISTS(SELECT FROM jsonb_array_elements(batch->'items') i WHERE i->'source'=x);
   END IF;
   quiet:=(batch->>'silent')::boolean;
  END IF;
 ELSE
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
 IF args ? 'reaction' THEN
  IF NOT permit->'request_source_manifest' ? 'personal_group' OR a.task_id IS NOT NULL OR args-'reaction'<>jsonb_build_object('body',txt)
   OR NOT ((m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb->'properties' ? 'reaction') THEN RAISE insufficient_privilege; END IF;
  reaction:=args->>'reaction'; args:=args-'reaction';
  IF reaction IS NOT NULL AND txt<>'' THEN RAISE check_violation; END IF;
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
 IF args IS DISTINCT FROM jsonb_build_object('body',txt) THEN RAISE check_violation; END IF;
 END IF;
 IF txt IS NULL OR reaction IS NULL AND btrim(txt)='' OR octet_length(txt)>32768 THEN RAISE check_violation; END IF;
 IF f.state<>'prepared' OR f.revision IS DISTINCT FROM expected OR f.cancel_requested_at IS NOT NULL
 OR f.dispatch_generation<>0 OR f.dispatch_evidence->>'reconciliation_only' IS DISTINCT FROM 'false'
 THEN RAISE SQLSTATE 'HS003'; END IF;
 UPDATE run.effects SET state='dispatching',dispatch_owner=worker,dispatch_until=least(CASE WHEN a.mode='work' THEN target.deadline ELSE a.claim_until END,clock_timestamp()+interval '5 seconds'),
 dispatch_generation=dispatch_generation+1,revision=revision+1,
 dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',jsonb_build_array(jsonb_build_object(
 'phase','authorized','generation',1,'run',a.id,'at',clock_timestamp()))) WHERE id=f.id;
 IF reaction IS NOT NULL THEN
  SELECT * INTO STRICT msg FROM app.messages WHERE id=src AND room_id=room AND sender_kind='user'
   AND sender_id<>(permit#>>'{request_source_manifest,bot}')::uuid AND state='published' FOR UPDATE;
  PERFORM app.record_reaction(msg,(permit#>>'{request_source_manifest,bot}')::uuid,reaction,true);
  result:=jsonb_build_object('schema_version',1,'answered',answered,'silent',true,'reacted',true);
 ELSIF permit->'request_source_manifest' ? 'personal_group' AND a.task_id IS NULL AND batch IS NULL
    AND txt ~ '^[[:space:]（(]*[Pp][Aa][Ss][Ss][[:space:]）。.)]*$' THEN
  result:=jsonb_build_object('schema_version',1,'answered',answered,'silent',true,'pass',true);
 ELSIF quiet THEN
  result:=jsonb_build_object('schema_version',1,'answered',answered,'silent',true,'policy','on_completion','items',batch->'items');
 ELSE
 UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id,file_share,wave_epoch)
 VALUES(a.tenant_id,room,n,'bot',(permit#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),
 txt,'published',f.id,f.originating_run_id,src,attachment,CASE WHEN a.task_id IS NULL THEN (permit#>>'{request_source_manifest,epoch}')::bigint END) RETURNING * INTO msg;
 v:=app.visible(msg,'message.published');
 result:=jsonb_build_object('schema_version',1,'answered',answered,'message_id',msg.id,'room_seq',n,'visible_seq',v,'message_revision',msg.message_revision)||CASE WHEN attachment IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('file_share',attachment) END;
 IF batch IS NOT NULL THEN result:=result||jsonb_build_object('items',batch->'items'); END IF;
 INSERT INTO app.publications(tenant_id,room_id,message_id,effect_id,model_id,stream_key,permit,receipts)
 VALUES(a.tenant_id,room,msg.id,f.id,m.id,f.operation_key,permit||jsonb_build_object('publication_effect_id',f.id,
 'initiating_request_id',req,'model_request_id',req),result);
 END IF;
 PERFORM app.open_action_plan((item->>'task_id')::uuid) FROM jsonb_array_elements(batch->'items') item
  WHERE item->>'status'='accepted';
 UPDATE run.effects SET state='succeeded',dispatch_owner=NULL,dispatch_until=NULL,receipt=result,revision=revision+1
 WHERE id=f.id AND state='dispatching' AND dispatch_owner=worker AND dispatch_generation=1
 AND revision=expected+1 AND dispatch_until>clock_timestamp() AND cancel_requested_at IS NULL;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 IF permit->'request_source_manifest' ? 'personal_group' AND a.task_id IS NULL THEN
  PERFORM app.advance_group(room,a.root_id,CASE WHEN result ? 'message_id' THEN 'published' WHEN result ? 'pass' THEN 'pass' WHEN result ? 'reacted' THEN 'reaction' ELSE 'accepted' END);
 END IF;
 IF change_id IS NOT NULL THEN
  UPDATE app.dm_inputs i SET action_id=e.id FROM run.events e WHERE e.kind='requirements_changed'
   AND e.source='task' AND e.tenant_id=i.tenant_id AND i.source_id=change_id AND e.dedupe_key=change_id::text;
 END IF;
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION app.deliver_child(t run.tasks,e run.events,worker uuid) RETURNS void
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs; m run.effects; c run.tasks; txt text; args jsonb; d text; proof jsonb; f uuid;
BEGIN
 SELECT * INTO STRICT c FROM run.tasks WHERE id=(e.payload->>'child')::uuid AND parent_id=t.id AND state='succeeded'
  AND checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' AND authority_ref=t.authority_ref;
 SELECT * INTO STRICT a FROM run.runs WHERE id=(e.payload->>'run')::uuid AND task_id=c.id AND mode='work' AND state='succeeded';
 SELECT * INTO STRICT m FROM run.effects WHERE originating_run_id=a.id AND kind='model' AND state='succeeded';
 SELECT body#>>'{message,content}' INTO STRICT txt FROM run.history_entries
  WHERE run_id=a.id AND entry_kind='model_response' AND request_id=m.request_id AND body->>'state'='completed';
 IF t.checkpoint ? 'parts' THEN
  txt:=app.part_output(t);
  IF txt IS NULL OR octet_length(txt)>32768 THEN
   PERFORM run.attend(t,'verification_required'); RETURN;
  END IF;
 END IF;
 args:=jsonb_build_object('schema_version',1,'model',m.id,'call',jsonb_build_object('Name','SendMessage',
   'Arguments',jsonb_build_object('body',txt)::text,'ID','original'));
 d:=encode(sha256(convert_to(args::text,'UTF8')),'hex');
 INSERT INTO run.effects(tenant_id,executor,kind,operation_key,intent_hash,root_id,session_id,request_id,call_id,
  originating_run_id,action,tool_name,tool_version,args_ref,args_hash,replay_policy)
 VALUES(m.tenant_id,'product','tool','send/'||m.request_id||'/original',d,m.root_id,m.session_id,
 m.request_id,'original',a.id,'SendMessage','SendMessage','1',args,d,'query') RETURNING id INTO f;
 proof:=app.publish(a,m.request_id,'original',txt,worker,1);
 IF proof->>'message_id' IS NULL THEN RAISE check_violation; END IF;
 SELECT jsonb_agg(jsonb_build_object('op','update','step_id',x->'step_id','changes',
    jsonb_build_object('status','completed','evidence_refs',jsonb_build_array(jsonb_build_object('kind','delivery','id',f)))))
   INTO args FROM jsonb_array_elements(t.checkpoint#>'{plan,steps}') x JOIN app.grants g
    ON g.id=(t.authority_ref->>'grant')::uuid AND g.constraints->'proofs'->(x->>'step_id')->>'kind'='delivery';
 IF args IS NOT NULL THEN
  PERFORM run.apply_task_plan(t,jsonb_build_object('task_id',t.id,'schema_version',1,'expected_task_revision',t.revision,
   'expected_plan_revision',t.checkpoint#>'{plan,revision}','operations',args),false);
 END IF;
 UPDATE run.tasks SET state='succeeded',result_refs=jsonb_build_array(f),revision=revision+1 WHERE id=t.id;
END $$;

CREATE OR REPLACE FUNCTION run.admit_child(ev uuid,worker uuid,gen bigint,account text)
 RETURNS TABLE(rid uuid,root uuid,run_gen bigint,sid uuid,head bigint,room text,src text,requirements bigint)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; t run.tasks; c run.tasks; r run.root_scopes; s run.sessions; data jsonb; expiry timestamptz;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test' OR NOT run.schema_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen
  AND claim_until>clock_timestamp() AND consumer='runtime' AND (source='child_done' OR
   source='dm' AND kind='task_resume' AND payload @> '{"child":true}');
 SELECT * INTO STRICT t FROM run.tasks WHERE id=e.task_id AND kind='work' AND checkpoint @> '{"worker":true}'
   AND root_id=e.root_id AND owner_bot_id=e.bot_id;
 t:=app.lock_task_control(t);
 SELECT * INTO STRICT r FROM run.root_scopes WHERE id=e.root_id;
 PERFORM FROM run.events WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen
  AND claim_until>clock_timestamp() FOR UPDATE;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 root:=t.root_id;room:=t.authority_ref->>'room';src:=t.goal->>'source';requirements:=(t.checkpoint->>'constraint_revision')::bigint;
 run_gen:=0;sid:=t.session_id;head:=0;
 IF t.state NOT IN ('ready','running') OR t.cancel_epoch<>0 OR t.deadline<=clock_timestamp() OR r.state<>'active'
  OR r.cancel_epoch<>0 OR NOT app.work_allowed(root) OR t.authority_ref->>'account' IS DISTINCT FROM account
  OR NOT EXISTS(SELECT FROM app.occurrences o JOIN app.automations rule ON rule.id=o.automation_id
   WHERE o.root_id=t.root_id AND o.event_id=r.origin_event_id AND o.status='accepted'
   AND t.checkpoint->>'rule'=rule.id::text AND o.definition_version=rule.definition_version
   AND rule.state='active' AND rule.definition->>'Mode'='auto' AND rule.expires_at>clock_timestamp())
  AND NOT EXISTS(SELECT FROM run.effects f WHERE f.root_id=t.root_id AND f.action='SendMessage' AND f.state='succeeded'
    AND f.args_ref#>>'{call,Name}'='TaskAction' AND (f.receipt ? 'message_id' OR f.receipt @> '{"silent":true,"policy":"on_completion"}')
    AND EXISTS(SELECT FROM jsonb_array_elements(f.receipt->'items') i WHERE i->>'task_id'=t.id::text AND i->>'status'='accepted'))
 THEN
  UPDATE run.events SET state='dead',last_error='worker_scope_changed',claim_owner=NULL,claim_until=NULL WHERE id=ev;
  RETURN NEXT;RETURN;
 END IF;
 PERFORM app.dm_manifest(root,t.session_id,NULL);
 IF t.pause_requested_at IS NOT NULL OR app.pending_input(t) OR e.source='dm' AND (
   (SELECT draining FROM run.worker_gate FOR SHARE) OR NOT app.child_capacity(t)) THEN
  UPDATE run.events SET state='ready',claim_owner=NULL,claim_until=NULL,available_at=clock_timestamp()+interval '1 second' WHERE id=ev;
  RETURN NEXT;RETURN;
 END IF;
 IF e.source='child_done' THEN
  -- 早到的完成回执先消费。根锁内最后一个收齐时只发一次。
  IF t.checkpoint ? 'parts' AND (EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id AND state IN ('running','waiting','ready'))
    OR EXISTS(SELECT FROM run.events WHERE task_id=t.id AND source='child_done' AND id<>ev AND state IN ('ready','claimed'))) THEN
   NULL;
  ELSIF e.payload->>'state'='succeeded' AND (e.payload->>'revision')::bigint=requirements
    AND NOT EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id AND state<>'succeeded') THEN
   PERFORM app.deliver_child(t,e,worker);
   UPDATE run.root_scopes SET state='closed',revision=revision+1 WHERE id=t.root_id AND state='active'
    AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=t.root_id AND state IN ('waiting','running','ready'));
  ELSE
   UPDATE run.tasks SET state='failed',revision=revision+1 WHERE id=t.id AND state='running';
  END IF;
 ELSE
  IF t.checkpoint ? 'parts' THEN
   SELECT * INTO c FROM run.tasks WHERE parent_id=t.id AND root_id=t.root_id AND id=(e.payload->>'assignment')::uuid
    AND spawn_key=e.dedupe_key AND state='ready' AND kind='child' AND authority_ref=t.authority_ref
    AND checkpoint->'part'=e.payload->'part' AND checkpoint->'parts'=t.checkpoint->'parts'
    AND checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' AND cancel_epoch=0 AND deadline>clock_timestamp()
    AND pause_requested_at IS NULL FOR UPDATE;
   IF NOT FOUND OR t.wait_generation<>(e.payload->>'generation')::bigint THEN
    UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='assignment_changed' WHERE id=ev;
    RETURN NEXT; RETURN;
   END IF;
   -- 事件可能被不同进程先后领走。后面的分项不得越过尚在准入的前项。
   IF EXISTS(SELECT FROM run.tasks earlier WHERE earlier.parent_id=t.id AND earlier.state='ready'
      AND earlier.first_run_id IS NULL AND (earlier.checkpoint->>'part')::int<(c.checkpoint->>'part')::int) THEN
    UPDATE run.events SET state='ready',claim_owner=NULL,claim_until=NULL,available_at=clock_timestamp()+interval '50 milliseconds' WHERE id=ev;
    RETURN NEXT; RETURN;
   END IF;
   IF EXISTS(SELECT FROM run.effects WHERE root_id=t.root_id AND state IN ('unknown','pending')) THEN
    PERFORM run.attend(t,'verification_required');
    UPDATE run.events SET state='ready',claim_owner=NULL,claim_until=NULL,available_at=clock_timestamp()+interval '1 second' WHERE id=ev;
    RETURN NEXT; RETURN;
   END IF;
  ELSIF t.state<>'ready' OR t.wait_generation<>(e.payload->>'generation')::bigint
    OR EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id AND state<>'ready')
    OR EXISTS(SELECT FROM run.effects WHERE root_id=t.root_id AND state IN ('unknown','dispatching','pending'))
   THEN RAISE SQLSTATE 'HS003'; END IF;
  expiry:=least(t.deadline,clock_timestamp()+interval '15 seconds');
  rid:=uuidv7();
  SELECT coalesce(max(claim_generation),0)+1 INTO run_gen FROM run.runs WHERE root_id=t.root_id;
  IF NOT t.checkpoint ? 'parts' THEN
   SELECT * INTO c FROM run.tasks WHERE parent_id=t.id AND kind='child' AND state='ready' AND first_run_id IS NOT NULL
    AND authority_ref=t.authority_ref AND checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' FOR UPDATE;
  END IF;
  IF c.id IS NOT NULL THEN
   IF c.first_run_id IS NULL THEN
    UPDATE run.root_scopes SET children_started=children_started+1 WHERE id=t.root_id
      AND children_started<least(8,max_children,children_created);
    IF NOT FOUND THEN RAISE SQLSTATE 'HS005'; END IF;
    UPDATE run.tasks SET first_run_id=rid,first_started_at=clock_timestamp() WHERE id=c.id AND first_run_id IS NULL;
    IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
   END IF;
   UPDATE run.sessions SET writer_owner=rid,writer_until=expiry,writer_epoch=writer_epoch+1
    WHERE id=c.session_id AND writer_owner IS NULL AND scope_ref->>'task'=c.id::text RETURNING * INTO STRICT s;
   sid:=s.id;
   UPDATE run.tasks SET state='running',wait_spec=NULL,revision=revision+1 WHERE id=c.id;
  ELSE
  IF EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id) THEN RAISE SQLSTATE 'HS003'; END IF;
  c.id:=uuidv7();
  INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,kind,config_version,scope_ref,writer_epoch,writer_owner,writer_until)
   SELECT tenant_id,tenant_id,bot_id,'child',config_version,jsonb_build_object('schema_version',1,'purpose','work',
     'root',t.root_id,'task',c.id),1,rid,expiry FROM run.sessions WHERE id=t.session_id RETURNING * INTO STRICT s;
  sid:=s.id;
  UPDATE run.root_scopes SET children_started=children_started+1 WHERE id=t.root_id AND children_started<least(8,max_children);
  IF NOT FOUND THEN RAISE SQLSTATE 'HS005'; END IF;
  INSERT INTO run.tasks(id,tenant_id,root_id,parent_id,owner_bot_tenant_id,owner_bot_id,session_id,kind,goal,constraints,
   authority_ref,state,checkpoint,request_hash,deadline,first_run_id,first_started_at,spawn_key)
  VALUES(c.id,t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,sid,'child',t.goal,t.constraints,t.authority_ref,
   'running',t.checkpoint-'plan',t.request_hash,t.deadline,rid,clock_timestamp(),e.dedupe_key) RETURNING * INTO c;
  END IF;
  INSERT INTO run.runs(id,tenant_id,root_id,session_id,mode,event_refs,claim_owner,claim_generation,claim_until,
   session_writer_epoch,root_cancel_epoch,checkpoint,task_id,foreground)
  VALUES(rid,t.tenant_id,t.root_id,sid,'work',ARRAY[ev],worker,run_gen,expiry,s.writer_epoch,r.cancel_epoch,'{"schema_version":1}',c.id,false);
  UPDATE run.tasks SET state='running',wait_spec=NULL,revision=revision+1 WHERE id=t.id AND state='ready';
  data:=jsonb_build_object('kind','user_input','input',src,'mode','direct','message',jsonb_build_object('role','user','content',src));
  IF s.next_seq=1 THEN head:=run.write_fact(s,rid,t.root_id,ev,'input/'||src,data);
  ELSE head:=s.next_seq; END IF;
 END IF;
 UPDATE run.events SET state='done',claim_owner=NULL,claim_until=NULL,revision=revision+1 WHERE id=ev;
 RETURN NEXT;
END $$;

SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.reap_child() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs; c run.tasks; t run.tasks;
BEGIN
 FOR a IN SELECT * FROM run.runs WHERE mode='work' AND state='active' AND claim_until<=clock_timestamp()
  ORDER BY claim_until LIMIT 8 LOOP
  PERFORM FROM run.root_scopes WHERE id=a.root_id FOR UPDATE SKIP LOCKED;
  IF NOT FOUND THEN CONTINUE; END IF;
  SELECT * INTO c FROM run.tasks WHERE id=a.task_id FOR UPDATE;
  SELECT * INTO t FROM run.tasks WHERE id=c.parent_id FOR UPDATE;
  UPDATE run.runs SET state='yielded',ended_at=clock_timestamp(),revision=revision+1
   WHERE id=a.id AND state='active' AND claim_until<=clock_timestamp();
  IF NOT FOUND THEN CONTINUE; END IF;
  UPDATE run.sessions SET writer_owner=NULL,writer_until=NULL,revision=revision+1 WHERE id=c.session_id AND writer_owner=a.id;
  IF c.state<>'running' OR t.state<>'running' THEN CONTINUE; END IF;
  IF NOT EXISTS(SELECT FROM run.effects WHERE task_id=c.id) AND c.deadline>clock_timestamp()
    AND c.checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' AND app.work_allowed(t.root_id)
    AND a.id=c.first_run_id THEN
   UPDATE run.tasks SET state='ready',revision=revision+1,wait_spec=jsonb_build_object('type','attention','reason','queued',
    'help_key',id||'/reentry','deadline',deadline) WHERE id=c.id OR (id=t.id AND NOT t.checkpoint ? 'parts');
   UPDATE run.events SET state='ready',revision=revision+1,available_at=clock_timestamp() WHERE id=a.event_refs[1] AND state='done';
  ELSE
   UPDATE run.effects SET state='unknown',dispatch_until=NULL,dispatch_owner=NULL,revision=revision+1,
    next_check_at=clock_timestamp() WHERE originating_run_id=a.id AND state='dispatching';
   PERFORM run.attend(c,'verification_required');
   PERFORM run.attend(t,'verification_required');
  END IF;
 END LOOP;
END $$;

SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
