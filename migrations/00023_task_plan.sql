-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
-- A room cursor can discover a task but never advances its progress cursor.
ALTER TABLE run.tasks DROP CONSTRAINT tasks_checkpoint_check,
 ADD CHECK(checkpoint @> '{"schema_version":1}' AND octet_length(checkpoint::text)<=524288),
 ADD UNIQUE(tenant_id,id);
ALTER TABLE app.visible_streams DROP CONSTRAINT visible_streams_tenant_id_resource_id_fkey,
 DROP CONSTRAINT visible_streams_kind_check, ADD CHECK(kind IN ('room','task')),
 ADD room_ref uuid GENERATED ALWAYS AS (CASE WHEN kind='room' THEN resource_id END) STORED,
 ADD task_ref uuid GENERATED ALWAYS AS (CASE WHEN kind='task' THEN resource_id END) STORED,
 ADD FOREIGN KEY(tenant_id,room_ref) REFERENCES app.rooms(tenant_id,id),
 ADD FOREIGN KEY(tenant_id,task_ref) REFERENCES run.tasks(tenant_id,id);
ALTER TABLE app.visible_events DROP CONSTRAINT visible_events_tenant_id_stream_id_event_key_fkey,
 DROP CONSTRAINT visible_events_event_type_check,
 ADD CHECK((stream_kind='room' AND event_type IN ('message.published','message.append','message.interrupted','message.redacted','task.link'))
 OR (stream_kind='task' AND event_type='task.updated' AND stream_id=event_key)),
 ADD message_ref uuid GENERATED ALWAYS AS (CASE WHEN stream_kind='room' THEN event_key END) STORED,
 ADD FOREIGN KEY(tenant_id,stream_id,message_ref) REFERENCES app.messages(tenant_id,room_id,id);

CREATE FUNCTION app.plan_allowed(root uuid) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT app.work_allowed(root) AND EXISTS(SELECT FROM run.root_scopes r JOIN app.grants g
 ON g.id=(r.authority_snapshot->>'grant')::uuid WHERE r.id=root AND 'task.plan'=ANY(g.actions))
$$;
GRANT EXECUTE ON FUNCTION app.plan_allowed(uuid) TO hisuda_execution;

-- There is only one public shape for a step. Never return arguments, raw
-- evidence, internal notes, model messages or outstanding reservations.
CREATE FUNCTION app.task_public(t run.tasks) RETURNS jsonb LANGUAGE sql STABLE
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 WITH plan AS (SELECT t.checkpoint->'plan' AS p), steps AS (
 SELECT x,n FROM plan,jsonb_array_elements(p->'steps') WITH ORDINALITY v(x,n))
 SELECT jsonb_strip_nulls(jsonb_build_object('version',1,'task_id',t.id,'source_id',t.goal->'source',
 'task_state',t.state,'task_revision',t.revision,'plan_revision',p->'revision','adjusted',p->'adjusted',
 'task_updated_at',t.updated_at,'plan_updated_at',p->'updated_at','paused',t.pause_requested_at IS NOT NULL,
 'pause_revision',t.checkpoint->'pause_revision','child_progress','[]'::jsonb,
 'waiting_reason',CASE WHEN t.state='waiting' THEN coalesce(t.wait_spec->>'reason','external_result') END,
 'approval_id',CASE WHEN t.state='waiting' THEN t.wait_spec->'approval' END,
 'completed_steps',(SELECT count(*) FROM steps WHERE x->>'status'='completed'),
 'total_steps',(SELECT count(*) FROM steps),'steps',coalesce((SELECT jsonb_agg(x-'evidence_refs' ORDER BY n) FROM steps),'[]'),
 'actual_cost_micro',(SELECT sum(consumed_amount) FROM app.reservations WHERE root_id=t.root_id AND state='settled'),
 'cost_unit','development')) FROM plan
$$;

CREATE FUNCTION app.task_event() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE n bigint; room uuid:=(NEW.authority_ref->>'room')::uuid;
BEGIN
 IF NOT NEW.checkpoint ? 'plan' OR (NEW.revision=OLD.revision AND OLD.checkpoint ? 'plan') THEN RETURN NEW; END IF;
 INSERT INTO app.visible_streams(tenant_id,kind,resource_id) VALUES(NEW.tenant_id,'task',NEW.id) ON CONFLICT DO NOTHING;
 IF FOUND THEN
  UPDATE app.visible_streams SET next_seq=next_seq+1 WHERE tenant_id=NEW.tenant_id AND kind='room'
   AND resource_id=room RETURNING next_seq-1 INTO STRICT n;
  INSERT INTO app.visible_events(tenant_id,stream_kind,stream_id,seq,event_key,event_type,resource_revision,payload)
  VALUES(NEW.tenant_id,'room',room,n,(NEW.goal->>'source')::uuid,'task.link',0,
   jsonb_build_object('source_id',NEW.goal->>'source','task_id',NEW.id));
 END IF;
 UPDATE app.visible_streams SET next_seq=next_seq+1 WHERE tenant_id=NEW.tenant_id AND kind='task'
 AND resource_id=NEW.id RETURNING next_seq-1 INTO STRICT n;
 INSERT INTO app.visible_events(tenant_id,stream_kind,stream_id,seq,event_key,event_type,resource_revision,payload)
 VALUES(NEW.tenant_id,'task',NEW.id,n,NEW.id,'task.updated',NEW.revision,app.task_public(NEW));
END $$;
CREATE TRIGGER task_event AFTER UPDATE ON run.tasks FOR EACH ROW EXECUTE FUNCTION app.task_event();

CREATE FUNCTION app.task_feed(token bytea,tid uuid,marker text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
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
 AND r.revision=(x.authority_ref->>'audience')::bigint AND b.config_version=(x.authority_ref->>'config')::bigint;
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
GRANT EXECUTE ON FUNCTION app.task_feed(bytea,uuid,text) TO hisuda_api;
-- Evidence titles and effects are pinned by the approving development policy.
-- No model-selected path, tool assertion, counter or URL is accepted as proof.
CREATE FUNCTION app.plan_proof(t run.tasks,step jsonb) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE ref jsonb:=step#>'{evidence_refs,0}'; proof jsonb; f run.effects;
BEGIN
 IF step ?| ARRAY['completed_units','total_units','unit'] THEN RAISE EXCEPTION 'invalid_progress_count' USING ERRCODE='HP004'; END IF;
 IF step->>'status'<>'completed' THEN
  IF coalesce(step->'evidence_refs','[]')<>'[]' THEN RAISE check_violation; END IF;
  RETURN NULL;
 END IF;
 SELECT constraints->'proofs'->(step->>'step_id') INTO proof FROM app.grants WHERE id=(t.authority_ref->>'grant')::uuid
 AND revision=(t.authority_ref->>'revision')::bigint AND revoked_at IS NULL AND expires_at>clock_timestamp();
 IF proof->>'title' IS DISTINCT FROM step->>'title' OR jsonb_array_length(step->'evidence_refs') IS DISTINCT FROM 1
 OR ref->>'kind' IS DISTINCT FROM proof->>'kind' THEN RAISE SQLSTATE 'HP003'; END IF;
 IF ref='{"kind":"input"}' AND EXISTS(SELECT FROM run.history_entries h WHERE session_id=t.session_id AND root_id=t.root_id
 AND h.entry_key='input/'||(t.goal->>'source') AND h.redacted_at IS NULL
 AND encode(sha256(convert_to(h.body#>>'{message,content}','UTF8')),'hex')=t.goal->>'digest') THEN RETURN 'observed'; END IF;
 IF ref->>'kind' IN ('tool','delivery') AND ref-ARRAY['kind','id']='{}' THEN
  SELECT * INTO f FROM run.effects WHERE id=(ref->>'id')::uuid AND task_id=t.id AND state='succeeded' AND kind='tool';
  IF FOUND AND ((ref->>'kind'='tool' AND f.tool_name='multiply_integers' AND f.receipt ? 'product'
    AND f.continuation_state->'constraint_revision'=t.checkpoint->'constraint_revision')
   OR (ref->>'kind'='delivery' AND f.action='SendMessage' AND EXISTS(SELECT FROM app.publications WHERE effect_id=f.id)))
  THEN RETURN 'observed'; END IF;
 END IF;
 RAISE SQLSTATE 'HP003';
END $$;
GRANT EXECUTE ON FUNCTION app.plan_proof(run.tasks,jsonb) TO hisuda_execution;

SET LOCAL ROLE hisuda_execution;
-- Single candidate reducer. Model calls and receipt-driven updates share all
-- step, evidence, revision, retirement and capacity rules.
CREATE FUNCTION run.apply_task_plan(t run.tasks,cmd jsonb,initial boolean) RETURNS jsonb LANGUAGE plpgsql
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
 IF cmd->'expected_task_revision' IS DISTINCT FROM to_jsonb(CASE WHEN initial THEN 0 ELSE t.revision END) THEN RAISE SQLSTATE 'HP001'; END IF;
 IF cmd->'expected_plan_revision' IS DISTINCT FROM to_jsonb(current_revision) THEN RAISE SQLSTATE 'HP002'; END IF;
 IF t.state NOT IN ('running','waiting','ready') OR t.cancel_epoch<>0 OR t.pause_requested_at IS NOT NULL OR t.deadline<=ts
  OR NOT app.plan_allowed(t.root_id) THEN RAISE insufficient_privilege; END IF;
 IF app.pending_input(t) THEN RAISE SQLSTATE 'HP006'; END IF;
 FOR op IN SELECT * FROM jsonb_array_elements(cmd->'operations') LOOP
  tag:=op->>'op'; anchor:=op->>'after_step_id';
  sid:=CASE WHEN tag='insert' THEN op#>>'{step,step_id}' ELSE op->>'step_id' END;
  IF sid IS NULL OR sid !~ '^[a-zA-Z0-9_-]{1,64}$' OR jsonb_typeof(op)<>'object' OR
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
   IF NOT op ? 'after_step_id' OR anchor=sid THEN RAISE check_violation; END IF;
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

CREATE FUNCTION run.update_plan(rid uuid,worker uuid,gen bigint,req uuid,cid text,cmd jsonb)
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
 'message',jsonb_build_object('role','tool','tool_call_id',cid,'content',result::text)));
 RETURN result;
END $$;
GRANT EXECUTE ON FUNCTION run.apply_task_plan(run.tasks,jsonb,boolean) TO hisuda_owner;
GRANT EXECUTE ON FUNCTION run.update_plan(uuid,uuid,bigint,uuid,text,jsonb) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;

CREATE FUNCTION app.plan_seq(tid uuid) RETURNS bigint LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT next_seq-1 FROM app.visible_streams WHERE kind='task' AND resource_id=tid
$$;
GRANT EXECUTE ON FUNCTION app.plan_seq(uuid) TO hisuda_execution;

-- Evidence-driven updates use the same reducer and never invent model calls.
CREATE FUNCTION app.advance_plan() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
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
 AND targets->(x->>'step_id')->>'title'=x->>'title' AND x->>'status' IN ('pending','in_progress','blocked');
 IF ops IS NOT NULL THEN
  PERFORM run.apply_task_plan(t,jsonb_build_object('task_id',t.id,'schema_version',1,'expected_task_revision',t.revision,
  'expected_plan_revision',t.checkpoint#>'{plan,revision}','operations',ops),false);
 END IF;
 RETURN NEW;
END $$;

CREATE TRIGGER advance_plan AFTER UPDATE OF state ON run.effects FOR EACH ROW
 WHEN(NEW.task_id IS NOT NULL AND NEW.state='succeeded' AND OLD.state<>NEW.state
 AND NEW.tool_name IN ('multiply_integers','SendMessage')) EXECUTE FUNCTION app.advance_plan();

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
    WHERE m.room_id=room AND t.tenant_id=g.tenant_id AND m.seq>=h.joined_seq AND m.state='published'
    AND t.checkpoint ? 'plan' AND 'task.plan'=ANY(g.actions) AND t.authority_ref->>'revision'=g.revision::text
    AND t.authority_ref->>'grant'=g.id::text),'{}'),'cursor',app.dm_cursor(s,who,high),'visible_seq',high,'last_read_seq',h.last_read_seq);
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',app.dm_cursor(s,who,x.seq),'seq',x.seq,
 'event',CASE WHEN x.allowed THEN x.event_type ELSE 'cursor' END,
 'data',CASE WHEN x.allowed THEN x.payload ELSE '{}'::jsonb END) ORDER BY x.seq),'[]') INTO rows
 FROM (SELECT e.*,m.seq>=h.joined_seq AND (e.event_type<>'task.link' OR (m.state='published' AND 'task.plan'=ANY(g.actions))) AND e.redacted_at IS NULL AS allowed FROM app.visible_events e
 JOIN app.messages m ON m.id=e.event_key WHERE e.stream_id=room AND e.seq>n AND e.seq<=high ORDER BY e.seq LIMIT 16) x;
 IF jsonb_array_length(rows)<>least(16,high-n) THEN RAISE SQLSTATE 'HS010'; END IF;
 RETURN jsonb_build_object('events',rows,'high',high);
END $$;

CREATE OR REPLACE FUNCTION app.task_context(root uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; f run.effects; c jsonb; m app.messages; h run.history_entries; changes jsonb:='[]'; linked boolean:=false;
BEGIN
 SELECT * INTO t FROM run.tasks WHERE root_id=root AND kind='work';
 IF NOT FOUND THEN
  IF app.plan_allowed(root) THEN RETURN '{"planning":true}'; END IF;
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
  RETURN jsonb_build_object('target',t.id,'context',jsonb_build_object('state',t.state,'progress',CASE WHEN t.checkpoint ? 'plan' THEN app.task_public(t)-ARRAY['task_id','source_id','approval_id'] END,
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


CREATE OR REPLACE FUNCTION app.seal_send() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE m run.effects; c jsonb:=NEW.body#>'{message,call}'; d text; args jsonb;
BEGIN
 SELECT * INTO m FROM run.effects WHERE kind='model' AND root_id=NEW.root_id AND session_id=NEW.session_id
 AND request_id=NEW.request_id AND originating_run_id=NEW.run_id AND args_ref#>>'{spec,Purpose}'='dm.reply';
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF m.args_ref#>>'{spec,OutputMode}'='task_plan' AND c->>'Name'='UpdateTaskPlan' AND c->>'ID'=NEW.call_id
 AND m.state='succeeded' AND m.receipt->>'finish'='tool_calls' AND app.plan_allowed(NEW.root_id) THEN RETURN NEW; END IF;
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
 IF a.task_id IS NOT NULL AND f.kind='tool' AND f.tool_name<>'UpdateTaskPlan' THEN
  aid:=app.authorize_effect(t,f);
  IF aid IS NOT NULL THEN
   PERFORM run.attend(t,'approval');
   UPDATE run.tasks SET revision=revision+1,updated_at=clock_timestamp(),wait_spec=wait_spec||jsonb_build_object('approval',aid,'effect',f.id)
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
 OR coalesce(spec->>'OutputMode','') NOT IN ('publish_complete','publish_frames','task_act','task_plan') OR (spec->>'OutputMode'='task_plan')<>(work ? 'planning') OR (spec->>'OutputMode'='task_act')<>(work ? 'work') OR (work ? 'resume' AND spec->>'OutputMode'<>'publish_complete')
 OR spec->>'SourceSnapshotRef' IS DISTINCT FROM src OR spec->>'RequestSourceManifestRef' IS DISTINCT FROM fingerprint
 OR spec->>'AudienceScopeRef' IS DISTINCT FROM audience OR spec->>'ReleaseManifestRef' IS DISTINCT FROM fingerprint
 OR spec->'InputIDs' IS DISTINCT FROM jsonb_build_array(m.id)
 OR CASE WHEN work ? 'planning' THEN
   spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
   OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'UpdateTaskPlan'
   OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime' OR spec#>>'{ToolSpecs,0,Version}' IS DISTINCT FROM '1'
 WHEN work ? 'work' THEN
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




CREATE FUNCTION app.manage_task(token bytea,tid uuid,k text,action text,expected bigint,pause bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'task.plan',NULL); t run.tasks; data jsonb; stored jsonb;
BEGIN
 PERFORM app.task_feed(token,tid,NULL);
 IF k IS NULL OR length(k) NOT BETWEEN 1 AND 96 OR action NOT IN ('pause','resume','cancel') THEN RAISE check_violation; END IF;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND tenant_id=g.tenant_id;
 PERFORM FROM app.rooms WHERE id=(t.authority_ref->>'room')::uuid FOR UPDATE;
 PERFORM FROM run.root_scopes WHERE id=t.root_id FOR UPDATE;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid FOR UPDATE;
 data:=jsonb_build_object('schema_version',1,'task',tid,'action',action,'expected_revision',expected,'pause_revision',pause);
 SELECT payload INTO stored FROM run.events WHERE tenant_id=t.tenant_id AND source='task_control' AND dedupe_key=k;
 IF FOUND THEN
  IF stored-'revision'<>data THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN stored;
 END IF;
 IF t.revision IS DISTINCT FROM expected OR t.state NOT IN ('waiting','ready','running') OR t.deadline<=clock_timestamp()
 OR action='resume' AND (t.pause_requested_at IS NULL OR t.checkpoint->>'pause_revision' IS DISTINCT FROM pause::text)
 OR action='pause' AND t.pause_requested_at IS NOT NULL THEN RAISE SQLSTATE 'HS001'; END IF;
 IF action='cancel' THEN
  UPDATE run.root_scopes SET state='cancelled',cancel_epoch=cancel_epoch+1,revision=revision+1 WHERE id=t.root_id;
  UPDATE run.effects SET cancel_requested_at=clock_timestamp(),revision=revision+1 WHERE task_id=t.id AND state='prepared';
  UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='cancelled' WHERE task_id=t.id AND state IN ('ready','claimed');
  UPDATE app.approvals SET state='revoked',revision=revision+1 WHERE effect_id IN (SELECT id FROM run.effects WHERE task_id=tid) AND state='pending';
  UPDATE run.tasks SET state='cancelled',cancel_epoch=cancel_epoch+1,pause_requested_at=NULL,revision=revision+1,
   next_check_at=NULL,updated_at=clock_timestamp() WHERE id=tid;
 ELSE
  UPDATE run.tasks SET pause_requested_at=CASE WHEN action='pause' THEN clock_timestamp() END,
   checkpoint=CASE WHEN action='pause' THEN jsonb_set(checkpoint,'{pause_revision}',to_jsonb(revision+1))
    ELSE checkpoint-'pause_revision' END,updated_at=clock_timestamp(),revision=revision+1 WHERE id=tid;
 END IF;
 data:=data||jsonb_build_object('revision',t.revision+1);
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,t.root_id,tid,t.tenant_id,t.owner_bot_id,'runtime','task_control',action,k,data,
 encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 PERFORM pg_notify('hisuda_ready','');
 RETURN data;
END $$;
GRANT EXECUTE ON FUNCTION app.manage_task(bytea,uuid,text,text,bigint,bigint) TO hisuda_api;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
