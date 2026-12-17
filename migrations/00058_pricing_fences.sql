-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,58)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 同主体、同单位的左闭右开窗口不可重叠。空窗也要串行，不依靠不存在的行锁。
CREATE FUNCTION app.check_quota_window() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended(NEW.tenant_id::text,2001));
 IF EXISTS(SELECT FROM app.quota_periods q WHERE q.tenant_id=NEW.tenant_id AND q.beneficiary_kind=NEW.beneficiary_kind
   AND q.beneficiary_id=NEW.beneficiary_id AND q.quota_key=NEW.quota_key AND q.unit=NEW.unit
   AND q.id<>NEW.id AND q.period_start<NEW.period_end AND NEW.period_start<q.period_end)
 THEN RAISE check_violation; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER quota_window BEFORE INSERT OR UPDATE OF tenant_id,beneficiary_kind,beneficiary_id,quota_key,unit,period_start,period_end
 ON app.quota_periods FOR EACH ROW EXECUTE FUNCTION app.check_quota_window();

-- 同一主体的变更与预留共用锁顺序。没有新套餐时保留原开发合同。
CREATE OR REPLACE FUNCTION app.lock_budget(t uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended(t::text,2001));
 PERFORM FROM app.entitlements WHERE tenant_id=t AND (grant_key='dev-model' OR plan_ref IS NOT NULL AND state='active')
   ORDER BY id FOR SHARE;
 PERFORM FROM app.ledger_accounts WHERE tenant_id=t ORDER BY id FOR UPDATE;
 PERFORM FROM app.quota_periods WHERE tenant_id=t ORDER BY id FOR UPDATE;
END $$;

-- 陪伴池不接受附件、旧工作推理或带业务工具的请求，失败连同开窗一起回滚。
CREATE FUNCTION app.check_chat_hold() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; spec jsonb;
BEGIN
 SELECT * INTO STRICT f FROM run.effects WHERE tenant_id=NEW.tenant_id AND id=NEW.effect_id;
 spec:=f.args_ref->'spec';
 IF (f.foreground AND f.task_id IS NULL AND spec->>'Purpose'='dm.reply'
  AND spec->>'OutputMode' IN ('publish_complete','publish_frames')
  AND (spec->'ToolSpecs'='null' OR spec#>>'{ToolSpecs,0,Name}' IN ('SendMessage','TaskAction'))
  AND NOT EXISTS(SELECT FROM app.dm_inputs i WHERE i.tenant_id=f.tenant_id AND spec->'InputIDs' ? i.source_id::text
    AND i.share_id IS NOT NULL)) IS NOT TRUE THEN RAISE SQLSTATE 'HS005'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER chat_hold BEFORE INSERT ON app.reservations FOR EACH ROW
 WHEN (NEW.limit_snapshot->>'mode'='CHAT_ONLY') EXECUTE FUNCTION app.check_chat_hold();

-- 原消息上只存关联和回执，不复制正文或创建第二份任务。
ALTER TABLE app.dm_inputs ADD change_task uuid REFERENCES run.tasks(id), ADD change_base bigint,
 ADD change_state text CHECK(change_state IN ('saved','withdrawn','applied')), ADD change_key text,
 ADD CHECK((change_state IS NULL)=(change_task IS NULL) AND (change_state IS NULL)=(change_base IS NULL));
CREATE INDEX saved_task_input ON app.dm_inputs(tenant_id,change_task,room_seq) WHERE change_task IS NOT NULL;
CREATE UNIQUE INDEX saved_choice ON app.dm_inputs(tenant_id,change_key) WHERE change_key IS NOT NULL;

CREATE OR REPLACE FUNCTION app.pending_input(t run.tasks) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM app.dm_inputs i WHERE i.tenant_id=t.tenant_id AND i.change_task=t.id AND i.change_state='saved')
 OR EXISTS(SELECT FROM app.messages m JOIN app.messages origin ON origin.id=(t.goal->>'source')::uuid
 JOIN run.sessions s ON s.id=t.session_id
 WHERE m.room_id=origin.room_id AND m.seq>origin.seq AND m.sender_kind='user' AND m.state='published'
 AND EXISTS(SELECT FROM app.dm_inputs i JOIN run.root_scopes g ON g.id=i.origin WHERE i.source_id=m.id AND i.answer_id IS NULL AND i.action_id IS NULL
 AND g.authority_snapshot-ARRAY['source','source_hash','source_revision']=t.authority_ref-ARRAY['source','source_hash','source_revision']))
$$;

-- 仅处理一次决策中已明确关联的本人单条文字改口。停止、普通派活及未确认目标沿用原入口。
ALTER FUNCTION app.submit_actions(run.runs,run.effects,jsonb,jsonb) RENAME TO submit_immediate_actions;
CREATE FUNCTION app.submit_actions(a run.runs,m run.effects,permit jsonb,args jsonb) RETURNS jsonb
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE item jsonb:=args#>'{actions,0}'; t run.tasks; i app.dm_inputs; g app.grants;
 data jsonb; fact uuid; src uuid; target uuid; e app.entitlements; ts timestamptz;
BEGIN
 IF (item @> '{"op":"start","mode":"amend"}' AND jsonb_array_length(args->'actions')=1 AND
   EXISTS(SELECT FROM app.reservations WHERE tenant_id=a.tenant_id AND effect_id=m.id AND limit_snapshot->>'mode'='CHAT_ONLY'))
  IS NOT TRUE THEN RETURN app.submit_immediate_actions(a,m,permit,args); END IF;
 src:=(permit#>>'{request_source_manifest,source}')::uuid;
 target:=(item->>'task_id')::uuid;
 IF (permit->'decision'='true' AND permit->'candidates' ? target::text AND permit->'sources'=jsonb_build_array(src)
  AND item-ARRAY['op','mode','task_id','input_refs']='{}' AND (NOT item ? 'input_refs' OR item->'input_refs'=permit->'sources')
  AND m.originating_run_id=a.id AND a.task_id IS NULL AND m.receipt->>'state'='completed'
  AND m.args_ref#>>'{spec,ToolSpecs,0,Name}'='TaskAction' AND m.args_ref#>'{spec,InputIDs}'=permit->'sources') IS NOT TRUE
 THEN RETURN app.submit_immediate_actions(a,m,permit,args); END IF;
 SELECT * INTO STRICT g FROM app.grants WHERE id=(permit#>>'{request_source_manifest,grant}')::uuid
  AND tenant_id=a.tenant_id AND principal_id::text=permit#>>'{request_source_manifest,owner}'
  AND revision::text=permit#>>'{request_source_manifest,revision}' AND revoked_at IS NULL
  AND expires_at>clock_timestamp() AND actions @> ARRAY['task.action','task.plan'] FOR SHARE;
 SELECT * INTO STRICT t FROM run.tasks WHERE tenant_id=a.tenant_id AND id=target AND kind='work' AND session_id=a.session_id
  AND owner_bot_id::text=permit#>>'{request_source_manifest,bot}'
  AND authority_ref-ARRAY['source','source_hash','source_revision']=(permit->'request_source_manifest')-ARRAY['source','source_hash','source_revision'];
 t:=app.lock_task_control(t);
 ts:=clock_timestamp();
 e:=app.current_plan(a.tenant_id,g.principal_id,ts);
 IF app.quota_view(e,ts)->>'mode' IS DISTINCT FROM 'CHAT_ONLY' OR t.deadline<=ts OR t.cancel_epoch<>0
  OR t.state NOT IN ('ready','waiting','running') OR NOT app.work_allowed(t.root_id)
  OR NOT EXISTS(SELECT FROM app.reservations WHERE tenant_id=a.tenant_id AND effect_id=m.id AND limit_snapshot->>'entitlement_id'=e.id::text)
  OR NOT EXISTS(SELECT FROM jsonb_array_elements((m.args_ref#>>'{spec,Messages,-1,content}')::jsonb#>'{task_index,items}') x
   WHERE x->>'id'=target::text AND x->>'revision'=t.revision::text)
 THEN RETURN app.submit_immediate_actions(a,m,permit,args); END IF;
 SELECT * INTO STRICT i FROM app.dm_inputs WHERE tenant_id=t.tenant_id AND source_id=src AND model_id=m.id
  AND room_id=(t.authority_ref->>'room')::uuid AND bot_id=t.owner_bot_id AND answer_id IS NULL
  AND action_id IS NULL AND change_state IS NULL AND share_id IS NULL FOR UPDATE;
 data:=jsonb_build_object('schema_version',1,'op','start','ordinal',0,'task_id',target,'source',src,
  'status','saved','revision',1,'model',m.id,'base_revision',t.checkpoint->'constraint_revision');
 INSERT INTO run.events(tenant_id,root_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,a.root_id,t.tenant_id,t.owner_bot_id,'runtime','task_action','start',a.root_id||'/1/0',data,
   encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done') RETURNING id INTO fact;
 UPDATE app.dm_inputs SET action_id=fact,change_task=target,change_state='saved',
  change_base=(t.checkpoint->>'constraint_revision')::bigint WHERE source_id=src;
 RETURN jsonb_build_object('items',jsonb_build_array(data),'silent',false,'confirmed',true,
  'reply','已暂存这条修改，尚未执行。');
END $$;

-- 仅原授权的私有任务快照带回修改状态。公共帧和群聊不携带这些信息。
ALTER FUNCTION app.task_feed(bytea,uuid,text) RENAME TO task_feed_base;
REVOKE EXECUTE ON FUNCTION app.task_feed_base(bytea,uuid,text) FROM hisuda_api;
CREATE FUNCTION app.task_feed(token bytea,tid uuid,marker text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE data jsonb:=app.task_feed_base(token,tid,marker); changes jsonb;
BEGIN
 IF marker IS NOT NULL THEN RETURN data; END IF;
 SELECT jsonb_agg(jsonb_build_object('source_id',i.source_id,'status',CASE WHEN i.change_state<>'saved' THEN i.change_state
   WHEN t.deadline<=clock_timestamp() OR t.state NOT IN ('ready','waiting','running') THEN 'expired'
   WHEN t.checkpoint->>'constraint_revision'<>i.change_base::text THEN 'needs_review' ELSE 'saved' END,
   'revision',CASE WHEN i.change_state='saved' THEN 1 ELSE 2 END) ORDER BY i.room_seq)
 INTO changes FROM app.dm_inputs i JOIN run.tasks t ON t.id=i.change_task AND t.tenant_id=i.tenant_id
 JOIN app.messages m ON m.id=i.source_id AND m.room_id=i.room_id AND m.state='published'
 WHERE t.id=tid AND m.sender_id=(t.authority_ref->>'owner')::uuid;
 IF changes IS NOT NULL THEN data:=data||jsonb_build_object('changes',changes); END IF;
 RETURN data;
END $$;
GRANT EXECUTE ON FUNCTION app.task_feed(bytea,uuid,text) TO hisuda_api;

-- 用户显式采纳时复用原要求更新与审批失效事务。恢复陪伴、查询或重连不会触发执行。
CREATE FUNCTION app.change_choice(token bytea,tid uuid,src uuid,k text,op text,expected bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'task.plan',NULL); t run.tasks; i app.dm_inputs; a run.runs;
 outcome text:=CASE WHEN op='withdraw' THEN 'withdrawn' ELSE 'applied' END;
BEGIN
 IF k IS NULL OR length(k) NOT BETWEEN 1 AND 96 OR op IS NULL OR op NOT IN ('withdraw','apply') OR expected IS DISTINCT FROM 1
 THEN RAISE check_violation; END IF;
 PERFORM app.task_feed_base(token,tid,NULL);
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND tenant_id=g.tenant_id;
 t:=app.lock_task_control(t);
 PERFORM app.task_feed_base(token,tid,NULL);
 SELECT * INTO STRICT i FROM app.dm_inputs WHERE tenant_id=t.tenant_id AND change_task=tid AND source_id=src
  AND room_id=(t.authority_ref->>'room')::uuid AND bot_id=t.owner_bot_id FOR UPDATE;
 IF i.change_state<>'saved' THEN
  IF i.change_state<>outcome OR i.change_key IS DISTINCT FROM k THEN RAISE SQLSTATE 'HS001'; END IF;
 ELSE
  IF op='apply' THEN
   IF NOT app.plan_work_allowed(t.tenant_id,g.principal_id,NULL) OR NOT app.work_allowed(t.root_id)
    OR t.deadline<=clock_timestamp() OR t.pause_requested_at IS NOT NULL OR t.cancel_epoch<>0
    OR t.checkpoint->>'constraint_revision' IS DISTINCT FROM i.change_base::text
    OR EXISTS(SELECT FROM app.dm_inputs WHERE change_task=t.id AND change_state='saved' AND room_seq<i.room_seq)
    OR EXISTS(SELECT FROM run.effects WHERE root_id=t.root_id AND state IN ('dispatching','pending','unknown'))
   THEN RAISE SQLSTATE 'HS001'; END IF;
   SELECT r.* INTO STRICT a FROM run.runs r JOIN run.effects f ON f.originating_run_id=r.id AND f.id=i.model_id
    JOIN run.root_scopes x ON x.id=i.origin JOIN app.messages m ON m.id=src AND m.room_id=i.room_id
    WHERE r.tenant_id=t.tenant_id AND r.session_id=t.session_id AND m.state='published' AND m.sender_id=g.principal_id
     AND x.authority_snapshot->>'source_revision'=m.message_revision::text
     AND x.authority_snapshot->>'source_hash'=encode(sha256(convert_to(m.body,'UTF8')),'hex');
   PERFORM run.apply_task_input(a,tid,src,i.change_base);
  END IF;
  UPDATE app.dm_inputs SET change_state=outcome,change_key=k WHERE source_id=src;
  IF op='apply' THEN PERFORM app.review_plan_change(t.session_id,src::text); END IF;
 END IF;
 RETURN jsonb_build_object('version',1,'source_id',src,'task_id',tid,'revision',2,'status',outcome);
END $$;
GRANT EXECUTE ON FUNCTION app.change_choice(bytea,uuid,uuid,text,text,bigint) TO hisuda_api;
-- +goose StatementEnd
