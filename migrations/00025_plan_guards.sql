-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
-- Public labels come from the authorized task policy or the user's own
-- original request. An arbitrary title from tool output is not a disclosure grant.
CREATE FUNCTION app.plan_title(t run.tasks,proof jsonb) RETURNS text LANGUAGE sql IMMUTABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE WHEN proof->>'kind'='delivery' AND (t.checkpoint->>'constraint_revision')::bigint>1
 THEN coalesce(proof->>'updated_title',proof->>'title') ELSE proof->>'title' END
$$;

CREATE OR REPLACE FUNCTION app.plan_proof(t run.tasks,step jsonb) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE ref jsonb:=step#>'{evidence_refs,0}'; proof jsonb; f run.effects;
BEGIN
 SELECT constraints->'proofs'->(step->>'step_id') INTO proof FROM app.grants WHERE id=(t.authority_ref->>'grant')::uuid
 AND revision=(t.authority_ref->>'revision')::bigint AND revoked_at IS NULL AND expires_at>clock_timestamp();
 IF jsonb_typeof(step->'evidence_refs') IS DISTINCT FROM 'array' THEN RAISE check_violation; END IF;
 IF step ?| ARRAY['completed_units','total_units','unit'] THEN RAISE EXCEPTION 'invalid_progress_count' USING ERRCODE='HP004'; END IF;
 IF step->>'status'<>'completed' THEN
  IF coalesce(step->'evidence_refs','[]')<>'[]' THEN RAISE check_violation; END IF;
  IF step->>'title' IS DISTINCT FROM app.plan_title(t,proof)
     AND NOT EXISTS(SELECT FROM app.messages WHERE id=(t.goal->>'source')::uuid AND state='published'
      AND sender_id=(t.authority_ref->>'owner')::uuid AND strpos(body,step->>'title')>0)
  THEN RAISE SQLSTATE 'HP009'; END IF;
  RETURN NULL;
 END IF;
 IF app.plan_title(t,proof) IS DISTINCT FROM step->>'title' OR jsonb_array_length(step->'evidence_refs') IS DISTINCT FROM 1
 OR ref->>'kind' IS DISTINCT FROM proof->>'kind' THEN RAISE SQLSTATE 'HP003'; END IF;
 IF ref='{"kind":"input"}' AND EXISTS(SELECT FROM run.history_entries h WHERE session_id=t.session_id AND root_id=t.root_id
 AND h.entry_key='input/'||(t.goal->>'source') AND h.redacted_at IS NULL
 AND encode(sha256(convert_to(h.body#>>'{message,content}','UTF8')),'hex')=t.goal->>'digest') THEN RETURN 'observed'; END IF;
 IF ref->>'kind' IN ('tool','delivery') AND ref-ARRAY['kind','id']='{}' AND pg_input_is_valid(ref->>'id','uuid') THEN
  SELECT * INTO f FROM run.effects WHERE id=(ref->>'id')::uuid AND task_id=t.id AND state='succeeded' AND kind='tool';
  IF FOUND AND ((ref->>'kind'='tool' AND f.tool_name='multiply_integers' AND f.receipt ? 'product'
    AND f.continuation_state->'constraint_revision'=t.checkpoint->'constraint_revision')
   OR (ref->>'kind'='delivery' AND f.action='SendMessage' AND EXISTS(SELECT FROM app.publications WHERE effect_id=f.id)))
  THEN RETURN 'observed'; END IF;
 END IF;
 RAISE SQLSTATE 'HP003';
END $$;

CREATE OR REPLACE FUNCTION app.advance_plan() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; ops jsonb; kind text; sid text; targets jsonb;
BEGIN
 SELECT * INTO t FROM run.tasks WHERE id=NEW.task_id AND checkpoint ? 'plan' AND pause_requested_at IS NULL
 AND state IN ('running','waiting') AND deadline>clock_timestamp() FOR UPDATE;
 IF NOT FOUND OR NOT app.plan_allowed(t.root_id) OR app.pending_input(t) THEN RETURN NEW; END IF;
 SELECT constraints->'proofs' INTO targets FROM app.grants WHERE id=(t.authority_ref->>'grant')::uuid;
 kind:=CASE WHEN NEW.action='SendMessage' THEN 'delivery' ELSE 'tool' END;
 IF kind='tool' AND NEW.continuation_state->'constraint_revision' IS DISTINCT FROM t.checkpoint->'constraint_revision' THEN RETURN NEW; END IF;
 SELECT jsonb_agg(jsonb_build_object('op','update','step_id',x->'step_id','changes',
 jsonb_build_object('status','completed','evidence_refs',jsonb_build_array(jsonb_build_object('kind',kind,'id',NEW.id)))))
 INTO ops FROM jsonb_array_elements(t.checkpoint#>'{plan,steps}') x WHERE targets->(x->>'step_id')->>'kind'=kind
 AND app.plan_title(t,targets->(x->>'step_id'))=x->>'title' AND x->>'status' IN ('pending','in_progress','blocked');
 IF ops IS NOT NULL THEN
  PERFORM run.apply_task_plan(t,jsonb_build_object('task_id',t.id,'schema_version',1,'expected_task_revision',t.revision,
  'expected_plan_revision',t.checkpoint#>'{plan,revision}','operations',ops),false);
 END IF;
 RETURN NEW;
END $$;


CREATE OR REPLACE FUNCTION app.task_public(t run.tasks) RETURNS jsonb LANGUAGE sql STABLE
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 WITH plan AS (SELECT t.checkpoint->'plan' AS p), steps AS (
 SELECT x,n FROM plan,jsonb_array_elements(p->'steps') WITH ORDINALITY v(x,n))
 SELECT jsonb_strip_nulls(jsonb_build_object('version',1,'task_id',t.id,'source_id',t.goal->'source',
 'task_state',t.state,'task_revision',t.revision,'plan_revision',p->'revision','adjusted',p->'adjusted',
 'task_updated_at',t.updated_at,'plan_updated_at',p->'updated_at','paused',t.pause_requested_at IS NOT NULL,
 'pause_revision',t.checkpoint->'pause_revision','current_steps',(SELECT coalesce(jsonb_agg(x->'step_id' ORDER BY n),'[]') FROM steps WHERE x->>'status' IN ('in_progress','blocked')),
 'observed_run_state',(SELECT state FROM run.runs WHERE task_id=t.id ORDER BY id DESC LIMIT 1),
 'waiting_reason',CASE WHEN t.state='waiting' THEN coalesce(t.wait_spec->>'reason','external_result') END,
 'approval_id',CASE WHEN t.state='waiting' THEN t.wait_spec->'approval' END,
 'completed_steps',(SELECT count(*) FROM steps WHERE x->>'status'='completed'),
 'total_steps',(SELECT count(*) FROM steps),'steps',coalesce((SELECT jsonb_agg((x-'evidence_refs')||jsonb_build_object('evidence_refs',
   CASE WHEN x->>'status'='completed' THEN jsonb_build_array(CASE WHEN x#>>'{evidence_refs,0,kind}'='input'
      THEN 'source' ELSE 'verified:'||encode(sha256(uuid_send(t.id)||convert_to(x#>>'{evidence_refs,0,id}','UTF8')),'hex') END)
   ELSE '[]'::jsonb END) ORDER BY n) FROM steps),'[]'),
 'actual_cost_micro',(SELECT sum(consumed_amount) FROM app.reservations WHERE root_id=t.root_id AND state='settled'),
 'cost_unit','development')) FROM plan
$$;


CREATE OR REPLACE FUNCTION app.task_feed(token bytea,tid uuid,marker text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); t run.tasks; s app.visible_streams; who bytea;
 n bigint; high bigint; rows jsonb;
BEGIN
 SELECT x.* INTO STRICT t FROM run.tasks x JOIN app.messages m ON m.id=(x.goal->>'source')::uuid
 JOIN app.rooms r ON r.id=m.room_id AND r.id=(x.authority_ref->>'room')::uuid
 JOIN app.room_members h ON h.room_id=r.id AND h.user_id=g.principal_id
 JOIN app.bots b ON b.id=x.owner_bot_id AND b.default_dm_id=r.id
 WHERE x.id=tid AND x.tenant_id=g.tenant_id AND x.checkpoint ? 'plan' AND x.authority_ref->>'owner'=g.principal_id::text
 AND m.sender_id=g.principal_id AND m.state='published' AND m.seq>=h.joined_seq AND m.message_revision=(x.goal->>'revision')::bigint
 AND encode(sha256(convert_to(m.body,'UTF8')),'hex')=x.goal->>'digest'
 AND r.state='active' AND r.owner_user_id=g.principal_id AND h.state='active' AND b.state='active'
 AND g.revision=(x.authority_ref->>'revision')::bigint AND g.id=(x.authority_ref->>'grant')::uuid AND 'task.plan'=ANY(g.actions)
 AND r.revision=(x.authority_ref->>'audience')::bigint AND b.config_version=(x.authority_ref->>'config')::bigint
 AND NOT EXISTS (SELECT FROM jsonb_array_elements(x.constraints) c WHERE NOT EXISTS(
  SELECT FROM app.messages original WHERE original.id=(c->>'source')::uuid AND original.room_id=r.id
  AND original.sender_id=g.principal_id AND original.state='published' AND original.seq>=h.joined_seq
  AND original.message_revision=(c->>'revision')::bigint AND encode(sha256(convert_to(original.body,'UTF8')),'hex')=c->>'digest'));
 SELECT * INTO STRICT s FROM app.visible_streams WHERE tenant_id=t.tenant_id AND kind='task' AND resource_id=tid;
 high:=s.next_seq-1; who:=sha256(token||uuid_send(g.id)||int8send(g.revision));
 IF marker IS NULL THEN
  RETURN app.task_public(t)||jsonb_build_object('as_of',statement_timestamp(),'progress_cursor',app.dm_cursor(s,who,high),'visible_seq',high);
 END IF;
 IF marker !~ '^[0-9]{1,18}\.[0-9]{1,18}\.[a-f0-9]{64}$' THEN RAISE SQLSTATE 'HS010'; END IF;
 n:=split_part(marker,'.',1)::bigint;
 IF n>high OR marker IS DISTINCT FROM app.dm_cursor(s,who,n) THEN RAISE SQLSTATE 'HS010'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',app.dm_cursor(s,who,x.seq),'seq',x.seq,'event',x.event_type,
 'data',x.payload) ORDER BY x.seq),'[]') INTO rows FROM (SELECT e.* FROM app.visible_events e
 WHERE tenant_id=t.tenant_id AND stream_kind='task' AND stream_id=tid AND seq>n AND seq<=high AND redacted_at IS NULL
 ORDER BY seq LIMIT 4) x;
 IF jsonb_array_length(rows)<>least(4,high-n) THEN RAISE SQLSTATE 'HS010'; END IF;
 RETURN jsonb_build_object('events',rows,'high',high);
END $$;

-- Only the immutable change event in this session may invalidate the old
-- request. Keep the original operation, require an explicit new decision,
-- and never lengthen its window. No model or external call in this transaction.
CREATE FUNCTION app.review_plan_change(sid uuid,src text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; g app.grants; f run.effects; p app.approvals; fresh uuid; ops jsonb;
BEGIN
 SELECT x.* INTO t FROM run.events e JOIN run.tasks x ON x.id=e.task_id
 WHERE e.source='task' AND e.kind='requirements_changed' AND e.dedupe_key=src
 AND x.session_id=sid AND x.checkpoint ? 'plan' AND e.payload->'revision'=x.checkpoint->'constraint_revision'
 AND x.state IN ('waiting','ready') AND x.cancel_epoch=0 AND x.deadline>clock_timestamp() FOR UPDATE OF x;
 IF NOT FOUND OR NOT app.plan_allowed(t.root_id) THEN RETURN; END IF;
 SELECT * INTO STRICT g FROM app.grants WHERE id=(t.authority_ref->>'grant')::uuid AND tenant_id=t.tenant_id
 AND revision=(t.authority_ref->>'revision')::bigint AND revoked_at IS NULL AND expires_at>clock_timestamp() FOR SHARE;
 IF t.wait_spec ? 'approval' THEN
  SELECT * INTO f FROM run.effects WHERE id=(t.wait_spec->>'effect')::uuid AND task_id=t.id AND state='prepared'
   AND dispatch_generation=0 AND current_approval_id=(t.wait_spec->>'approval')::uuid FOR UPDATE;
  IF FOUND THEN
   SELECT * INTO STRICT p FROM app.approvals WHERE id=f.current_approval_id AND effect_id=f.id FOR UPDATE;
   IF p.state IN ('pending','approved') AND p.consumed_at IS NULL AND p.target_refs->'constraint_revision'<>t.checkpoint->'constraint_revision' THEN
    UPDATE app.approvals SET state='revoked',revision=revision+1 WHERE id=p.id;
    UPDATE run.events SET state='dead',last_error='constraint_stale',claim_owner=NULL,claim_until=NULL,revision=revision+1
      WHERE task_id=t.id AND kind='task_resume' AND dedupe_key=p.id::text AND state IN ('ready','claimed','parked');
    fresh:=app.request_approval(t,f,g,p.request_generation+1);
    UPDATE app.approvals SET expires_at=least(expires_at,p.expires_at) WHERE id=fresh;
    UPDATE run.tasks SET state='waiting',wait_spec=jsonb_set(wait_spec,'{approval}',to_jsonb(fresh)),
     wait_generation=wait_generation+1,revision=revision+1,updated_at=clock_timestamp(),next_check_at=deadline
     WHERE id=t.id RETURNING * INTO t;
   END IF;
  END IF;
 END IF;
 IF t.pause_requested_at IS NOT NULL OR app.pending_input(t) THEN RETURN; END IF;
 SELECT jsonb_agg(jsonb_build_object('op','update','step_id',x->'step_id','changes',
  jsonb_build_object('title',app.plan_title(t,proof)))) INTO ops
 FROM jsonb_array_elements(t.checkpoint#>'{plan,steps}') x
 JOIN jsonb_each(g.constraints->'proofs') v(k,proof) ON k=x->>'step_id'
 WHERE proof->>'kind'='delivery' AND proof ? 'updated_title' AND app.plan_title(t,proof)<>x->>'title'
 AND x->>'status' IN ('pending','blocked','in_progress');
 IF ops IS NOT NULL THEN
  PERFORM run.apply_task_plan(t,jsonb_build_object('schema_version',1,'task_id',t.id,'expected_task_revision',t.revision,
   'expected_plan_revision',t.checkpoint#>'{plan,revision}','reason','requirements_changed','operations',ops),false);
 END IF;
END $$;
GRANT EXECUTE ON FUNCTION app.review_plan_change(uuid,text) TO hisuda_execution;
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
 IF a.task_id IS NULL AND receipt ? 'message_id' THEN PERFORM app.review_plan_change(s.id,input); END IF;
 RETURN receipt;
END $$;

CREATE OR REPLACE FUNCTION run.apply_task_plan(t run.tasks,cmd jsonb,initial boolean) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE old jsonb:=t.checkpoint->'plan'; items jsonb:=coalesce(old->'steps','[]'); start_items jsonb:=items;
 retired jsonb:=coalesce(old->'retired_step_ids','[]'); current_revision bigint:=coalesce((old->>'revision')::bigint,0);
 op jsonb; tag text; sid text; anchor text; step jsonb; prior jsonb; changes jsonb; idx int; pos int; proof text;
 changed jsonb:='[]'; structural boolean:=false; applied boolean; ts timestamptz:=clock_timestamp(); plan jsonb; event_seq bigint;
BEGIN
 IF cmd->'schema_version' IS DISTINCT FROM '1' OR NOT (cmd ?& ARRAY['task_id','operations','expected_task_revision','expected_plan_revision'])
 OR cmd-ARRAY['schema_version','task_id','operations','expected_task_revision','expected_plan_revision','reason']<>'{}'
 OR jsonb_typeof(cmd->'operations') IS DISTINCT FROM 'array' OR jsonb_array_length(cmd->'operations')<1
 OR cmd->>'task_id' IS DISTINCT FROM (CASE WHEN NOT initial THEN t.id::text END)
 OR length(cmd->>'reason')>256 OR (cmd ? 'reason' AND jsonb_typeof(cmd->'reason')<>'string') THEN RAISE check_violation; END IF;
 IF jsonb_array_length(cmd->'operations')>128 OR octet_length(cmd::text)>65536 THEN RAISE SQLSTATE 'HP005'; END IF;
 IF cmd->>'reason' ~* '[[:cntrl:]]|https?://|sk-|password|secret|token|密码|验证码|密钥|内部推理' THEN RAISE SQLSTATE 'HP009'; END IF;
 IF cmd->'expected_task_revision' IS DISTINCT FROM to_jsonb(CASE WHEN initial THEN 0 ELSE t.revision END) THEN RAISE SQLSTATE 'HP001'; END IF;
 IF cmd->'expected_plan_revision' IS DISTINCT FROM to_jsonb(current_revision) THEN RAISE SQLSTATE 'HP002'; END IF;
 IF t.cancel_epoch<>0 THEN RAISE SQLSTATE 'HP010'; END IF;
 IF t.pause_requested_at IS NOT NULL THEN RAISE SQLSTATE 'HP011'; END IF;
 IF t.state NOT IN ('running','waiting','ready') THEN RAISE SQLSTATE 'HP012'; END IF;
 IF t.deadline<=ts
  OR NOT app.plan_allowed(t.root_id) THEN RAISE insufficient_privilege; END IF;
 IF app.pending_input(t) THEN RAISE SQLSTATE 'HP006'; END IF;
 FOR op IN SELECT * FROM jsonb_array_elements(cmd->'operations') LOOP
  tag:=op->>'op'; anchor:=op->>'after_step_id';
  sid:=CASE WHEN tag='insert' THEN op#>>'{step,step_id}' ELSE op->>'step_id' END;
  IF (tag<>'insert' AND jsonb_typeof(op->'step_id') IS DISTINCT FROM 'string') OR sid IS NULL OR sid !~ '^[a-zA-Z0-9_-]{1,64}$' OR jsonb_typeof(op)<>'object' OR
    (tag='insert' AND op-ARRAY['op','step','after_step_id']<>'{}') OR
    (tag='update' AND op-ARRAY['op','step_id','changes']<>'{}') OR
    (tag='move' AND op-ARRAY['op','step_id','after_step_id']<>'{}') OR
    (tag='remove' AND op-ARRAY['op','step_id']<>'{}') THEN RAISE check_violation; END IF;
  SELECT (n-1)::int,x INTO idx,prior FROM jsonb_array_elements(items) WITH ORDINALITY v(x,n) WHERE x->>'step_id'=sid;
  IF tag='insert' THEN
   IF idx IS NOT NULL OR retired ? sid THEN RAISE SQLSTATE 'HP007'; END IF;
   step:=op->'step';
  ELSIF idx IS NULL THEN RAISE SQLSTATE 'HP008';
  ELSIF tag='update' THEN
   changes:=op->'changes';
   IF jsonb_typeof(changes) IS DISTINCT FROM 'object' OR changes='{}' OR changes ? 'step_id' THEN RAISE check_violation; END IF;
   step:=(prior-ARRAY['updated_at','verification_level'])||changes;
   structural:=structural OR prior->>'title' IS DISTINCT FROM step->>'title'
    OR (prior->>'status'='completed' AND step->>'status'<>'completed');
  ELSIF tag='move' THEN step:=prior; items:=items-idx;
  ELSIF tag='remove' THEN items:=items-idx; retired:=retired||to_jsonb(sid);
  ELSE RAISE check_violation; END IF;
  IF tag IN ('insert','update') THEN
   IF step-ARRAY['step_id','title','status','evidence_refs','completed_units','total_units','unit']<>'{}'
    OR jsonb_typeof(step->'step_id') IS DISTINCT FROM 'string' OR jsonb_typeof(step->'title') IS DISTINCT FROM 'string'
    OR length(btrim(step->>'title')) NOT BETWEEN 1 AND 128 OR length(step->>'title')>128
    OR step->>'title' ~* '[[:cntrl:]]|https?://|sk-|password|secret|token|密码|验证码|密钥|内部推理'
    OR coalesce(step->>'status','') NOT IN ('pending','in_progress','completed','blocked','failed','cancelled','skipped')
    THEN RAISE check_violation; END IF;
   step:=jsonb_build_object('evidence_refs','[]'::jsonb)||step;
   proof:=app.plan_proof(t,step);
   step:=step||jsonb_build_object('verification_level',proof);
   IF tag='update' AND prior-'updated_at'=step THEN CONTINUE; END IF;
   step:=step||jsonb_build_object('updated_at',ts);
   IF tag='update' THEN items:=jsonb_set(items,ARRAY[idx::text],step); END IF;
  END IF;
  IF tag IN ('move','insert') THEN
   IF NOT op ? 'after_step_id' OR jsonb_typeof(op->'after_step_id') NOT IN ('string','null') OR anchor=sid THEN RAISE check_violation; END IF;
   pos:=0;
   IF anchor IS NOT NULL THEN
    SELECT n INTO pos FROM jsonb_array_elements(items) WITH ORDINALITY v(x,n) WHERE x->>'step_id'=anchor;
    IF pos IS NULL THEN RAISE SQLSTATE 'HP008'; END IF;
   END IF;
   IF tag='move' AND pos<>idx THEN step:=step||jsonb_build_object('updated_at',ts); END IF;
   items:=jsonb_insert(items,ARRAY[pos::text],step);
  END IF;
  structural:=structural OR tag<>'update';
  IF NOT changed ? sid THEN changed:=changed||to_jsonb(sid); END IF;
  IF jsonb_array_length(items)>128 OR jsonb_array_length(items)+jsonb_array_length(retired)>512 THEN RAISE SQLSTATE 'HP005'; END IF;
 END LOOP;
 IF structural AND coalesce(btrim(cmd->>'reason'),'')='' THEN RAISE check_violation; END IF;
 applied:=items<>start_items OR retired<>coalesce(old->'retired_step_ids','[]');
 IF applied THEN
  current_revision:=current_revision+1;
  plan:=jsonb_build_object('schema_version',1,'revision',current_revision,'steps',items,'updated_at',ts,
    'retired_step_ids',retired,'adjusted',coalesce((old->>'adjusted')::boolean,false) OR (structural AND current_revision>1));
  UPDATE run.tasks SET checkpoint=jsonb_set(checkpoint,'{plan}',plan),revision=revision+CASE WHEN initial THEN 0 ELSE 1 END,updated_at=ts
   WHERE id=t.id RETURNING * INTO t;
  event_seq:=app.plan_seq(t.id);
 ELSE changed:='[]'; END IF;
 RETURN jsonb_strip_nulls(jsonb_build_object('schema_version',1,'task_id',t.id,'task_revision',t.revision,
 'plan_revision',current_revision,'applied',applied,'replayed',false,'changed_step_ids',changed,
 'completed_steps',(SELECT count(*) FROM jsonb_array_elements(items) x WHERE x->>'status'='completed'),
 'total_steps',jsonb_array_length(items),'task_updated_at',t.updated_at,'plan_updated_at',t.checkpoint#>'{plan,updated_at}',
 'visible_event_ref',event_seq));
END $$;

CREATE OR REPLACE FUNCTION run.update_plan(rid uuid,worker uuid,gen bigint,req uuid,cid text,cmd jsonb)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs; t run.tasks; s run.sessions; f run.effects; h run.history_entries; result jsonb;
 initial boolean; rev bigint; attempt bigint; op text:='tool/'||replace(req::text,'-','')||'/'||cid;
BEGIN
 SELECT * INTO STRICT a FROM run.runs WHERE id=rid AND claim_owner=worker AND claim_generation=gen AND mode='act';
 PERFORM app.dm_manifest(a.root_id,a.session_id,NULL);
 IF NOT app.plan_allowed(a.root_id) THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO f FROM run.effects WHERE tenant_id=a.tenant_id AND root_id=a.root_id AND operation_key=op
  AND session_id=a.session_id AND tool_name='UpdateTaskPlan';
 IF FOUND AND f.state='succeeded' THEN
  IF f.args_ref->'command' IS DISTINCT FROM cmd THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN (f.receipt->'data')||'{"replayed":true}';
 END IF;
 a:=run.fence(rid,worker,gen);
 SELECT * INTO STRICT h FROM run.history_entries WHERE run_id=rid AND session_id=a.session_id AND request_id=req
 AND entry_kind='tool_call' AND call_id=cid AND body#>>'{message,call,Name}'='UpdateTaskPlan' AND redacted_at IS NULL;
 IF (h.body#>>'{message,call,Arguments}')::jsonb IS DISTINCT FROM cmd THEN RAISE SQLSTATE 'HS001'; END IF;
 initial:=a.task_id IS NULL;
 IF initial THEN t:=run.ensure_work(a);
 ELSE SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND state='running' FOR UPDATE;
 END IF;
 rev:=run.prepare_effect(rid,worker,gen,op,req,cid,jsonb_build_object('schema_version',1,'name','UpdateTaskPlan','version','1','command',cmd));
 attempt:=run.begin_attempt(rid,worker,gen,op,rev,'{}');
 IF attempt<1 THEN RAISE SQLSTATE 'HS005'; END IF;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=t.id;
 result:=run.apply_task_plan(t,cmd,initial);
 PERFORM run.observe_effect(rid,worker,gen,op,attempt,rev+1,'succeeded',jsonb_build_object('schema_version',1,'data',result));
 SELECT * INTO STRICT s FROM run.sessions WHERE id=a.session_id;
 PERFORM run.write_fact(s,rid,a.root_id,NULL,'tool_result/'||replace(req::text,'-','')||'/'||cid,
 jsonb_build_object('kind','tool_result','request',replace(req::text,'-',''),'call',cid,
 'message',jsonb_build_object('role','tool','tool_call_id',cid,'content',jsonb_build_object('status','Completed','executed',true,'data',result)::text)));
 RETURN result;
END $$;

SET LOCAL ROLE hisuda_owner;
CREATE OR REPLACE FUNCTION app.manage_task(token bytea,tid uuid,k text,action text,expected bigint,pause bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'task.plan',NULL); t run.tasks; data jsonb; stored jsonb;
BEGIN
 PERFORM app.task_feed(token,tid,NULL);
 IF k IS NULL OR length(k) NOT BETWEEN 1 AND 96 OR action NOT IN ('pause','resume','cancel') THEN RAISE check_violation; END IF;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND tenant_id=g.tenant_id;
 PERFORM FROM app.rooms WHERE id=(t.authority_ref->>'room')::uuid FOR UPDATE;
 PERFORM FROM run.root_scopes WHERE id=t.root_id FOR UPDATE;
 PERFORM app.task_feed(token,tid,NULL);
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid FOR UPDATE;
 data:=jsonb_build_object('schema_version',1,'task',tid,'action',action,'expected_revision',expected,'pause_revision',pause);
 SELECT payload INTO stored FROM run.events WHERE tenant_id=t.tenant_id AND source='task_control' AND dedupe_key=k;
 IF FOUND THEN
  IF stored-ARRAY['revision','scope','outstanding']<>data THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN stored;
 END IF;
 IF t.revision IS DISTINCT FROM expected OR t.state NOT IN ('waiting','ready','running') OR t.deadline<=clock_timestamp()
 OR action='resume' AND (t.pause_requested_at IS NULL OR t.checkpoint->>'pause_revision' IS DISTINCT FROM pause::text)
 OR action='pause' AND t.pause_requested_at IS NOT NULL THEN RAISE SQLSTATE 'HS001'; END IF;
 IF action='cancel' THEN
  UPDATE run.root_scopes SET state='cancelled',cancel_epoch=cancel_epoch+1,revision=revision+1 WHERE id=t.root_id;
  UPDATE run.effects SET cancel_requested_at=clock_timestamp(),revision=revision+1,
   state=CASE WHEN state='prepared' THEN 'cancelled' ELSE state END,
   receipt=CASE WHEN state='prepared' THEN '{"schema_version":1,"proof":"unsent"}'::jsonb ELSE receipt END
   WHERE task_id=t.id AND state IN ('prepared','pending','dispatching','unknown') AND cancel_requested_at IS NULL;
  PERFORM pg_notify('hisuda_stop',t.root_id::text);
  UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='cancelled',revision=revision+1 WHERE task_id=t.id AND state IN ('ready','claimed','parked');
  UPDATE app.approvals SET state='revoked',revision=revision+1 WHERE effect_id IN (SELECT id FROM run.effects WHERE task_id=tid) AND state='pending';
  UPDATE run.tasks SET state='cancelled',cancel_epoch=cancel_epoch+1,pause_requested_at=NULL,revision=revision+1,
   next_check_at=NULL,updated_at=clock_timestamp() WHERE id=tid;
 ELSE
  UPDATE run.tasks SET pause_requested_at=CASE WHEN action='pause' THEN clock_timestamp() END,
   checkpoint=CASE WHEN action='pause' THEN jsonb_set(checkpoint,'{pause_revision}',to_jsonb(revision+1))
    ELSE checkpoint-'pause_revision' END,updated_at=clock_timestamp(),revision=revision+1 WHERE id=tid;
 END IF;
 data:=data||jsonb_build_object('revision',t.revision+1,'scope','subtree','outstanding',
  (SELECT count(*) FROM run.effects WHERE task_id=t.id AND state IN ('dispatching','pending','unknown')));
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,t.root_id,tid,t.tenant_id,t.owner_bot_id,'runtime','task_control',action,k,data,
 encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 PERFORM pg_notify('hisuda_ready','');
 RETURN data;
END $$;

CREATE OR REPLACE FUNCTION app.room_feed(token bytea,room uuid,marker text,seen bigint DEFAULT NULL,after_seq bigint DEFAULT NULL)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); h app.room_members; s app.visible_streams;
 who bytea; n bigint; high bigint; rows jsonb; start_at bigint;
BEGIN
 SELECT m.* INTO STRICT h FROM app.room_members m JOIN app.rooms r ON r.id=m.room_id
 JOIN app.bots b ON b.id=r.dm_bot_id AND b.default_dm_id=r.id
 WHERE r.tenant_id=g.tenant_id AND r.owner_user_id=g.principal_id AND m.user_id=g.principal_id
 AND r.id=room AND m.state='active' AND r.state='active' AND b.state='active' FOR SHARE OF r,b;
 SELECT * INTO STRICT s FROM app.visible_streams WHERE tenant_id=g.tenant_id AND resource_id=room AND kind='room';
 high:=s.next_seq-1;
 who:=sha256(token||uuid_send(h.id)||int8send(h.joined_seq)||int8send(g.revision));
 IF marker IS NOT NULL THEN
  IF marker !~ '^[0-9]{1,18}\.[0-9]{1,18}\.[a-f0-9]{64}$' THEN RAISE SQLSTATE 'HS010'; END IF;
  n:=split_part(marker,'.',1)::bigint;
  IF n>high OR marker IS DISTINCT FROM app.dm_cursor(s,who,n) THEN RAISE SQLSTATE 'HS010'; END IF;
 END IF;
 IF seen IS NOT NULL THEN
  IF n IS NULL OR seen<1 THEN RAISE check_violation; END IF;
  SELECT last_read_seq INTO STRICT start_at FROM app.room_members WHERE id=h.id FOR UPDATE;
  IF seen>start_at THEN
   start_at:=greatest(start_at,h.joined_seq-1);
   IF (SELECT count(*) FROM app.messages m WHERE room_id=room AND m.seq>start_at AND m.seq<=seen
     AND state IN ('published','interrupted','redacted') AND EXISTS(SELECT FROM app.visible_events e
      WHERE e.stream_id=room AND e.event_key=m.id AND e.resource_revision=m.message_revision AND e.seq<=n))
    <>seen-start_at THEN RAISE SQLSTATE 'HS001'; END IF;
   UPDATE app.room_members SET last_read_seq=seen WHERE id=h.id;
  END IF;
  RETURN jsonb_build_object('last_read_seq',greatest(start_at,seen));
 END IF;
 IF n IS NULL OR after_seq IS NOT NULL THEN
  IF after_seq IS NOT NULL AND (n IS DISTINCT FROM high OR after_seq<0) THEN RAISE SQLSTATE 'HS010'; END IF;
  SELECT coalesce(jsonb_agg(app.public_view(x) ORDER BY x.seq),'[]') INTO rows FROM
   (SELECT * FROM app.messages WHERE room_id=room AND seq>=h.joined_seq AND seq>coalesce(after_seq,0) ORDER BY seq LIMIT 64) x;
  RETURN jsonb_build_object('room_id',room,'room_watermark',(SELECT next_message_seq-1 FROM app.rooms WHERE id=room),'messages',rows,'tasks',coalesce((
    SELECT jsonb_object_agg(t.goal->>'source',t.id) FROM run.tasks t JOIN app.messages m ON m.id=(t.goal->>'source')::uuid
    WHERE m.room_id=room AND t.tenant_id=g.tenant_id AND m.seq>=h.joined_seq AND m.seq<=greatest(h.joined_seq-1,coalesce(after_seq,0))+64 AND m.seq>coalesce(after_seq,0) AND m.state='published'
    AND t.checkpoint ? 'plan' AND 'task.plan'=ANY(g.actions) AND t.authority_ref->>'revision'=g.revision::text
    AND t.authority_ref->>'grant'=g.id::text),'{}'),'cursor',app.dm_cursor(s,who,high),'visible_seq',high,'last_read_seq',h.last_read_seq);
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',app.dm_cursor(s,who,x.seq),'seq',x.seq,
 'event',CASE WHEN x.allowed THEN x.event_type ELSE 'cursor' END,
 'data',CASE WHEN x.allowed THEN x.payload ELSE '{}'::jsonb END) ORDER BY x.seq),'[]') INTO rows
 FROM (SELECT e.*,m.seq>=h.joined_seq AND (e.event_type<>'task.link' OR (m.state='published' AND 'task.plan'=ANY(g.actions) AND EXISTS(
 SELECT FROM run.tasks t WHERE t.id=(e.payload->>'task_id')::uuid AND t.tenant_id=g.tenant_id AND t.goal->>'source'=m.id::text
 AND t.authority_ref->>'revision'=g.revision::text AND t.authority_ref->>'grant'=g.id::text))) AND e.redacted_at IS NULL AS allowed FROM app.visible_events e
 JOIN app.messages m ON m.id=e.event_key WHERE e.stream_id=room AND e.seq>n AND e.seq<=high ORDER BY e.seq LIMIT 16) x;
 IF jsonb_array_length(rows)<>least(16,high-n) THEN RAISE SQLSTATE 'HS010'; END IF;
 RETURN jsonb_build_object('events',rows,'high',high);
END $$;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
