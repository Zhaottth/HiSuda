-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33]::bigint[]
$$;

SET LOCAL ROLE hisuda_owner;

-- 原事件的排队代次只获一次提升。等待批准时尚无 ready 事件。
CREATE TABLE run.task_boosts(
 tenant_id uuid NOT NULL, root_id uuid NOT NULL, task_id uuid NOT NULL, generation bigint NOT NULL,
 source_key text NOT NULL, actor uuid NOT NULL, original_priority int,
 raised_at timestamptz NOT NULL DEFAULT clock_timestamp(), rank_id uuid NOT NULL DEFAULT uuidv7(),
 consumed_at timestamptz, invalidated_at timestamptz,
 PRIMARY KEY(task_id,generation), FOREIGN KEY(tenant_id,root_id,task_id) REFERENCES run.tasks(tenant_id,root_id,id),
 CHECK(generation>=0 AND (consumed_at IS NULL OR invalidated_at IS NULL))
);
ALTER TABLE run.task_boosts ENABLE ROW LEVEL SECURITY;
ALTER TABLE run.task_boosts FORCE ROW LEVEL SECURITY;
CREATE POLICY boost_owner ON run.task_boosts TO hisuda_owner USING(true);
CREATE POLICY boost_read ON run.task_boosts FOR SELECT TO hisuda_execution USING(true);
GRANT SELECT ON run.task_boosts TO hisuda_execution;

-- 领取租约尚可失效。只有实际交接给 Run 才消费，不把旧提升带入下一轮等待。
CREATE FUNCTION app.finish_boost() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF TG_TABLE_NAME='tasks' THEN
  IF NEW.state IN ('running','cancelled','failed','succeeded') OR NEW.wait_generation<>OLD.wait_generation THEN
   UPDATE run.task_boosts SET
    consumed_at=CASE WHEN NEW.state='running' THEN clock_timestamp() END,
    invalidated_at=CASE WHEN NEW.state<>'running' THEN clock_timestamp() END
    WHERE task_id=OLD.id AND generation=OLD.wait_generation AND consumed_at IS NULL AND invalidated_at IS NULL;
  END IF;
 ELSIF NEW.state='dead' OR TG_OP='INSERT' THEN
  UPDATE run.task_boosts SET original_priority=coalesce(original_priority,NEW.priority),
   invalidated_at=CASE WHEN NEW.state='dead' THEN clock_timestamp() END
   WHERE task_id=NEW.task_id AND generation=(NEW.payload->>'generation')::bigint
   AND consumed_at IS NULL AND invalidated_at IS NULL;
 END IF;
 RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION app.finish_boost() FROM PUBLIC;
CREATE TRIGGER finish_boost AFTER UPDATE OF state,wait_generation ON run.tasks FOR EACH ROW EXECUTE FUNCTION app.finish_boost();
CREATE TRIGGER bind_boost AFTER INSERT OR UPDATE OF state ON run.events FOR EACH ROW
 WHEN (NEW.kind='task_resume') EXECUTE FUNCTION app.finish_boost();

SET LOCAL ROLE hisuda_execution;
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
  FOR e IN SELECT q.* FROM run.events q
   LEFT JOIN run.task_boosts b ON q.kind='task_resume' AND b.task_id=q.task_id AND b.generation::text=q.payload->>'generation'
    AND b.tenant_id=q.tenant_id AND b.consumed_at IS NULL AND b.invalidated_at IS NULL
   WHERE q.consumer=lane
   AND NOT EXISTS(SELECT FROM run.tasks t WHERE t.id=q.task_id AND t.pause_requested_at IS NOT NULL AND t.deadline>instant)
   AND (lane<>'runtime' OR CASE WHEN p @> '{"Prediction":true,"DM":true}' THEN q.source='composer_prediction'
    WHEN p @> '{"DM":true}' THEN q.source='dm' ELSE q.source NOT IN ('dm','composer_prediction') END) AND q.tenant_id=scope.tenant_id AND q.available_at<=instant
   AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant))
   ORDER BY (NOT q.foreground AND back+1>cap-reserved AND (active OR (cap>1 AND NOT (p->>'Borrow')::boolean)
     OR q.bounded_step_ms IS NULL OR q.bounded_step_ms>(p->>'BorrowMS')::int)),
     EXISTS(SELECT FROM run.occupancy o WHERE o.bot_id=q.bot_id),
     CASE WHEN b.task_id IS NOT NULL THEN 0 ELSE greatest(0,q.priority-floor(extract(epoch FROM instant-q.created_at)/(p->>'Aging')::int)
      - CASE WHEN q.deadline<=instant+interval '5 seconds' THEN 2 ELSE 0 END) END,
     -- 最高档按达到时间排序，重复加急不能挤掉已老化的工作。
     CASE WHEN b.task_id IS NOT NULL OR q.priority<=floor(extract(epoch FROM instant-q.created_at)/(p->>'Aging')::int)
      THEN least(b.raised_at,q.created_at+greatest(q.priority,0)*interval '1 second'*(p->>'Aging')::int) END,
     b.rank_id,q.deadline NULLS LAST,q.created_at,q.id FOR UPDATE OF q SKIP LOCKED LIMIT 64 LOOP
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

CREATE FUNCTION app.raise_task(t run.tasks,g app.grants,source_key text) RETURNS jsonb
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; reason text; changed boolean:=false; status text;
BEGIN
 IF NOT g.actions @> ARRAY['task.plan','task.totop'] OR g.id::text IS DISTINCT FROM t.authority_ref->>'grant'
  OR g.principal_id::text IS DISTINCT FROM t.authority_ref->>'owner' OR g.tenant_id<>t.tenant_id
  OR g.revision::text IS DISTINCT FROM t.authority_ref->>'revision' OR g.expires_at<=clock_timestamp()
  OR g.revoked_at IS NOT NULL OR NOT app.work_allowed(t.root_id) THEN RAISE insufficient_privilege; END IF;
 IF t.deadline<=clock_timestamp() OR t.cancel_epoch<>0 OR t.state NOT IN ('ready','waiting','running')
  OR NOT EXISTS(SELECT FROM run.root_scopes WHERE id=t.root_id AND state='active' AND cancel_epoch=0 AND deadline>clock_timestamp())
 THEN RAISE SQLSTATE 'HS001'; END IF;
 IF t.state='running' THEN status:='running';
 ELSE
  IF t.state='ready' THEN
   SELECT * INTO e FROM run.events WHERE task_id=t.id AND tenant_id=t.tenant_id AND kind='task_resume'
    AND source='dm' AND consumer='runtime' AND payload->>'generation'=t.wait_generation::text
    AND state IN ('ready','claimed') AND (deadline IS NULL OR deadline>clock_timestamp()) FOR UPDATE;
   IF NOT FOUND THEN RAISE SQLSTATE 'HS001'; END IF;
   IF e.state='claimed' AND e.claim_until>clock_timestamp() THEN
    RETURN jsonb_build_object('task_id',t.id,'revision',t.revision,'queue_generation',t.wait_generation,
     'adjusted',false,'waiting_reason',NULL,'status','running');
   END IF;
  ELSE reason:=coalesce(t.wait_spec->>'reason','external_result'); END IF;
  IF t.pause_requested_at IS NOT NULL THEN reason:='paused'; END IF;
  INSERT INTO run.task_boosts(tenant_id,root_id,task_id,generation,source_key,actor,original_priority)
   VALUES(t.tenant_id,t.root_id,t.id,t.wait_generation,source_key,g.principal_id,e.priority) ON CONFLICT DO NOTHING;
  changed:=FOUND;
  status:=CASE WHEN reason IS NOT NULL THEN 'blocked' WHEN changed THEN 'raised' ELSE 'already_top' END;
  IF changed AND reason IS NULL THEN PERFORM pg_notify('hisuda_ready',''); END IF;
 END IF;
 RETURN jsonb_build_object('task_id',t.id,'revision',t.revision,'queue_generation',t.wait_generation,
   'adjusted',changed,'waiting_reason',reason,'status',status);
END $$;
REVOKE EXECUTE ON FUNCTION app.raise_task(run.tasks,app.grants,text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.manage_task(token bytea,tid uuid,k text,action text,expected bigint,pause bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'task.plan',NULL); t run.tasks; data jsonb; stored jsonb;
BEGIN
 IF k IS NULL OR length(k) NOT BETWEEN 1 AND 96 OR action IS NULL OR action NOT IN ('pause','resume','cancel','totop')
 OR expected IS NULL OR expected<1 OR (action='resume')<>(pause IS NOT NULL) THEN RAISE check_violation; END IF;
 IF action='totop' AND NOT 'task.totop'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
 PERFORM app.task_feed(token,tid,NULL);
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND tenant_id=g.tenant_id;
 t:=app.lock_task_control(t);
 PERFORM app.task_feed(token,tid,NULL);
 data:=jsonb_build_object('schema_version',1,'task',tid,'action',action,'expected_revision',expected,'pause_revision',pause);
 SELECT payload INTO stored FROM run.events WHERE tenant_id=t.tenant_id AND source='task_control' AND dedupe_key=k;
 IF FOUND THEN
  IF stored-ARRAY['revision','scope','outstanding','stop_receipt','status','adjusted','waiting_reason','queue_generation','task_id']<>data THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN stored;
 END IF;
 IF NOT (action='cancel' AND t.state IN ('succeeded','failed','cancelled')) AND
 (t.revision IS DISTINCT FROM expected OR t.state NOT IN ('waiting','ready','running') OR t.deadline<=clock_timestamp()
 OR action='resume' AND (t.pause_requested_at IS NULL OR t.checkpoint->>'pause_revision' IS DISTINCT FROM pause::text)
 OR action='pause' AND t.pause_requested_at IS NOT NULL) THEN RAISE SQLSTATE 'HS001'; END IF;
 IF action='totop' THEN
  data:=data||app.raise_task(t,g,'control/'||k);
 ELSIF action='cancel' THEN
  data:=data||app.request_cancel(t);
 ELSE
  UPDATE run.tasks SET pause_requested_at=CASE WHEN action='pause' THEN clock_timestamp() END,
   checkpoint=CASE WHEN action='pause' THEN jsonb_set(checkpoint,'{pause_revision}',to_jsonb(revision+1))
    ELSE checkpoint-'pause_revision' END,updated_at=clock_timestamp(),revision=revision+1 WHERE id=tid;
  data:=data||jsonb_build_object('revision',t.revision+1,'scope','subtree','outstanding',
   (SELECT count(*) FROM run.effects WHERE task_id=t.id AND state IN ('dispatching','pending','unknown')));
  PERFORM pg_notify('hisuda_ready','');
 END IF;
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,t.root_id,tid,t.tenant_id,t.owner_bot_id,'runtime','task_control',
 CASE WHEN action='cancel' AND data#>>'{stop_receipt,status}'<>'accepted' THEN 'cancel_observed' ELSE action END,k,data,
 encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 RETURN data;
END $$;

-- 受限开发域沿用旧授权。任务意图能力与执行、加急分别核权。
CREATE FUNCTION app.can_decide(root uuid) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.root_scopes r JOIN app.grants g ON g.id=(r.authority_snapshot->>'grant')::uuid
  WHERE r.id=root AND r.tenant_id=g.tenant_id AND g.principal_id::text=r.authority_snapshot->>'owner'
   AND g.revision::text=r.authority_snapshot->>'revision' AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp()
   AND 'task.action'=ANY(g.actions) AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=r.id)
   AND app.current_share((r.authority_snapshot->>'room')::uuid,g.id) IS NULL)
$$;
REVOKE EXECUTE ON FUNCTION app.can_decide(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.can_decide(uuid) TO hisuda_execution;

CREATE OR REPLACE FUNCTION app.task_context(root uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; f run.effects; c jsonb; m app.messages; h run.history_entries; changes jsonb:='[]'; linked boolean:=false;
BEGIN
 SELECT * INTO t FROM run.tasks WHERE root_id=root AND kind='work';
 IF NOT FOUND THEN
  IF app.can_decide(root) THEN RETURN '{}'; END IF;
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
  UPDATE run.tasks SET state='running',wait_spec=CASE WHEN wait_generation<>0 THEN wait_spec END,checkpoint=checkpoint||jsonb_build_object('observation_through',observation_seq-1,
    'through_seq',s.next_seq-1,'input_watermarks',s.input_watermarks),revision=revision+1,updated_at=clock_timestamp()
   WHERE id=e.task_id AND root_id=a.root_id AND session_id=s.id AND state='ready' AND pause_requested_at IS NULL
   AND wait_generation=(e.payload->>'generation')::bigint AND deadline>clock_timestamp() RETURNING * INTO STRICT t;
  UPDATE run.runs SET task_id=t.id WHERE id=a.id;
 ELSIF app.work_allowed(a.root_id) AND NOT app.can_decide(a.root_id) AND NOT app.plan_allowed(a.root_id) THEN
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

CREATE OR REPLACE FUNCTION app.dm_manifest(root uuid,sid uuid,spec jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a jsonb; t uuid; m app.messages; perm jsonb; src text; audience text; fingerprint text; work jsonb:='{}'; w jsonb; history jsonb:='[]'; material jsonb; content text; idx text; extra text; decision boolean; silent boolean:=false; delegates jsonb; candidates jsonb;
 prompt text:=app.frame_prompt();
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
 decision:=app.can_decide(root);
 IF decision THEN
  -- 只对已成功、已密封且带动作的原调用恢复当时所见的索引。正文、成员、授权和引用仍按当前事实验证。
  -- 状态竞态逐项目标裁决。不能把另一个同名任务补成候选。
  IF EXISTS(SELECT FROM run.effects x JOIN run.effects y ON y.args_ref->>'model'=x.id::text AND y.root_id=x.root_id
    WHERE x.kind='model' AND x.state='succeeded' AND x.root_id=root AND x.session_id=sid
    AND x.request_id=(spec->>'RequestID')::uuid AND x.args_ref->'spec'=spec AND x.receipt->>'finish'='tool_calls'
    AND y.kind='tool' AND y.action='SendMessage' AND y.state='prepared' AND y.args_ref#>>'{call,Name}'='TaskAction'
    AND ((y.args_ref#>>'{call,Arguments}')::jsonb->'actions')<>'[]') THEN
   material:=jsonb_set(material,'{task_index}',(spec#>>'{Messages,-1,content}')::jsonb->'task_index');
  END IF;
  SELECT coalesce(g.constraints->>'reply_policy'='on_completion',false),
   coalesce((SELECT jsonb_agg(b.id ORDER BY b.id) FROM app.bots b WHERE b.tenant_id=g.tenant_id
     AND b.owner_user_id=g.principal_id AND b.state='active' AND b.id::text<>a->>'bot'
     AND g.constraints->'delegate_bots' ? b.id::text),'[]') INTO STRICT silent,delegates
    FROM app.grants g WHERE g.id=(a->>'grant')::uuid;
  SELECT coalesce(jsonb_agg(x->'id'),'[]') INTO candidates FROM jsonb_array_elements(material#>'{task_index,items}') x
    WHERE material#>>'{task_index,complete}'='true';
  IF delegates<>'[]' THEN material:=material||jsonb_build_object('delegate_bots',delegates); END IF;
  prompt:='Use TaskAction alone for actions. For chat only, stream LF NDJSON: each record has v=1, capability=SendMessage, stream_key=STREAM_KEY. op=open with content_kind=text, then op=append with segment_seq from 1 and text, then op=seal with last_segment_seq and answered input IDs.';
 END IF;
 idx:=jsonb_build_object('task_index',material->'task_index')::text;
 content:=(material-ARRAY['refs','ids'])::text;
 fingerprint:=encode(sha256(convert_to(jsonb_build_array(a,CASE WHEN NOT decision AND app.work_allowed(root) AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=root AND wait_generation>0) THEN material-'task_index' ELSE material END)::text,'UTF8')),'hex');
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
    CASE WHEN decision THEN jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1
       OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'TaskAction'
       OR spec#>>'{ToolSpecs,0,Target}' IS DISTINCT FROM audience
       OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'product'
    ELSE spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb END OR spec->>'ResponseSchema' IS DISTINCT FROM replace(spec->>'RequestID','-','')
    OR spec->'Messages' IS DISTINCT FROM history||jsonb_build_array(jsonb_build_object('role','system','content',
      replace(prompt,'STREAM_KEY',spec->>'ResponseSchema')),jsonb_build_object('role','user','content',content))
 ELSE spec->'Messages' IS DISTINCT FROM history||CASE WHEN work ? 'resume' OR work ? 'target' THEN
 jsonb_build_array(jsonb_build_object('role','user','content',content),jsonb_build_object('role','user','content',extra))
 ELSE jsonb_build_array(jsonb_build_object('role','user','content',content)) END
 OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM (CASE WHEN decision THEN 'TaskAction' ELSE 'SendMessage' END)
 OR spec#>>'{ToolSpecs,0,Target}' IS DISTINCT FROM audience OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'product' END)
 THEN RAISE insufficient_privilege; END IF;
 IF spec->>'OutputMode'='publish_complete' AND EXISTS(
  SELECT FROM run.effects WHERE root_id=root AND args_ref#>>'{spec,OutputMode}'='publish_frames')
 AND NOT EXISTS(SELECT FROM run.effects f JOIN run.effects parent ON parent.id=(f.args_ref->>'model')::uuid
 WHERE f.root_id=root AND f.kind='product' AND f.receipt->>'reason'='need_tools' AND parent.state='succeeded'
 AND EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions))
 AND parent.receipt->>'act'='true' AND parent.receipt->>'finish'='stop')
 THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('decision',decision,'silent',silent,'delegates',delegates,'candidates',candidates)||
 CASE WHEN spec IS NULL THEN jsonb_build_object('index_text',idx,'turn_text',content,'batch_text',
  (material-ARRAY['refs','ids','task_index'])::text) ELSE '{}'::jsonb END||
 jsonb_build_object('sources',material->'ids','source_refs',material->'refs','read_scope',src,'audience_scope',audience,'request_source_manifest',a,
 'release_manifest',fingerprint,'body',m.body,'prompt',prompt,'file_share',app.current_share(m.room_id,(a->>'grant')::uuid),'act',EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions)));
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
 OR m.receipt->>'state' IS DISTINCT FROM 'completed'
 OR c->>'Name' NOT IN ('TaskAction','SendMessage') OR c->>'Name' IS DISTINCT FROM m.args_ref#>>'{spec,ToolSpecs,0,Name}' OR c->>'ID' IS DISTINCT FROM NEW.call_id THEN RAISE check_violation; END IF;
 args:=jsonb_build_object('schema_version',1,'model',m.id,'call',c);
 d:=encode(sha256(convert_to(args::text,'UTF8')),'hex');
 INSERT INTO run.effects(tenant_id,executor,kind,operation_key,intent_hash,root_id,session_id,request_id,call_id,
 originating_run_id,action,tool_name,tool_version,args_ref,args_hash,replay_policy)
 VALUES(m.tenant_id,'product','tool','send/'||m.request_id||'/'||NEW.call_id,d,m.root_id,m.session_id,
 m.request_id,NEW.call_id,m.originating_run_id,'SendMessage','SendMessage','1',args,d,'query');
 RETURN NEW;
END $$;

SET LOCAL ROLE hisuda_execution;

-- 直接样例与异步受理共享原始目标、范围、预算和版本初始化。
CREATE FUNCTION run.create_work(a run.runs,queued boolean) RETURNS run.tasks LANGUAGE plpgsql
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
 IF NOT queued THEN
  UPDATE run.runs SET task_id=t.id WHERE id=a.id AND task_id IS NULL;
  IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 END IF;
 RETURN t;
END $$;

REVOKE EXECUTE ON FUNCTION run.create_work(run.runs,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION run.create_work(run.runs,boolean) TO hisuda_owner;
CREATE OR REPLACE FUNCTION run.ensure_work(a run.runs) RETURNS run.tasks LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 RETURN run.create_work(a,false);
END $$;

CREATE OR REPLACE FUNCTION run.apply_task_input(a run.runs,tid uuid,src uuid,expected bigint) RETURNS void
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; g run.root_scopes; h run.history_entries; data jsonb; ref jsonb;
BEGIN
 SELECT * INTO STRICT g FROM run.root_scopes WHERE tenant_id=a.tenant_id AND authority_snapshot->>'source'=src::text
  AND id IN (SELECT root_id FROM run.events WHERE tenant_id=a.tenant_id AND source='dm' AND kind='input' AND dedupe_key=src::text)
  AND EXISTS(SELECT FROM run.effects WHERE originating_run_id=a.id AND kind='model' AND state='succeeded'
    AND (args_ref#>>'{spec,OutputMode}'='publish_complete' OR
     args_ref#>>'{spec,OutputMode}'='publish_frames' AND args_ref#>>'{spec,ToolSpecs,0,Name}'='TaskAction' AND receipt->>'finish'='tool_calls') AND (args_ref#>'{spec,InputIDs}') ? src::text);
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

-- 原有受限工作入口按已授权的算式执行，其他工作不伪造执行者。
CREATE FUNCTION app.queue_work(a run.runs,brief text,g app.grants) RETURNS run.tasks LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; data jsonb;
BEGIN
 IF NOT EXISTS(SELECT FROM jsonb_each(g.constraints->'proofs') p WHERE p.value->>'kind'='tool')
  THEN RAISE insufficient_privilege; END IF;
 t:=run.create_work(a,true);
 data:=jsonb_build_object('schema_version',1,'generation',0);
 UPDATE run.tasks SET state='ready',checkpoint=checkpoint||jsonb_build_object('description',brief),
  wait_spec=jsonb_build_object('type','attention','reason','queued','help_key',id||'/0','deadline',deadline)
 WHERE id=t.id RETURNING * INTO STRICT t;
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
  payload,payload_hash,priority,deadline,foreground)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',t.id||'/0',
  data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),5,t.deadline,false);
 PERFORM pg_notify('hisuda_ready','');
 RETURN t;
END $$;
REVOKE EXECUTE ON FUNCTION app.queue_work(run.runs,text,app.grants) FROM PUBLIC;

-- 首句或免发证据确定后才发送清单关联，仍与受理处于同一事务。
CREATE FUNCTION app.open_action_plan(tid uuid) RETURNS void LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants; t run.tasks; ops jsonb;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND state='ready' AND wait_generation=0 FOR UPDATE;
 SELECT * INTO STRICT g FROM app.grants WHERE id=(t.authority_ref->>'grant')::uuid
  AND tenant_id=t.tenant_id AND revision=(t.authority_ref->>'revision')::bigint FOR SHARE;
 -- 只让策略预先核准的标题进入原公开清单。没有执行证据，步骤一律待办。
 SELECT jsonb_agg(jsonb_build_object('op','insert','after_step_id',NULL,'step',
   jsonb_build_object('step_id',k,'title',app.plan_title(t,proof),'status','pending')) ORDER BY proof->>'kind' ASC,k)
 INTO ops FROM jsonb_each(g.constraints->'proofs') v(k,proof) WHERE proof->>'kind' IN ('tool','delivery');
 IF ops IS NULL THEN RAISE insufficient_privilege; END IF;
 PERFORM run.apply_task_plan(t,jsonb_build_object('schema_version',1,'task_id',NULL,'expected_task_revision',0,
  'expected_plan_revision',0,'reason','accepted','operations',ops),true);
END $$;
REVOKE EXECUTE ON FUNCTION app.open_action_plan(uuid) FROM PUBLIC;

-- 已过 MW-01 严格解码。再以密封参数、客户原文、受众和当前授权核对。
-- 每项以原输入轮次、协议版本、从零序号写入同一个事件账本。先停止，再按序处理依赖。
CREATE FUNCTION app.submit_actions(a run.runs,m run.effects,permit jsonb,args jsonb) RETURNS jsonb
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants; item jsonb; op text; pos int; key text; hash text; result jsonb; outcomes jsonb:='{}';
 t run.tasks; target uuid; action_source uuid; label text; dep jsonb; fact uuid; ok boolean:=true; status text; line text; prior jsonb;
BEGIN
 SELECT * INTO STRICT g FROM app.grants WHERE id=(permit#>>'{request_source_manifest,grant}')::uuid
  AND tenant_id=a.tenant_id AND principal_id::text=permit#>>'{request_source_manifest,owner}'
  AND revision::text=permit#>>'{request_source_manifest,revision}' AND revoked_at IS NULL
  AND expires_at>clock_timestamp() AND 'task.action'=ANY(actions) FOR SHARE;
 IF a.task_id IS NOT NULL OR m.originating_run_id<>a.id OR m.receipt->>'state' IS DISTINCT FROM 'completed'
  OR m.args_ref#>>'{spec,ToolSpecs,0,Name}' IS DISTINCT FROM 'TaskAction' OR permit->>'decision' IS DISTINCT FROM 'true'
  OR args-ARRAY['task_description','actions','reply']<>'{}' OR jsonb_typeof(args->'actions') IS DISTINCT FROM 'array'
  OR jsonb_typeof(args->'task_description') IS DISTINCT FROM 'string' OR length(args->>'task_description')>128
  OR jsonb_typeof(args->'reply') IS DISTINCT FROM 'string' OR args->>'reply'='' AND permit->>'silent'<>'true'
  OR EXISTS(SELECT FROM app.dm_inputs WHERE source_id::text IN (SELECT jsonb_array_elements_text(permit->'sources'))
    AND (model_id IS DISTINCT FROM m.id OR answer_id IS NOT NULL OR action_id IS NOT NULL))
  OR EXISTS(SELECT FROM app.publications WHERE model_id=m.id)
 THEN RAISE insufficient_privilege; END IF;
 FOR item,pos IN SELECT x,n-1 FROM jsonb_array_elements(args->'actions') WITH ORDINALITY v(x,n)
   ORDER BY (x->>'op'='stop') DESC,n LOOP
  op:=item->>'op';
  IF op IS NULL OR op NOT IN ('start','stop','totop')
   OR item ? 'task_id' AND NOT (permit->'candidates' ? (item->>'task_id'))
   OR item ? 'target_bot_id' AND NOT (permit->'delegates' ? (item->>'target_bot_id'))
   OR item ? 'input_refs' AND NOT (permit->'sources' @> (item->'input_refs'))
   OR (CASE WHEN op='start' THEN item-ARRAY['op','mode','task_id','target_bot_id','goal','input_refs']<>'{}'
     OR (item ? 'mode')<>(item ? 'task_id') OR item ? 'mode' AND (item->>'mode'<>'amend' OR item ? 'target_bot_id')
    WHEN op='stop' THEN item-ARRAY['op','task_id']<>'{}' OR NOT item ? 'task_id'
    ELSE item-ARRAY['op','task_id','result_of']<>'{}' OR (item ? 'task_id')=(item ? 'result_of') END)
  THEN RAISE check_violation; END IF;
  key:=a.root_id||'/1/'||pos;
  hash:=encode(sha256(convert_to(jsonb_build_array(permit->'source_refs',args,pos)::text,'UTF8')),'hex');
  SELECT payload INTO result FROM run.events WHERE tenant_id=a.tenant_id AND source='task_action' AND dedupe_key=key;
  IF FOUND THEN
   IF result->>'digest' IS DISTINCT FROM hash THEN RAISE SQLSTATE 'HS001'; END IF;
  ELSE
   dep:=NULL;
   IF item ? 'result_of' THEN
    dep:=outcomes->(item->>'result_of');
    IF dep->>'op' IS DISTINCT FROM 'start' OR (item->>'result_of')::int>=pos THEN RAISE check_violation; END IF;
   END IF;
   target:=coalesce(item->>'task_id',dep->>'task_id')::uuid;
   action_source:=coalesce(item#>>'{input_refs,0}',permit#>>'{request_source_manifest,source}')::uuid;
   result:='{}';
   BEGIN
    prior:=NULL;
    IF target IS NOT NULL THEN
     SELECT * INTO STRICT t FROM run.tasks WHERE id=target AND tenant_id=a.tenant_id AND session_id=a.session_id
      AND kind='work' AND owner_bot_id::text=permit#>>'{request_source_manifest,bot}'
      AND authority_ref-ARRAY['source','source_hash','source_revision']=
       (permit->'request_source_manifest')-ARRAY['source','source_hash','source_revision'];
     t:=app.lock_task_control(t);
     IF NOT 'task.plan'=ANY(g.actions) OR NOT app.work_allowed(t.root_id) THEN RAISE insufficient_privilege; END IF;
     IF item ? 'task_id' THEN
      SELECT * INTO STRICT prior FROM jsonb_array_elements((m.args_ref#>>'{spec,Messages,-1,content}')::jsonb#>'{task_index,items}')
       WHERE value->>'id'=target::text;
      IF t.state IN ('waiting','ready','running') AND t.revision::text IS DISTINCT FROM prior->>'revision'
       AND NOT EXISTS(SELECT FROM jsonb_each(outcomes) WHERE value->>'status'='amended' AND value->>'task_id'=target::text)
       THEN RAISE SQLSTATE 'HS001'; END IF;
     END IF;
    END IF;
    IF dep IS NOT NULL AND dep->>'status' NOT IN ('accepted','amended') THEN status:='dependency_failed';
    ELSIF op='stop' THEN
     result:=app.request_cancel(t);
     status:=CASE WHEN result#>>'{stop_receipt,status}'='accepted' THEN 'stopped' ELSE 'closed' END;
    ELSIF op='totop' AND t.state='cancelled' THEN status:='stopped_before_raise';
    ELSIF op='totop' THEN
     result:=app.raise_task(t,g,'decision/'||key);
     status:=result->>'status';
    ELSIF item ? 'target_bot_id' THEN
     -- 其他 Bot 尚无获准消费者，不创建本地替身或派发成功记录。
     status:='delegate_unavailable';
    ELSIF item->>'mode'='amend' THEN
     IF jsonb_array_length(coalesce(item->'input_refs',permit->'sources'))<>1 THEN RAISE check_violation; END IF;
     PERFORM run.apply_task_input(a,t.id,action_source,(t.checkpoint->>'constraint_revision')::bigint);
     status:='amended';
     result:=jsonb_build_object('constraint_revision',(t.checkpoint->>'constraint_revision')::bigint+1);
    ELSIF m.receipt->>'worker_available'='true' AND app.plan_allowed(a.root_id)
      AND action_source::text=permit#>>'{request_source_manifest,source}' AND jsonb_array_length(permit->'sources')=1
      AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=a.root_id) THEN
     label:=coalesce(item->>'goal',args->>'task_description');
     t:=app.queue_work(a,label,g);
     target:=t.id;
     status:='accepted';
    ELSE status:='unavailable';
    END IF;
   EXCEPTION WHEN insufficient_privilege OR no_data_found OR check_violation OR SQLSTATE 'HS001' OR SQLSTATE 'HP006' THEN
    status:='denied'; result:='{}';
   END;
   result:=result||jsonb_build_object('schema_version',1,'digest',hash,'op',op,'ordinal',pos,'task_id',target,
    'status',status,'source',action_source,'model',m.id);
   INSERT INTO run.events(tenant_id,root_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
   VALUES(a.tenant_id,a.root_id,a.tenant_id,(permit#>>'{request_source_manifest,bot}')::uuid,'runtime',
    'task_action',op,key,result,encode(sha256(convert_to(result::text,'UTF8')),'hex'),'done') RETURNING id INTO fact;
   IF status IN ('accepted','amended','stopped','raised','blocked','already_top') THEN
    UPDATE app.dm_inputs SET action_id=coalesce(action_id,fact) WHERE source_id=action_source AND model_id=m.id;
    -- 先按新要求围住旧审批。随后引用本项的加急只能绑定新代次。
    IF status='amended' THEN PERFORM app.review_plan_change(a.session_id,action_source::text); END IF;
   END IF;
  END IF;
  status:=result->>'status';
  ok:=ok AND status IN ('accepted','amended','stopped','raised') AND coalesce((result->>'outstanding')::int,0)=0;
  line:=CASE status WHEN 'accepted' THEN '已受理，等待执行。' WHEN 'amended' THEN '已更新原任务的要求。'
    WHEN 'stopped' THEN CASE WHEN (result->>'outstanding')::int>0 THEN '已停止，已发出的操作仍待核对。' ELSE '已停止。' END
    WHEN 'stopped_before_raise' THEN '任务已停止，未加急。'
    WHEN 'closed' THEN '任务已结束。' WHEN 'dependency_failed' THEN '前项未受理，未加急。'
    WHEN 'delegate_unavailable' THEN '暂时无法交给其他搭档。' WHEN 'raised' THEN '已加急。'
    WHEN 'already_top' THEN '已在优先队列。' WHEN 'running' THEN '已在执行。'
    WHEN 'blocked' THEN CASE result->>'waiting_reason' WHEN 'approval' THEN '已记录加急，仍需批准。'
     WHEN 'paused' THEN '已记录加急，任务仍处于暂停状态。' ELSE '已记录加急，仍在等待。' END
    ELSE CASE op WHEN 'totop' THEN '未能加急。' WHEN 'stop' THEN '未能停止。' ELSE '当前无法受理这项工作。' END END;
  outcomes:=outcomes||jsonb_build_object(pos::text,result||jsonb_build_object('reply',line));
 END LOOP;
 RETURN jsonb_build_object('items',(SELECT jsonb_agg(value ORDER BY k::int) FROM jsonb_each(outcomes) v(k,value)),
  'silent',ok AND args->>'reply'='' AND jsonb_array_length(permit->'sources')=1,
  'confirmed',ok,
  'reply',CASE WHEN ok AND args->>'reply'<>'' THEN args->>'reply' ELSE (SELECT string_agg(CASE WHEN jsonb_array_length(args->'actions')>1 THEN (k::int+1)||'. ' ELSE '' END
   ||(value->>'reply'),chr(10) ORDER BY k::int) FROM jsonb_each(outcomes) v(k,value)) END);
END $$;
REVOKE EXECUTE ON FUNCTION app.submit_actions(run.runs,run.effects,jsonb,jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid; batch jsonb; quiet boolean:=false;
BEGIN
 SELECT * INTO STRICT m FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND kind='model' AND state='succeeded' AND receipt->>'finish'='tool_calls';
 SELECT * INTO STRICT f FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND call_id=cid AND kind='tool' AND executor='product' AND action='SendMessage'
 AND args_ref->>'model'=m.id::text FOR UPDATE;
 IF f.state='succeeded' THEN RETURN run.send_receipt(a.id,worker,a.claim_generation,req,cid); END IF;
 permit:=app.dm_manifest(a.root_id,a.session_id,m.args_ref->'spec')-'body';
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
 IF txt IS NULL OR btrim(txt)='' OR octet_length(txt)>32768 THEN RAISE check_violation; END IF;
 IF f.state<>'prepared' OR f.revision IS DISTINCT FROM expected OR f.cancel_requested_at IS NOT NULL
 OR f.dispatch_generation<>0 OR f.dispatch_evidence->>'reconciliation_only' IS DISTINCT FROM 'false'
 THEN RAISE SQLSTATE 'HS003'; END IF;
 UPDATE run.effects SET state='dispatching',dispatch_owner=worker,dispatch_until=least(a.claim_until,clock_timestamp()+interval '5 seconds'),
 dispatch_generation=dispatch_generation+1,revision=revision+1,
 dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',jsonb_build_array(jsonb_build_object(
 'phase','authorized','generation',1,'run',a.id,'at',clock_timestamp()))) WHERE id=f.id;
 IF quiet THEN
  result:=jsonb_build_object('schema_version',1,'answered',answered,'silent',true,'policy','on_completion','items',batch->'items');
 ELSE
 UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id,file_share)
 VALUES(a.tenant_id,room,n,'bot',(permit#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),
 txt,'published',f.id,f.originating_run_id,src,attachment) RETURNING * INTO msg;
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
 IF change_id IS NOT NULL THEN
  UPDATE app.dm_inputs i SET action_id=e.id FROM run.events e WHERE e.kind='requirements_changed'
   AND e.source='task' AND e.tenant_id=i.tenant_id AND i.source_id=change_id AND e.dedupe_key=change_id::text;
 END IF;
 RETURN result;
END $$;

SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.send_message(rid uuid,worker uuid,gen bigint,req uuid,cid text,txt text,head bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
<<receipt_value>>
DECLARE a run.runs; s run.sessions; receipt jsonb; sealed text;
 key text:='tool_result/'||replace(req::text,'-','')||'/'||cid; input text; t run.tasks;
BEGIN
 -- 原调用重放只读。旧写者不得提交另一份提议或重建动作。
 SELECT (f.args_ref#>>'{call,Arguments}')::jsonb->>'reply' INTO sealed FROM run.effects f
  WHERE f.originating_run_id=rid AND f.request_id=req AND f.call_id=cid AND f.state='succeeded'
   AND f.action='SendMessage' AND f.args_ref#>>'{call,Name}'='TaskAction';
 IF FOUND THEN
  receipt:=run.send_receipt(rid,worker,gen,req,cid);
  IF sealed IS DISTINCT FROM txt THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN receipt;
 END IF;
 a:=run.fence(rid,worker,gen);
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
 IF receipt ? 'message_id' OR receipt->>'silent'='true' THEN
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

-- 回执只读重验当前权限和原始输入。动作已改变任务索引，不以执行前的旧索引重跑决策。
CREATE FUNCTION app.verify_turn(root uuid,sid uuid,spec jsonb) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r run.root_scopes; auth jsonb; material jsonb;
BEGIN
 SELECT * INTO STRICT r FROM run.root_scopes WHERE id=root;
 auth:=r.authority_snapshot;
 IF auth->>'session' IS DISTINCT FROM sid::text OR app.dm_scope(r.tenant_id,(auth->>'room')::uuid,(auth->>'owner')::uuid)
   IS DISTINCT FROM auth-ARRAY['source','source_revision','source_hash'] OR NOT EXISTS(
   SELECT FROM app.grants WHERE id=(auth->>'grant')::uuid AND 'task.action'=ANY(actions))
 THEN RAISE insufficient_privilege; END IF;
 material:=app.turn_material(root,auth);
 IF material->'ids' IS DISTINCT FROM spec->'InputIDs' THEN RAISE insufficient_privilege; END IF;
END $$;
REVOKE EXECUTE ON FUNCTION app.verify_turn(uuid,uuid,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.verify_turn(uuid,uuid,jsonb) TO hisuda_execution;

SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.send_receipt(rid uuid,worker uuid,gen bigint,req uuid,cid text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; spec jsonb;
BEGIN
 SELECT x.* INTO STRICT f FROM run.effects x JOIN run.runs a ON a.id=x.originating_run_id
 WHERE a.id=rid AND a.claim_owner=worker AND a.claim_generation=gen AND x.request_id=req
 AND x.call_id=cid AND x.executor='product' AND x.action='SendMessage' AND x.state='succeeded';
 SELECT args_ref->'spec' INTO STRICT spec FROM run.effects WHERE id=(f.args_ref->>'model')::uuid AND kind='model';
 IF spec#>>'{ToolSpecs,0,Name}'='TaskAction' THEN
  PERFORM app.verify_turn(f.root_id,f.session_id,spec);
 ELSE PERFORM app.dm_manifest(f.root_id,f.session_id,spec); END IF;
 RETURN f.receipt;
END $$;

SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
