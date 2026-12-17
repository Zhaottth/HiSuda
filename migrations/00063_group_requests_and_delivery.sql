-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,63)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 手动建群和 Bot 指令只使用一个成员集合锁和原回执表。
CREATE FUNCTION app.ensure_personal_group(g app.grants,k text,label text,ids uuid[]) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE r app.rooms; prior app.request_receipts;
 members uuid[]; who uuid; target text; result jsonb; d bytea;
BEGIN
 IF cardinality(ids) NOT BETWEEN 1 AND 6 OR label IS NULL OR length(btrim(label)) NOT BETWEEN 1 AND 64 OR label ~ '[[:cntrl:]]'
 THEN RAISE check_violation; END IF;
 SELECT array_agg(DISTINCT x ORDER BY x) INTO members FROM unnest(ids) x;
 IF members IS NULL OR cardinality(members)<>cardinality(ids) THEN RAISE check_violation; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(g.tenant_id::text,103));
 IF NOT g.actions @> ARRAY['group.chat','message.send','dm.infer','bot.read'] OR
  (SELECT count(*) FROM app.bots WHERE id=ANY(members) AND owner_user_id=g.principal_id AND tenant_id=g.tenant_id
   AND state='active' AND g.constraints->'group_bots' ? id::text)<>cardinality(members) THEN RAISE insufficient_privilege; END IF;
 target:='personal/'||array_to_string(members,'/');
 d:=sha256(convert_to(jsonb_build_array(target,label)::text,'UTF8'));
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=g.principal_id AND tenant_id=g.tenant_id
  AND operation='group.create' AND idempotency_key=k;
 IF FOUND AND prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
 SELECT * INTO r FROM app.rooms WHERE tenant_id=g.tenant_id AND creation_key=target FOR UPDATE;
 IF NOT FOUND THEN
  INSERT INTO app.rooms(tenant_id,owner_user_id,kind,title,state,creation_key)
   VALUES(g.tenant_id,g.principal_id,'group',label,'active',target) RETURNING * INTO r;
  INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,user_id,role,state)
   VALUES(g.tenant_id,r.id,g.tenant_id,g.principal_id,'owner','active');
  FOREACH who IN ARRAY ids LOOP
   INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,bot_id,role,state)
    VALUES(g.tenant_id,r.id,g.tenant_id,who,'bot','active');
  END LOOP;
 END IF;
 IF NOT app.personal_room(r,g.principal_id) OR (SELECT array_agg(bot_id ORDER BY bot_id) FROM app.room_members WHERE room_id=r.id AND bot_id IS NOT NULL)<>members THEN RAISE insufficient_privilege; END IF;
 IF prior.id IS NOT NULL THEN RETURN prior.response; END IF;
 result:=jsonb_build_object('version',1,'room_id',r.id,'title',r.title);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,expires_at,response)
  VALUES(g.tenant_id,'customer','user',g.principal_id,'group.create',k,d,200,now()+interval '1 day',result);
 RETURN result;
END $$;

REVOKE EXECUTE ON FUNCTION app.ensure_personal_group(app.grants,text,text,uuid[]) FROM PUBLIC,hisuda_runtime,hisuda_api;
CREATE OR REPLACE FUNCTION app.create_group(token bytea,k text,label text,ids uuid[]) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 RETURN app.ensure_personal_group(app.authorize(token,'group.chat',NULL),k,label,ids);
END $$;

-- 只把发给当前搭档的单条本人输入作为建群依据。只提供本搭档与原文唯一点名的可用成员。
ALTER FUNCTION app.turn_material(uuid,jsonb) RENAME TO turn_material_v62;
CREATE FUNCTION app.turn_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE material jsonb:=app.turn_material_v62(turn,a); choices jsonb;
BEGIN
 IF a ? 'personal_group' OR jsonb_array_length(material->'ids')<>1 THEN RETURN material; END IF;
 SELECT jsonb_object_agg(b.id,b.name) INTO choices
 FROM app.dm_inputs i JOIN app.messages m ON m.id=i.source_id AND m.room_id=i.room_id
 JOIN app.grants g ON g.id=(a->>'grant')::uuid AND g.tenant_id=i.tenant_id AND g.principal_id=m.sender_id
 JOIN app.bots b ON b.tenant_id=g.tenant_id AND b.owner_user_id=g.principal_id AND b.state='active'
 WHERE i.origin=turn AND i.source_id=(a->>'source')::uuid AND i.bot_id=(a->>'bot')::uuid
 AND m.state='published' AND m.sender_kind='user' AND m.sender_id::text=a->>'owner'
 AND g.actions @> ARRAY['group.chat','message.send','bot.read','dm.infer']
 AND g.revision::text=a->>'revision' AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp()
 AND jsonb_typeof(g.constraints->'group_bots')='array' AND g.constraints->'group_bots' ? i.bot_id::text
 AND g.constraints->'group_bots' ? b.id::text
 AND (b.id=i.bot_id OR (strpos(lower(m.body),lower(b.name))>0 AND NOT EXISTS(
  SELECT FROM app.bots n WHERE n.tenant_id=b.tenant_id AND n.owner_user_id=b.owner_user_id
   AND n.state='active' AND n.id<>b.id AND lower(n.name)=lower(b.name))));
 IF choices IS NOT NULL THEN material:=material||jsonb_build_object('group_options',choices,'group_self',a->'bot'); END IF;
 RETURN material;
END $$;
REVOKE EXECUTE ON FUNCTION app.turn_material(uuid,jsonb),app.turn_material_v62(uuid,jsonb) FROM PUBLIC,hisuda_runtime,hisuda_api;

-- 模型只提议成员和名称。发布事务重新核实本轮来源、原提议及有效授权，同一来源复用同一回执。
CREATE FUNCTION app.open_requested_group(a run.runs,permit jsonb,spec jsonb,proposal jsonb) RETURNS jsonb
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE src jsonb:=permit->'request_source_manifest'; g app.grants; ids uuid[]; allowed jsonb;
BEGIN
 IF a.task_id IS NOT NULL OR src ? 'personal_group' OR jsonb_array_length(permit->'sources') IS DISTINCT FROM 1
  OR spec->>'Purpose' IS DISTINCT FROM 'dm.reply' OR spec->>'OutputMode' NOT IN ('publish_complete','publish_frames')
  OR ((spec#>>'{ToolSpecs,0,InputSchema}')::jsonb->'properties' ? 'create_group') IS NOT TRUE
  OR jsonb_typeof(proposal) IS DISTINCT FROM 'object' OR proposal-ARRAY['title','bots']<>'{}'
  OR jsonb_typeof(proposal->'title') IS DISTINCT FROM 'string' OR jsonb_typeof(proposal->'bots') IS DISTINCT FROM 'array'
 THEN RAISE insufficient_privilege; END IF;
 IF jsonb_array_length(proposal->'bots') NOT BETWEEN 1 AND 6 THEN RAISE check_violation; END IF;
 allowed:=app.turn_material(a.root_id,src)->'group_options';
 IF allowed IS NULL OR EXISTS(SELECT FROM jsonb_array_elements(proposal->'bots') x
   WHERE jsonb_typeof(x)<>'string' OR NOT (allowed ? (x#>>'{}'))) THEN RAISE insufficient_privilege; END IF;
 SELECT array_agg(x::uuid ORDER BY ord) INTO ids FROM jsonb_array_elements_text(proposal->'bots') WITH ORDINALITY v(x,ord);
 SELECT * INTO STRICT g FROM app.grants WHERE id=(src->>'grant')::uuid AND tenant_id=a.tenant_id
  AND principal_id=(src->>'owner')::uuid AND revision=(src->>'revision')::bigint
  AND revoked_at IS NULL AND expires_at>clock_timestamp() AND 'group.chat'=ANY(actions) FOR SHARE;
 RETURN app.ensure_personal_group(g,'bot/'||(src->>'source'),btrim(proposal->>'title'),ids);
END $$;
REVOKE EXECUTE ON FUNCTION app.open_requested_group(run.runs,jsonb,jsonb,jsonb) FROM PUBLIC,hisuda_runtime,hisuda_api;

-- 只在已有消息读取授权内返回接收结果。主模型完成且确实含有此输入才算已读。
ALTER FUNCTION app.read_message(bytea,uuid,uuid) RENAME TO read_message_v62;
REVOKE EXECUTE ON FUNCTION app.read_message_v62(bytea,uuid,uuid) FROM PUBLIC,hisuda_api,hisuda_runtime;
CREATE FUNCTION app.read_message(token bytea,room uuid,msg uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE result jsonb:=app.read_message_v62(token,room,msg); delivery text:='sending';
BEGIN
 IF result->>'sender_kind' IS DISTINCT FROM 'user' OR result->>'state' IS DISTINCT FROM 'published' THEN RETURN result; END IF;
 IF EXISTS(SELECT FROM app.messages m JOIN run.root_scopes r ON r.tenant_id=m.tenant_id
    AND r.authority_snapshot->>'room'=m.room_id::text AND r.authority_snapshot->>'owner'=m.sender_id::text
   JOIN run.effects e ON e.tenant_id=m.tenant_id AND e.root_id=r.id AND e.kind='model' AND e.state='succeeded'
   WHERE m.id=msg AND m.room_id=room AND e.args_ref#>>'{spec,Purpose}'='dm.reply'
    AND e.args_ref#>>'{spec,OutputMode}' IN ('publish_complete','publish_frames')
    AND e.args_ref#>'{spec,InputIDs}' ? msg::text
    AND (r.authority_snapshot->>'source'=msg::text OR EXISTS(
      SELECT FROM app.turn_sources ts WHERE ts.turn_id=r.id AND ts.source_id=msg)))
 THEN delivery:='read';
 ELSIF EXISTS(SELECT FROM app.dm_inputs i JOIN run.events e ON e.id=i.event_id WHERE i.source_id=msg AND e.state='dead')
  OR EXISTS(SELECT FROM app.rooms q WHERE q.id=room AND q.kind='group' AND
    (q.wave#>>'{current,source}' IS DISTINCT FROM msg::text OR q.wave#>>'{current,state}'='closed'))
 THEN delivery:='unconfirmed'; END IF;
 RETURN result||jsonb_build_object('delivery',delivery);
END $$;
REVOKE EXECUTE ON FUNCTION app.read_message(bytea,uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.read_message(bytea,uuid,uuid) TO hisuda_api;

-- 沿用 56 的发布、分发和重放约束，新增原子建群与实际房间回执。
CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE opened jsonb; dest jsonb; actual_bot uuid; via text; routed text; f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid; batch jsonb; quiet boolean:=false; reaction text;
BEGIN
 SELECT * INTO STRICT m FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND kind='model' AND state='succeeded' AND (receipt->>'finish'='tool_calls' OR (a.mode='work' AND (a.state='succeeded' OR a.state='active' AND cid='original')
  AND receipt->>'finish'='stop' AND args_ref#>>'{spec,Purpose}' IN ('work','dm.summary') AND originating_run_id=a.id));
 SELECT * INTO STRICT f FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND call_id=cid AND kind='tool' AND executor='product' AND action='SendMessage'
 AND args_ref->>'model'=m.id::text FOR UPDATE;
 IF f.state='succeeded' THEN RETURN run.send_receipt(a.id,worker,a.claim_generation,req,cid); END IF;
 IF a.mode='work' THEN
  SELECT * INTO STRICT target FROM run.tasks WHERE root_id=a.root_id AND kind='work' AND EXISTS(
   SELECT FROM run.tasks c WHERE c.id=a.task_id AND c.root_id=a.root_id AND c.kind='child'
    AND c.parent_id=coalesce((run.tasks.checkpoint->>'delegation')::uuid,run.tasks.id)
    AND (c.state='succeeded' OR c.state='running' AND a.state='active'))
   AND state='running' AND cancel_epoch=0 AND pause_requested_at IS NULL AND deadline>clock_timestamp();
  IF a.state='active' AND (target.checkpoint->>'delivery' IS DISTINCT FROM 'both' OR m.args_ref#>>'{spec,Purpose}'<>'work'
    OR NOT run.child_live(a.id,worker,a.claim_generation)) THEN RAISE insufficient_privilege; END IF;
  IF m.args_ref#>>'{spec,Purpose}'='work' AND NOT app.current_result(m,target) THEN RAISE insufficient_privilege; END IF;
  IF app.pending_input(target) OR NOT app.work_allowed(a.root_id) OR NOT EXISTS(
    SELECT FROM run.history_entries h WHERE h.run_id=a.id AND h.request_id=req AND h.entry_kind='model_response'
    AND h.redacted_at IS NULL AND (CASE WHEN target.checkpoint ? 'parts' THEN app.part_output(target)
      ELSE h.body#>>'{message,content}' END)=txt AND h.body_hash=encode(sha256(convert_to(h.body::text,'UTF8')),'hex'))
    THEN RAISE insufficient_privilege; END IF;
  permit:=(app.dm_manifest(a.root_id,target.session_id,NULL)-'body')||jsonb_build_object('sources',jsonb_build_array(target.goal->'source'),
    'file_share',CASE WHEN target.checkpoint ? 'original_share' THEN app.current_share((target.authority_ref->>'room')::uuid,(target.authority_ref->>'grant')::uuid) END);
 ELSE
  permit:=app.dm_manifest(a.root_id,a.session_id,m.args_ref->'spec')-'body';
 END IF;
 room:=(permit#>>'{request_source_manifest,room}')::uuid;
 src:=(permit#>>'{request_source_manifest,source}')::uuid;
 answered:=permit->'sources';
 IF txt IS NULL OR NOT (f.args_ref#>>'{call,Arguments}' IS JSON OBJECT WITH UNIQUE KEYS) THEN RAISE check_violation; END IF;
 args:=(f.args_ref#>>'{call,Arguments}')::jsonb;
 -- 建群与私聊回执一起提交，任一校验失败时整笔撤销。群、工作、混合任务均无此权限。
 IF args ? 'create_group' THEN
  IF args->'create_group'<>'null' THEN
   IF f.args_ref#>>'{call,Name}'='TaskAction' THEN
    IF args->'actions' IS DISTINCT FROM '[]'::jsonb OR args->>'task_description' IS DISTINCT FROM ''
     OR args-ARRAY['create_group','reply','actions','task_description']<>'{}' THEN RAISE check_violation; END IF;
   ELSIF f.args_ref#>>'{call,Name}' IS DISTINCT FROM 'SendMessage' OR args-'create_group'<>jsonb_build_object('body',txt)
    THEN RAISE check_violation; END IF;
   opened:=app.open_requested_group(a,permit,m.args_ref->'spec',args->'create_group');
  END IF;
  args:=args-'create_group';
 END IF;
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
   OR CASE WHEN a.mode='work' THEN a.state<>'active' OR target.checkpoint->>'original_share' IS DISTINCT FROM attachment::text
     ELSE m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}' IS NULL
   OR (m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb#>>'{properties,attachment,enum,0}' IS DISTINCT FROM attachment::text END)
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
 actual_bot:=(permit#>>'{request_source_manifest,bot}')::uuid;
 IF a.mode='work' AND target.checkpoint ? 'reply_scope' THEN
  -- 发布与复核处于同一事务。目标撤权或变更后禁止回退到原窗口发送。
  dest:=app.recipient_scope(a.root_id,(target.checkpoint->>'receiver')::uuid);
  IF dest IS DISTINCT FROM target.checkpoint->'reply_scope' OR attachment IS NOT NULL OR cid<>'original'
     OR NOT EXISTS(SELECT FROM run.tasks c WHERE c.id=a.task_id AND c.root_id=target.root_id
      AND c.owner_bot_id::text=dest->>'bot' AND c.parent_id::text=target.checkpoint->>'delegation')
     THEN RAISE insufficient_privilege; END IF;
  SELECT name INTO STRICT via FROM app.bots WHERE id=actual_bot AND tenant_id=a.tenant_id;
  actual_bot:=(dest->>'bot')::uuid;
  room:=(dest->>'room')::uuid;
  src:=NULL;
  permit:=permit||jsonb_build_object('delivery_scope',dest);
 ELSIF batch IS NOT NULL THEN
  SELECT item->>'routed_to' INTO routed FROM jsonb_array_elements(batch->'items') item
   WHERE item->>'status'='accepted' AND item ? 'routed_to';
 END IF;
 IF opened IS NOT NULL THEN txt:='群聊「'||(opened->>'title')||'」已就绪，在聊天列表里可以打开。'; END IF;
 UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id,file_share,wave_epoch,via_bot,routed_to)
 VALUES(a.tenant_id,room,n,'bot',actual_bot,f.operation_key,decode(f.intent_hash,'hex'),
 txt,'published',f.id,f.originating_run_id,src,attachment,CASE WHEN a.task_id IS NULL THEN (permit#>>'{request_source_manifest,epoch}')::bigint END,via,routed) RETURNING * INTO msg;
 v:=app.visible(msg,'message.published');
 result:=jsonb_build_object('schema_version',1,'answered',answered,'message_id',msg.id,'room_seq',n,'visible_seq',v,'message_revision',msg.message_revision)||CASE WHEN attachment IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('file_share',attachment) END;
 IF a.mode='work' THEN
  result:=result||jsonb_build_object('delivery_mode',CASE WHEN m.args_ref#>>'{spec,Purpose}'='dm.summary' THEN 'summary'
    WHEN target.checkpoint->>'delivery'='plain' AND NOT target.checkpoint ? 'parts'
     AND m.receipt->>'delivery_mode'='inline' THEN 'inline' ELSE 'original' END);
 END IF;
 IF batch IS NOT NULL THEN result:=result||jsonb_build_object('items',batch->'items'); END IF;
 IF opened IS NOT NULL THEN result:=result||jsonb_build_object('group_room_id',opened->'room_id'); END IF;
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

-- +goose StatementEnd
