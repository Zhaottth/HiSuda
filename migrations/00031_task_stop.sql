-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31]::bigint[]
$$;

CREATE OR REPLACE FUNCTION run.record_task_result(eid uuid,worker uuid,attempt bigint,handle text,outcome text,value bigint)
 RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; f run.effects; g run.root_scopes; evidence jsonb; data jsonb; args jsonb; sender uuid;
BEGIN
 SELECT r.* INTO STRICT g FROM run.root_scopes r JOIN run.effects x ON x.root_id=r.id WHERE x.id=eid FOR UPDATE OF r;
 -- 子任务回执只能写回原效果绑定的任务，不能按根选 work。
 SELECT y.* INTO STRICT t FROM run.tasks y JOIN run.effects x
 ON (x.tenant_id,x.root_id,x.task_id)=(y.tenant_id,y.root_id,y.id)
 WHERE x.id=eid AND y.root_id=g.id FOR UPDATE OF y;
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND task_id=t.id AND tool_name='multiply_integers'
  AND external_ref=handle AND continuation_state->>'owner'=worker::text AND dispatch_generation=attempt FOR UPDATE;
 IF outcome IS NULL OR outcome NOT IN ('succeeded','failed','cancelled','unknown') OR (outcome='succeeded')<>(value IS NOT NULL)
 THEN RAISE check_violation; END IF;
 IF value IS NOT NULL THEN
  args:=(f.args_ref#>>'{call,Arguments}')::jsonb;
  IF value IS DISTINCT FROM (args->>'a')::bigint*(args->>'b')::bigint THEN RAISE check_violation; END IF;
 END IF;
 evidence:=jsonb_strip_nulls(jsonb_build_object('schema_version',1,'state',outcome,'product',value,'generation',attempt));
 -- 超过原派发期限或已转待核的停止项只追加原尝试证据，不再写状态、计划或费用。
 IF f.cancel_requested_at IS NOT NULL AND outcome<>'unknown'
 AND (f.state='unknown' OR f.state='pending' AND f.dispatch_until<=clock_timestamp()) THEN
  SELECT (item->>'run')::uuid INTO STRICT sender FROM jsonb_array_elements(f.dispatch_evidence->'events') item
   WHERE item->>'phase'='authorized' AND item->>'generation'=attempt::text;
  RETURN run.late_fact(f.operation_key,attempt,sender,worker,evidence);
 END IF;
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
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 仅供下方两个核权入口使用。锁序与 run.lock_scope 一致，按根串行裁决停止与完成。
CREATE FUNCTION app.lock_task_control(seed run.tasks) RETURNS run.tasks
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r run.root_scopes; t run.tasks;
BEGIN
 PERFORM FROM app.rooms WHERE tenant_id=seed.tenant_id AND id=(seed.authority_ref->>'room')::uuid FOR UPDATE;
 SELECT * INTO STRICT r FROM run.root_scopes WHERE tenant_id=seed.tenant_id AND id=seed.root_id FOR UPDATE;
 PERFORM app.lock_budget(r.tenant_id);
 PERFORM FROM run.dispatch_scopes WHERE tenant_id=r.tenant_id ORDER BY consumer FOR UPDATE;
 PERFORM FROM run.bot_leases WHERE bot_id=seed.owner_bot_id FOR UPDATE;
 PERFORM FROM run.sessions WHERE id=seed.session_id FOR UPDATE;
 SELECT * INTO STRICT t FROM run.tasks WHERE tenant_id=r.tenant_id AND root_id=r.id AND id=seed.id FOR UPDATE;
 IF t.authority_ref IS DISTINCT FROM r.authority_snapshot OR t.authority_ref IS DISTINCT FROM seed.authority_ref
 OR t.owner_bot_id::text IS DISTINCT FROM t.authority_ref->>'bot'
 OR t.session_id::text IS DISTINCT FROM t.authority_ref->>'session'
 OR t.request_hash<>encode(sha256(convert_to(t.authority_ref::text,'UTF8')),'hex')
 THEN RAISE insufficient_privilege; END IF;
 RETURN t;
END $$;

-- 范围只从锁内的任务关系推导。当前受限私聊没有跨 Bot、跨受众的委派授权。
CREATE FUNCTION app.request_cancel(t run.tasks) RETURNS jsonb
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
   OR x.session_id<>t.session_id OR x.request_hash<>t.request_hash OR NOT x.id=ANY(ids)))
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

CREATE OR REPLACE FUNCTION app.manage_task(token bytea,tid uuid,k text,action text,expected bigint,pause bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'task.plan',NULL); t run.tasks; data jsonb; stored jsonb;
BEGIN
 IF k IS NULL OR length(k) NOT BETWEEN 1 AND 96 OR action IS NULL OR action NOT IN ('pause','resume','cancel')
 OR expected IS NULL OR expected<1 OR (action='resume')<>(pause IS NOT NULL) THEN RAISE check_violation; END IF;
 PERFORM app.task_feed(token,tid,NULL);
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND tenant_id=g.tenant_id;
 t:=app.lock_task_control(t);
 PERFORM app.task_feed(token,tid,NULL);
 data:=jsonb_build_object('schema_version',1,'task',tid,'action',action,'expected_revision',expected,'pause_revision',pause);
 SELECT payload INTO stored FROM run.events WHERE tenant_id=t.tenant_id AND source='task_control' AND dedupe_key=k;
 IF FOUND THEN
  IF stored-ARRAY['revision','scope','outstanding','stop_receipt']<>data THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN stored;
 END IF;
 IF NOT (action='cancel' AND t.state IN ('succeeded','failed','cancelled')) AND
 (t.revision IS DISTINCT FROM expected OR t.state NOT IN ('waiting','ready','running') OR t.deadline<=clock_timestamp()
 OR action='resume' AND (t.pause_requested_at IS NULL OR t.checkpoint->>'pause_revision' IS DISTINCT FROM pause::text)
 OR action='pause' AND t.pause_requested_at IS NOT NULL) THEN RAISE SQLSTATE 'HS001'; END IF;
 IF action='cancel' THEN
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

-- 只消费服务端已签发的当次许可。凭据只存摘要，模型无权登记事件或选择停止依据。
-- 本迁移不签发许可、不注册模型工具。无策略、无进展版本或仅静默时拒绝。
CREATE FUNCTION app.stop_inspected(inspection uuid,proof bytea,tid uuid) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; t run.tasks; p jsonb; rule jsonb; answer jsonb; reason text; key text;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test' OR NOT run.schema_ready()
 OR proof IS NULL OR octet_length(proof)<>32 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO e FROM run.events WHERE id=inspection AND source='task_inspection' AND kind='stop_permit'
  AND state='done' AND consumer='runtime' AND task_id IS NOT NULL AND dedupe_key=encode(sha256(proof),'hex');
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 p:=e.payload;
 IF tid IS DISTINCT FROM e.task_id THEN reason:='target_mismatch';
 ELSIF e.deadline IS NULL OR e.deadline<=clock_timestamp() THEN reason:='expired';
 ELSE
  BEGIN
   SELECT * INTO STRICT t FROM run.tasks WHERE tenant_id=e.tenant_id AND root_id=e.root_id AND id=e.task_id
    AND owner_bot_id=e.bot_id AND kind='child' AND parent_id IS NOT NULL;
   IF app.dm_scope(t.tenant_id,(t.authority_ref->>'room')::uuid,(t.authority_ref->>'owner')::uuid)
     IS DISTINCT FROM t.authority_ref-ARRAY['source','source_revision','source_hash'] THEN RAISE insufficient_privilege; END IF;
   t:=app.lock_task_control(t);
   SELECT constraints->'inspection_stop' INTO STRICT rule FROM app.grants
    WHERE tenant_id=e.tenant_id AND id=(t.authority_ref->>'grant')::uuid AND revision=(t.authority_ref->>'revision')::bigint
    AND revoked_at IS NULL AND expires_at>clock_timestamp() AND actions @> ARRAY['task.work','task.inspect.stop']
    FOR SHARE;
   -- 单目标巡检凭据不能代停父任务、兄弟或任何未受检分配。
   IF EXISTS(SELECT FROM run.tasks WHERE tenant_id=t.tenant_id AND root_id=t.root_id AND parent_id=t.id)
    OR NOT EXISTS(SELECT FROM app.messages m JOIN app.room_members h ON h.room_id=m.room_id AND h.user_id=m.sender_id
     WHERE m.tenant_id=t.tenant_id AND m.id=(t.goal->>'source')::uuid AND m.room_id=(t.authority_ref->>'room')::uuid
     AND m.sender_kind='user' AND m.sender_id=(t.authority_ref->>'owner')::uuid AND m.state='published'
     AND m.seq>=h.joined_seq AND m.message_revision=(t.goal->>'revision')::bigint
     AND encode(sha256(convert_to(m.body,'UTF8')),'hex')=t.goal->>'digest' FOR SHARE OF m,h)
   THEN reason:='denied';
   ELSIF e.deadline<=clock_timestamp() THEN reason:='expired';
   ELSIF rule IS NULL OR p->>'reason' IS DISTINCT FROM 'repeated_tool_error' OR p->'rule' IS DISTINCT FROM rule
    OR p->>'grant_revision' IS DISTINCT FROM t.authority_ref->>'revision' THEN reason:='denied';
   ELSE
    SELECT payload INTO answer FROM run.events WHERE tenant_id=e.tenant_id AND task_id=t.id
     AND source='inspection_control' AND dedupe_key=inspection::text;
    IF FOUND THEN RETURN answer; END IF;
    IF t.state<>'running' OR t.pause_requested_at IS NOT NULL OR t.wait_spec IS NOT NULL
     OR t.revision::text IS DISTINCT FROM p->>'task_revision' OR t.cancel_epoch::text IS DISTINCT FROM p->>'cancel_epoch'
     OR t.checkpoint->>'progress_revision' IS NULL OR t.checkpoint->'progress_revision' IS DISTINCT FROM p->'progress_revision'
     OR app.pending_input(t) OR EXISTS(SELECT FROM app.approvals v JOIN run.effects f ON f.id=v.effect_id
        WHERE f.task_id=t.id AND v.state='pending')
     OR NOT EXISTS(SELECT FROM run.runs a JOIN run.root_scopes z ON z.id=a.root_id
      JOIN run.bot_leases b ON b.owner_run_id=a.id AND b.epoch=a.bot_lease_epoch AND b.bot_id=t.owner_bot_id
      JOIN run.sessions s ON s.writer_owner=a.id AND s.writer_epoch=a.session_writer_epoch AND s.id=t.session_id
      WHERE a.task_id=t.id AND a.mode='act' AND a.state='active' AND a.id::text=p->>'run'
      AND a.claim_generation::text=p->>'generation' AND z.state='active' AND z.cancel_epoch=a.root_cancel_epoch
      AND least(a.claim_until,b.expires_at,s.writer_until,z.deadline,t.deadline)>clock_timestamp())
     THEN reason:='stale';
    ELSIF rule->>'failure_key' IS NULL OR rule->>'failure_key' IS DISTINCT FROM t.checkpoint#>>'{limits,failure_key}'
     OR (rule->>'minimum')::int IS NULL OR (rule->>'minimum')::int<1
     OR coalesce((t.checkpoint#>>'{limits,failure_streak}')::int,0)<(rule->>'minimum')::int
     THEN reason:='no_evidence';
    ELSE
     answer:=app.request_cancel(t)||jsonb_build_object('schema_version',1,'task',t.id,'action','cancel',
      'reason',p->>'reason','expected_revision',t.revision);
    END IF;
   END IF;
  EXCEPTION WHEN insufficient_privilege OR no_data_found OR SQLSTATE 'HS001' THEN reason:='denied';
  END;
 END IF;
 key:=inspection::text;
 IF reason IS NOT NULL THEN
  key:=key||'/'||reason;
  answer:=jsonb_build_object('schema_version',1,'status','rejected','reason',reason);
 END IF;
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(e.tenant_id,e.root_id,e.task_id,e.tenant_id,e.bot_id,'runtime','inspection_control',
  CASE WHEN reason IS NULL THEN 'cancel' ELSE 'rejected' END,key,answer,encode(sha256(convert_to(answer::text,'UTF8')),'hex'),'done')
 ON CONFLICT(tenant_id,source,dedupe_key) DO NOTHING;
 RETURN answer;
END $$;
GRANT EXECUTE ON FUNCTION app.stop_inspected(uuid,bytea,uuid) TO hisuda_runtime;
-- +goose StatementEnd
