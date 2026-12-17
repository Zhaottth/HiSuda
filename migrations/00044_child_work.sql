-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,44)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;

-- 不标记旧孩子。只有新的独立会话在首次准入时写一次首启事实。
ALTER TABLE run.tasks ADD COLUMN first_run_id uuid, ADD COLUMN first_started_at timestamptz,
 ADD CHECK ((first_run_id IS NULL)=(first_started_at IS NULL) AND (first_run_id IS NULL OR kind='child')),
 ADD FOREIGN KEY(tenant_id,root_id,first_run_id) REFERENCES run.runs(tenant_id,root_id,id) DEFERRABLE INITIALLY DEFERRED;
CREATE UNIQUE INDEX first_work_run ON run.tasks(first_run_id) WHERE first_run_id IS NOT NULL;
CREATE FUNCTION run.keep_first_start() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
 IF OLD.first_run_id IS NOT NULL AND (OLD.first_run_id,OLD.first_started_at) IS DISTINCT FROM (NEW.first_run_id,NEW.first_started_at)
 THEN RAISE check_violation; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER keep_first_start BEFORE UPDATE OF first_run_id,first_started_at ON run.tasks FOR EACH ROW EXECUTE FUNCTION run.keep_first_start();
ALTER TABLE run.runs DROP CONSTRAINT runs_mode_check, ADD CONSTRAINT runs_mode_check CHECK (
 (mode='act' AND session_writer_epoch IS NOT NULL AND bot_lease_epoch IS NOT NULL) OR
 (mode='maintenance' AND session_writer_epoch IS NULL AND bot_lease_epoch IS NULL
  AND NOT foreground AND active_request_id IS NULL AND task_id IS NULL) OR
 (mode='work' AND session_writer_epoch IS NOT NULL AND bot_lease_epoch IS NULL AND NOT foreground AND task_id IS NOT NULL));
CREATE UNIQUE INDEX work_writer ON run.runs(session_id) WHERE state='active' AND mode='work';
-- 回退仅冻结领取。已发生的调用继续核实，保留已确认正文的交付权。
CREATE TABLE run.worker_gate(singleton boolean PRIMARY KEY CHECK(singleton),draining boolean NOT NULL,slots int NOT NULL DEFAULT 256 CHECK(slots BETWEEN 0 AND 256));
INSERT INTO run.worker_gate VALUES(true,false);
REVOKE ALL ON run.worker_gate FROM PUBLIC;
GRANT SELECT ON run.worker_gate TO hisuda_execution;

CREATE OR REPLACE FUNCTION app.queue_work(a run.runs,brief text,g app.grants) RETURNS run.tasks LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; data jsonb;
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
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
  payload,payload_hash,priority,deadline,foreground)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',t.id||'/0',
  data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),5,t.deadline,false);
 PERFORM pg_notify('hisuda_ready','');
 RETURN t;
END $$;

CREATE OR REPLACE FUNCTION app.submit_actions(a run.runs,m run.effects,permit jsonb,args jsonb) RETURNS jsonb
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
    ELSIF (CASE WHEN 'task.child'=ANY(g.actions) THEN m.receipt->>'child_protocol'='1'
      ELSE m.receipt->>'worker_available'='true' END) AND app.plan_allowed(a.root_id)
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

CREATE OR REPLACE FUNCTION app.request_cancel(t run.tasks) RETURNS jsonb
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE ids uuid[]; live uuid[]; a run.runs; open_items jsonb; r run.root_scopes;
 whole boolean:=t.kind='work' AND t.parent_id IS NULL;
 accepted boolean:=t.state IN ('ready','running','waiting');
BEGIN
 SELECT * INTO STRICT r FROM run.root_scopes WHERE id=t.root_id AND tenant_id=t.tenant_id FOR UPDATE;

 -- UNION 去重。目标必须能沿父链回到唯一 work，损坏的环、孤立分支一律不扩大范围。
 IF NOT EXISTS(WITH RECURSIVE parents(id,parent_id,kind) AS (
   SELECT t.id,t.parent_id,t.kind UNION
   SELECT x.id,x.parent_id,x.kind FROM run.tasks x JOIN parents p ON x.id=p.parent_id
    WHERE x.tenant_id=t.tenant_id AND x.root_id=t.root_id)
   SELECT FROM parents WHERE parent_id IS NULL AND kind='work') THEN RAISE SQLSTATE 'HS001'; END IF;
 WITH RECURSIVE branch(id) AS (
  SELECT t.id UNION
  SELECT x.id FROM run.tasks x JOIN branch b ON x.parent_id=b.id
   WHERE x.tenant_id=t.tenant_id AND x.root_id=t.root_id)
 SELECT array_agg(id) INTO ids FROM branch;
 PERFORM FROM run.tasks WHERE tenant_id=t.tenant_id AND root_id=t.root_id AND (whole OR id=ANY(ids))
  ORDER BY id FOR UPDATE;
 IF EXISTS(SELECT FROM run.tasks x WHERE x.tenant_id=t.tenant_id AND x.root_id=t.root_id
  AND (whole OR x.id=ANY(ids)) AND (x.authority_ref<>t.authority_ref OR x.owner_bot_id<>t.owner_bot_id
   OR (x.session_id<>t.session_id AND NOT EXISTS(
    SELECT FROM run.sessions s WHERE s.id=x.session_id AND s.kind='child' AND s.bot_id=t.owner_bot_id
     AND x.kind='child' AND s.scope_ref->>'task'=x.id::text AND s.scope_ref->>'root'=t.root_id::text)) OR x.request_hash<>t.request_hash OR NOT x.id=ANY(ids)))
 THEN RAISE insufficient_privilege; END IF;
 -- 另一控制或交付先提交时只报告当前事实，范围仍包括后代的待核项。
 IF accepted THEN
  IF r.state<>'active' OR r.cancel_epoch<>0 OR t.cancel_epoch<>0 OR t.deadline<=clock_timestamp()
  OR r.deadline<=clock_timestamp() THEN RAISE SQLSTATE 'HS001'; END IF;
  SELECT array_agg(id) INTO live FROM run.tasks WHERE id=ANY(ids) AND state IN ('ready','running','waiting');

  IF whole THEN
   UPDATE run.root_scopes SET state='cancelled',cancel_epoch=cancel_epoch+1,revision=revision+1,updated_at=clock_timestamp()
    WHERE id=t.root_id;
  END IF;
  -- 先围住任务，避免 finish_task、task_uncertain 在收回运行权时另外生成进度。
  -- 最后统一升 revision，由原 task_event 发布一次含真实 Run 终态的快照。
  UPDATE run.tasks SET state='cancelled',cancel_epoch=cancel_epoch+1,pause_requested_at=NULL,
   checkpoint=checkpoint-'pause_revision',next_check_at=NULL WHERE id=ANY(live);
  FOR a IN SELECT * FROM run.runs WHERE tenant_id=t.tenant_id AND root_id=t.root_id
   AND (whole OR task_id=ANY(ids)) AND state='active' ORDER BY id FOR UPDATE LOOP
   UPDATE run.runs SET state='cancelled',phase='stopped',ended_at=clock_timestamp(),updated_at=clock_timestamp(),
    revision=revision+1 WHERE id=a.id;
   UPDATE run.bot_leases SET owner_run_id=NULL,expires_at=NULL,epoch=epoch+1,revision=revision+1
    WHERE bot_tenant_id=t.tenant_id AND owner_run_id=a.id AND epoch=a.bot_lease_epoch;
   UPDATE run.sessions SET writer_owner=NULL,writer_until=NULL,writer_epoch=writer_epoch+1,revision=revision+1
    WHERE id=a.session_id AND writer_owner=a.id AND writer_epoch=a.session_writer_epoch;
  END LOOP;
  UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='cancelled',
   revision=revision+1,updated_at=clock_timestamp()
   WHERE tenant_id=t.tenant_id AND root_id=t.root_id AND (whole OR task_id=ANY(ids))
    AND state IN ('ready','claimed','parked') AND source<>'dm_cleanup';
  UPDATE app.approvals p SET state='revoked',revision=p.revision+1 FROM run.effects f
   WHERE p.effect_id=f.id AND p.tenant_id=t.tenant_id AND f.root_id=t.root_id AND (whole OR f.task_id=ANY(ids))
   AND (p.state='pending' OR p.state='approved' AND f.state='prepared');

  -- 已交给外部的尝试保留原代次。pending 保留回调合同，失去写者的派发转待核，账务按原触发器处理。
  UPDATE run.effects SET cancel_requested_at=clock_timestamp(),revision=revision+1,updated_at=clock_timestamp(),
   state=CASE WHEN state='prepared' THEN 'cancelled' WHEN state='dispatching' THEN 'unknown' ELSE state END,
   receipt=CASE WHEN state='prepared' THEN '{"schema_version":1,"proof":"unsent"}'::jsonb ELSE receipt END,
   permit_ref=CASE WHEN state='prepared' THEN NULL ELSE permit_ref END,
   dispatch_owner=CASE WHEN state='pending' THEN dispatch_owner END,
   dispatch_until=CASE WHEN state='pending' THEN dispatch_until END,
   next_check_at=CASE WHEN state='dispatching' THEN clock_timestamp() WHEN state<>'prepared' THEN next_check_at END
   WHERE tenant_id=t.tenant_id AND root_id=t.root_id AND (whole OR task_id=ANY(ids)) AND executor='runtime'
    AND state IN ('prepared','dispatching','pending','unknown') AND cancel_requested_at IS NULL;
  -- 产品执行者仍按原协议核查已派发项。已封帧或已经发生的站内发布不可撤回。
  UPDATE run.effects SET cancel_requested_at=clock_timestamp(),revision=revision+1,updated_at=clock_timestamp(),
   state=CASE WHEN state='prepared' THEN 'cancelled' ELSE state END,
   receipt=CASE WHEN state='prepared' THEN '{"schema_version":1,"proof":"unsent"}'::jsonb ELSE receipt END
   WHERE tenant_id=t.tenant_id AND root_id=t.root_id AND (whole OR task_id=ANY(ids)) AND executor='product'
    AND state IN ('prepared','dispatching','pending','unknown') AND cancel_requested_at IS NULL;
  UPDATE run.dispatch_scopes d SET active_admissions=(SELECT count(*) FROM run.occupancy o
   WHERE o.tenant_id=d.tenant_id AND o.consumer=d.consumer) WHERE d.tenant_id=t.tenant_id;
  UPDATE run.tasks SET revision=revision+1,updated_at=clock_timestamp() WHERE id=ANY(live);
  PERFORM pg_notify('hisuda_stop',CASE WHEN whole THEN t.root_id ELSE t.id END::text);
  PERFORM pg_notify('hisuda_ready','');
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('effect',id,'state',state) ORDER BY id),'[]') INTO open_items
  FROM run.effects WHERE tenant_id=t.tenant_id AND root_id=t.root_id AND (whole OR task_id=ANY(ids))
   AND state IN ('dispatching','pending','unknown');
 RETURN jsonb_build_object('scope',CASE WHEN whole THEN 'root' ELSE 'subtree' END,
  'revision',t.revision+accepted::int,
  'outstanding',jsonb_array_length(open_items),'stop_receipt',jsonb_build_object('version',1,
   'status',CASE WHEN accepted THEN 'accepted' ELSE t.state END,
   'cancel_epoch',t.cancel_epoch+accepted::int,'unresolved',open_items));
END $$;

-- 从有效 Run 统计占用。根、Bot、账户分别取更小的配置。预留不加首启。
CREATE FUNCTION app.child_capacity(t run.tasks) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM app.grants g JOIN run.root_scopes r ON r.id=t.root_id AND g.tenant_id=r.tenant_id
 WHERE g.id=(t.authority_ref->>'grant')::uuid AND g.revision=(t.authority_ref->>'revision')::bigint
 AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp() AND 'task.child'=ANY(g.actions)
 AND (SELECT count(*) FROM run.runs WHERE mode='work' AND state='active') < (SELECT slots FROM run.worker_gate)
 AND r.state='active' AND (r.children_started<least(r.max_children,8)
  OR EXISTS(SELECT FROM run.tasks prior WHERE prior.parent_id=t.id AND prior.state='ready' AND prior.first_run_id IS NOT NULL)) AND r.steps_used<r.max_steps
 AND (SELECT count(*) FROM run.runs a WHERE a.mode='work' AND a.root_id=r.id AND a.state='active')
   <least(3,coalesce((g.constraints->>'root_workers')::int,3))
 AND (SELECT count(*) FROM run.runs a JOIN run.sessions s ON s.id=a.session_id WHERE a.mode='work'
   AND s.bot_id=t.owner_bot_id AND a.state='active')<coalesce((g.constraints->>'bot_workers')::int,2)
 AND (SELECT count(*) FROM run.runs a WHERE a.mode='work' AND a.tenant_id=r.tenant_id AND a.state='active')
   <coalesce((g.constraints->>'account_workers')::int,1))
$$;
REVOKE EXECUTE ON FUNCTION app.child_capacity(run.tasks) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.child_capacity(run.tasks) TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;

CREATE OR REPLACE VIEW run.occupancy WITH (security_invoker=true) AS
 SELECT tenant_id,foreground,CASE WHEN source NOT IN ('composer_prediction','child_done') AND NOT payload @> '{"child":true}' THEN bot_id END AS bot_id,consumer FROM run.events
 WHERE state='claimed' AND claim_until>clock_timestamp()
 UNION ALL
 SELECT a.tenant_id,a.foreground,CASE WHEN a.mode='act' THEN s.bot_id END,'runtime' FROM run.runs a JOIN run.sessions s ON s.id=a.session_id
 WHERE a.state='active' AND a.claim_until>clock_timestamp()
 UNION ALL
 SELECT tenant_id,foreground,NULL::uuid,'product' FROM run.effects
 WHERE executor='product' AND state='dispatching' AND dispatch_until>clock_timestamp();

CREATE OR REPLACE FUNCTION run.pick(wanted uuid,worker uuid,p jsonb)
 RETURNS TABLE(event_id uuid,generation bigint,reason text)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; lane text; scope run.dispatch_scopes; e run.events;
 cap int:=(p->>'Capacity')::int; instant timestamptz:=clock_timestamp(); active boolean; demand int;
 child boolean:=p @> '{"Child":true,"DM":true}' AND session_user='hisuda_runtime';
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
    WHEN child THEN q.source='child_done' OR q.source='dm' AND q.kind='task_resume' AND q.payload @> '{"child":true}'
    WHEN p @> '{"DM":true}' THEN q.source='dm' AND NOT q.payload @> '{"child":true}'
    ELSE q.source NOT IN ('dm','composer_prediction','child_done') END) AND q.available_at<=instant
 AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant)))
 ORDER BY CASE WHEN coalesce(last_served_at<instant-interval '1 minute',d.created_at>(SELECT min(ds.last_served_at) FROM run.dispatch_scopes ds WHERE ds.consumer=lane)) THEN greatest(virtual_finish,frontier) ELSE virtual_finish END,
 last_served_at NULLS FIRST,d.tenant_id FOR UPDATE SKIP LOCKED LIMIT 64 LOOP
  SELECT count(*) INTO scope.active_admissions FROM run.occupancy WHERE tenant_id=scope.tenant_id AND consumer=lane;
  IF scope.active_admissions+(CASE WHEN child OR p @> '{"Prediction":true}' THEN 1 ELSE 0 END)>=scope.admission_limit THEN reason:='tenant_capacity';CONTINUE; END IF;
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
    WHEN child THEN q.source='child_done' OR q.source='dm' AND q.kind='task_resume' AND q.payload @> '{"child":true}'
    WHEN p @> '{"DM":true}' THEN q.source='dm' AND NOT q.payload @> '{"child":true}'
    ELSE q.source NOT IN ('dm','composer_prediction','child_done') END) AND q.tenant_id=scope.tenant_id AND q.available_at<=instant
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
   IF e.deadline<=instant OR NOT child AND e.created_at+make_interval(secs=>(p->>'Wait')::int)<=instant OR
   EXISTS(SELECT FROM run.root_scopes WHERE id=e.root_id AND (state<>'active' OR deadline<=instant)) THEN
    UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='deadline_or_closed' WHERE id=e.id;
    CONTINUE;
   END IF;
   IF child AND e.source<>'child_done' AND (
     (SELECT count(*) FROM run.effects WHERE kind='model' AND state IN ('dispatching','unknown','pending')) >=
      (p->>'Models')::int-least((p->>'Max')::int,greatest((p->>'Min')::int,demand))
     OR (SELECT draining FROM run.worker_gate)
     OR NOT EXISTS(SELECT FROM run.tasks t WHERE t.id=e.task_id AND app.child_capacity(t))
     OR EXISTS(SELECT FROM run.runs a WHERE a.root_id=e.root_id AND a.state='active' AND a.mode='act')) THEN
    reason:='child_capacity';CONTINUE;
   END IF;
   IF lane='runtime' AND NOT child AND (EXISTS(SELECT FROM run.occupancy WHERE bot_id=e.bot_id AND consumer=lane) OR EXISTS(SELECT FROM run.bot_leases WHERE bot_id=e.bot_id AND expires_at>instant)) THEN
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

-- 会话与任务必须同时属于获准的根，子会话不取得 BotLease。
CREATE FUNCTION run.child_live(rid uuid,worker uuid,gen bigint) RETURNS boolean LANGUAGE sql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.runs a JOIN run.sessions s ON s.id=a.session_id AND s.writer_owner=a.id
 JOIN run.tasks c ON c.id=a.task_id JOIN run.tasks t ON t.id=c.parent_id
 JOIN run.root_scopes r ON r.id=a.root_id
 WHERE a.id=rid AND a.mode='work' AND a.state='active' AND s.kind='child' AND s.writer_epoch=a.session_writer_epoch
 AND s.scope_ref->>'task'=c.id::text AND s.scope_ref->>'root'=r.id::text
 AND c.state='running' AND c.cancel_epoch=0 AND t.state='running' AND t.cancel_epoch=0
 AND t.pause_requested_at IS NULL AND c.pause_requested_at IS NULL
 AND a.claim_owner=worker AND a.claim_generation=gen AND r.state='active' AND r.cancel_epoch=a.root_cancel_epoch
 AND least(s.writer_until,a.claim_until,r.deadline,t.deadline,c.deadline)>clock_timestamp()
 AND app.work_allowed(r.id))
$$;
REVOKE EXECUTE ON FUNCTION run.child_live(uuid,uuid,bigint) FROM PUBLIC;

CREATE OR REPLACE FUNCTION run.fence(rid uuid, worker uuid, gen bigint) RETURNS run.runs
LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; g run.root_scopes; a run.runs;
BEGIN
 IF EXISTS(SELECT FROM run.runs WHERE id=rid AND mode='work') THEN
  SELECT * INTO STRICT a FROM run.runs WHERE id=rid;
  PERFORM FROM run.root_scopes WHERE id=a.root_id FOR UPDATE;
  PERFORM app.lock_budget(a.tenant_id);
  PERFORM FROM run.tasks WHERE root_id=a.root_id ORDER BY id FOR UPDATE;
  SELECT * INTO STRICT a FROM run.runs WHERE id=rid FOR UPDATE;
  IF NOT run.child_live(rid,worker,gen) THEN RAISE SQLSTATE 'HS002'; END IF;
  RETURN a;
 END IF;
 s:=run.run_session(rid);
 SELECT * INTO STRICT a FROM run.runs WHERE id=rid AND session_id=s.id;
 IF s.scope_ref->>'purpose'='personal' THEN
  SELECT (authority_snapshot->>'room')::uuid INTO STRICT s.room_id FROM run.root_scopes WHERE id=a.root_id;
 END IF;
 g:=run.lock_scope(s,a.root_id);
 SELECT r.* INTO a FROM run.runs r JOIN run.bot_leases b ON b.owner_run_id=r.id
 JOIN run.sessions v ON v.writer_owner=r.id AND v.bot_id=b.bot_id AND v.id=r.session_id
 WHERE r.id=rid AND r.state='active' AND r.claim_owner=worker AND r.claim_generation=gen
 AND g.state='active' AND g.cancel_epoch=r.root_cancel_epoch
 AND b.epoch=r.bot_lease_epoch AND v.writer_epoch=r.session_writer_epoch
 AND least(b.expires_at,v.writer_until,r.claim_until,g.deadline)>clock_timestamp() FOR UPDATE OF r;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 RETURN a;
END $$;

CREATE OR REPLACE FUNCTION run.running(rid uuid,worker uuid,gen bigint) RETURNS boolean
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT CASE WHEN EXISTS(SELECT FROM run.runs WHERE id=rid AND mode='work')
 THEN run.child_live(rid,worker,gen) ELSE EXISTS(SELECT FROM run.run_session(rid) s JOIN run.runs r ON r.session_id=s.id
 JOIN run.root_scopes g ON g.id=r.root_id JOIN run.bot_leases b ON b.bot_id=s.bot_id
 WHERE r.id=rid AND r.claim_owner=worker AND r.claim_generation=gen AND r.state='active'
 AND NOT EXISTS(SELECT FROM run.effects x WHERE x.originating_run_id=r.id AND x.action='SendMessage'
 AND x.kind='product' AND x.receipt->>'reason'='user_interruption')
 AND g.state='active' AND r.root_cancel_epoch=g.cancel_epoch AND s.writer_owner=rid AND b.owner_run_id=rid
 AND s.writer_epoch=r.session_writer_epoch AND b.epoch=r.bot_lease_epoch
 AND least(r.claim_until,b.expires_at,s.writer_until,g.deadline)>clock_timestamp()) END
$$;

CREATE OR REPLACE FUNCTION run.read_task_context(rid uuid,worker uuid,gen bigint,ref uuid,rev bigint,parts uuid[],pos int,lim int)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen);
BEGIN
 IF a.mode='work' THEN
  SELECT t.id,t.session_id INTO STRICT a.task_id,a.session_id FROM run.tasks c JOIN run.tasks t ON t.id=c.parent_id
   WHERE c.id=a.task_id AND c.kind='child' AND t.checkpoint->'constraint_revision'=c.checkpoint->'constraint_revision'
    AND t.authority_ref=c.authority_ref AND t.owner_bot_id=c.owner_bot_id;
 END IF;
 RETURN app.context_page(a,ref,rev,parts,pos,lim);
END $$;

CREATE OR REPLACE FUNCTION run.begin_attempt(rid uuid,worker uuid,gen bigint,op text,rev bigint,p jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.effect_fence(rid,worker,gen); f run.effects; t run.tasks; aid uuid;
BEGIN
 IF a.task_id IS NOT NULL THEN
  SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND state IN ('running','waiting') AND cancel_epoch=0 AND pause_requested_at IS NULL FOR UPDATE;
  IF t.state='waiting' THEN RETURN -1; END IF;
  IF a.mode='work' THEN
   IF NOT EXISTS(SELECT FROM run.effects WHERE operation_key=op AND originating_run_id=a.id
      AND kind='model' AND args_ref#>>'{spec,Purpose}'='work') THEN RAISE insufficient_privilege; END IF;
  ELSE PERFORM app.dm_manifest(a.root_id,a.session_id,NULL); END IF;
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
DECLARE e run.events; s run.sessions; a run.runs; t run.tasks; f run.effects; extra uuid; q run.events;
BEGIN
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND source='dm' AND NOT payload @> '{"child":true}' AND consumer='runtime' AND state='claimed'
 AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
 s:=run.input_session(ev);
 BEGIN
  manifest:=app.dm_manifest(e.root_id,s.id,NULL);
  IF manifest#>>'{request_source_manifest,account}' IS DISTINCT FROM account
  OR e.kind<>'task_resume' AND ((manifest#>>'{request_source_manifest,source}')||coalesce('/'||(manifest#>>'{request_source_manifest,turn}'),'') IS DISTINCT FROM e.dedupe_key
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
 IF e.kind='input' AND NOT manifest->'request_source_manifest' ? 'personal_group' THEN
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

CREATE OR REPLACE FUNCTION run.prepared_model(rid uuid,worker uuid,gen bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen);
BEGIN
 IF EXISTS(SELECT FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND executor='runtime' AND state IN ('unknown','pending','dispatching')
 AND NOT (state='unknown' AND kind='model' AND EXISTS (SELECT FROM run.history_entries h
 WHERE h.session_id=a.session_id AND h.request_id=run.effects.request_id AND h.entry_kind='model_response' AND h.body->>'state'='interrupted'))) THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN (SELECT args_ref->'spec' FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND executor='runtime' AND kind='model' AND state='prepared');
END $$;

GRANT EXECUTE ON FUNCTION run.write_fact(run.sessions,uuid,uuid,uuid,text,jsonb) TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;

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
     AND encode(sha256(convert_to(s#>>'{Messages,1,content}','UTF8')),'hex')=v.sha256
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
    AND h.redacted_at IS NULL AND h.body#>>'{message,content}'=txt AND h.body_hash=encode(sha256(convert_to(h.body::text,'UTF8')),'hex'))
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
  SELECT * INTO f FROM run.effects WHERE id=(ref->>'id')::uuid AND (task_id=t.id OR
    (t.checkpoint @> '{"worker":true}' AND ref->>'kind'='delivery' AND EXISTS(
     SELECT FROM run.tasks c WHERE c.id=run.effects.task_id AND c.parent_id=t.id AND c.state='succeeded'
     AND c.authority_ref=t.authority_ref AND c.checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision')))
    AND state='succeeded' AND kind='tool';
  IF FOUND AND ((ref->>'kind'='tool' AND f.tool_name='multiply_integers' AND f.receipt ? 'product'
    AND f.continuation_state->'constraint_revision'=t.checkpoint->'constraint_revision')
   OR (ref->>'kind'='delivery' AND f.action='SendMessage' AND EXISTS(SELECT FROM app.publications WHERE effect_id=f.id)))
  THEN RETURN 'observed'; END IF;
 END IF;
 RAISE SQLSTATE 'HP003';
END $$;

-- 成果只写回父任务。与原发布、可见事件和最终回执一起提交。
CREATE FUNCTION app.deliver_child(t run.tasks,e run.events,worker uuid) RETURNS void
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs; m run.effects; c run.tasks; txt text; args jsonb; d text; proof jsonb; f uuid;
BEGIN
 SELECT * INTO STRICT c FROM run.tasks WHERE id=(e.payload->>'child')::uuid AND parent_id=t.id AND state='succeeded'
  AND checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' AND authority_ref=t.authority_ref;
 SELECT * INTO STRICT a FROM run.runs WHERE id=(e.payload->>'run')::uuid AND task_id=c.id AND mode='work' AND state='succeeded';
 SELECT * INTO STRICT m FROM run.effects WHERE originating_run_id=a.id AND kind='model' AND state='succeeded';
 SELECT body#>>'{message,content}' INTO STRICT txt FROM run.history_entries
  WHERE run_id=a.id AND entry_kind='model_response' AND request_id=m.request_id AND body->>'state'='completed';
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
REVOKE EXECUTE ON FUNCTION app.deliver_child(run.tasks,run.events,uuid) FROM PUBLIC;

CREATE FUNCTION run.admit_child(ev uuid,worker uuid,gen bigint,account text)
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
  OR NOT EXISTS(SELECT FROM run.effects f WHERE f.root_id=t.root_id AND f.action='SendMessage' AND f.state='succeeded'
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
  IF e.payload->>'state'='succeeded' AND (e.payload->>'revision')::bigint=requirements THEN
   PERFORM app.deliver_child(t,e,worker);
   UPDATE run.root_scopes SET state='closed',revision=revision+1 WHERE id=t.root_id AND state='active'
    AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=t.root_id AND state IN ('waiting','running','ready'));
  ELSE
   UPDATE run.tasks SET state='failed',revision=revision+1 WHERE id=t.id AND state='running';
  END IF;
 ELSE
  IF t.state<>'ready' OR t.wait_generation<>(e.payload->>'generation')::bigint
    OR EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id AND state<>'ready')
    OR EXISTS(SELECT FROM run.effects WHERE root_id=t.root_id AND state IN ('unknown','dispatching','pending'))
   THEN RAISE SQLSTATE 'HS003'; END IF;
  expiry:=least(t.deadline,clock_timestamp()+interval '15 seconds');
  rid:=uuidv7();
  SELECT coalesce(max(claim_generation),0)+1 INTO run_gen FROM run.runs WHERE root_id=t.root_id;
  SELECT * INTO c FROM run.tasks WHERE parent_id=t.id AND kind='child' AND state='ready' AND first_run_id IS NOT NULL
    AND authority_ref=t.authority_ref AND checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' FOR UPDATE;
  IF FOUND THEN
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
  UPDATE run.tasks SET state='running',wait_spec=NULL,revision=revision+1 WHERE id=t.id;
  data:=jsonb_build_object('kind','user_input','input',src,'mode','direct','message',jsonb_build_object('role','user','content',src));
  IF s.next_seq=1 THEN head:=run.write_fact(s,rid,t.root_id,ev,'input/'||src,data);
  ELSE head:=s.next_seq; END IF;
 END IF;
 UPDATE run.events SET state='done',claim_owner=NULL,claim_until=NULL,revision=revision+1 WHERE id=ev;
 RETURN NEXT;
END $$;
REVOKE EXECUTE ON FUNCTION run.admit_child(uuid,uuid,bigint,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION run.admit_child(uuid,uuid,bigint,text) TO hisuda_runtime;
SET LOCAL ROLE hisuda_execution;

CREATE OR REPLACE FUNCTION run.task_attempt() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks;
BEGIN
 IF TG_OP='INSERT' THEN
  SELECT task_id INTO NEW.task_id FROM run.runs WHERE id=NEW.originating_run_id AND root_id=NEW.root_id;
  RETURN NEW;
 END IF;
 IF OLD.task_id IS DISTINCT FROM NEW.task_id THEN RAISE check_violation; END IF;
 IF NEW.task_id IS NULL OR OLD.state<>'prepared' OR NEW.state<>'dispatching' THEN RETURN NEW; END IF;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=NEW.task_id AND (state='running'
  OR kind='child' AND state='succeeded' AND NEW.executor='product' AND NEW.action='SendMessage'
   AND EXISTS(SELECT FROM run.tasks p WHERE p.id=run.tasks.parent_id AND p.state='running' AND p.pause_requested_at IS NULL)) AND pause_requested_at IS NULL
 AND deadline>clock_timestamp() FOR UPDATE;
 IF NEW.executor='runtime' THEN
  IF (t.checkpoint#>>'{limits,steps_used}')::int>=(t.checkpoint#>>'{limits,max_steps}')::int THEN RAISE SQLSTATE 'HS005'; END IF;
  UPDATE run.tasks SET checkpoint=jsonb_set(checkpoint,'{limits}',checkpoint->'limits'||jsonb_build_object(
   'steps_used',(checkpoint#>>'{limits,steps_used}')::int+1,'last_attempt_key',NEW.operation_key||'/'||NEW.dispatch_generation))
   WHERE id=t.id;
 END IF;
 RETURN NEW;
END $$;

-- 只在完全没有尝试记录时沿原事件恢复。已有尝试（含未核实结果）一律留待对账。
CREATE FUNCTION run.reap_child() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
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
    'help_key',id||'/reentry','deadline',deadline) WHERE id IN (c.id,t.id);
   UPDATE run.events SET state='ready',revision=revision+1,available_at=clock_timestamp() WHERE id=a.event_refs[1] AND state='done';
  ELSE
   UPDATE run.effects SET state='unknown',dispatch_until=NULL,dispatch_owner=NULL,revision=revision+1,
    next_check_at=clock_timestamp() WHERE originating_run_id=a.id AND state='dispatching';
   PERFORM run.attend(c,'verification_required');
   PERFORM run.attend(t,'verification_required');
  END IF;
 END LOOP;
END $$;
REVOKE EXECUTE ON FUNCTION run.reap_child() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION run.reap_child() TO hisuda_runtime;

CREATE OR REPLACE FUNCTION run.close_success() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 -- 工作者成功不代表父任务已交付。
 IF NEW.mode='work' THEN RETURN NEW; END IF;
 UPDATE run.root_scopes SET state='closed',revision=revision+1 WHERE id=NEW.root_id AND state='active'
 AND NOT EXISTS(SELECT FROM run.events WHERE root_id=NEW.root_id AND state IN ('ready','claimed','parked'))
 AND NOT EXISTS(SELECT FROM run.history_entries h JOIN run.sessions s ON s.id=h.session_id
  WHERE h.root_id=NEW.root_id AND h.entry_kind='user_input' AND NOT s.input_watermarks->'processed' ? (h.body->>'input'));
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION run.finish_task() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE c run.tasks; data jsonb;
BEGIN
 IF NEW.mode='work' THEN
  UPDATE run.tasks SET state=CASE WHEN NEW.state='succeeded' AND EXISTS(
    SELECT FROM run.effects f JOIN run.history_entries h ON h.run_id=NEW.id AND h.request_id=f.request_id
     WHERE f.originating_run_id=NEW.id AND f.kind='model' AND f.state='succeeded' AND f.receipt->>'finish'='stop'
       AND h.entry_kind='model_response' AND h.body->>'state'='completed') THEN 'succeeded' ELSE 'failed' END,
   revision=revision+1 WHERE id=NEW.task_id AND state='running' RETURNING * INTO c;
  IF FOUND THEN
   data:=jsonb_build_object('schema_version',1,'child',c.id,'run',NEW.id,'revision',c.checkpoint->'constraint_revision','state',c.state);
   INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
    payload,payload_hash,priority,deadline,foreground)
   VALUES(c.tenant_id,c.root_id,c.parent_id,c.tenant_id,c.owner_bot_id,'runtime','child_done','terminal',c.id::text,
    data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),4,c.deadline,false);
  END IF;
  RETURN NEW;
 END IF;
 UPDATE run.tasks SET state=CASE WHEN NEW.state='succeeded' AND EXISTS(SELECT FROM run.effects
   WHERE task_id=NEW.task_id AND action='SendMessage' AND state='succeeded') THEN 'succeeded'
   WHEN NEW.state='cancelled' THEN 'cancelled' ELSE 'failed' END,
   revision=revision+1,updated_at=clock_timestamp(),next_check_at=NULL WHERE id=NEW.task_id AND state='running';
 RETURN NEW;
END $$;

SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
