-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,64)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 表情走已有消息元数据、独立可见事件与原键回执。私聊只能贴在可见的搭档气泡上。
CREATE OR REPLACE FUNCTION app.record_reaction(m app.messages,actor uuid,emoji text,enabled boolean) RETURNS app.messages
 LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE item jsonb:=jsonb_build_object('actor',actor,'emoji',emoji); next_items jsonb; n bigint;
BEGIN
 IF actor IS NULL OR emoji IS NULL OR emoji NOT IN ('👍','❤️','👎','😂','🎉','😮','😢','🙏','👏','🤔','✨','💡') OR enabled IS NULL OR m.state<>'published'
 THEN RAISE check_violation; END IF;
 IF enabled IS DISTINCT FROM (m.reactions @> jsonb_build_array(item)) THEN
  IF enabled THEN next_items:=m.reactions||jsonb_build_array(item);
  ELSE SELECT coalesce(jsonb_agg(x),'[]') INTO next_items FROM jsonb_array_elements(m.reactions) x WHERE x<>item;
  END IF;
  UPDATE app.messages SET reactions=next_items WHERE id=m.id RETURNING * INTO STRICT m;
  UPDATE app.visible_streams SET next_seq=next_seq+1 WHERE tenant_id=m.tenant_id AND kind='room'
    AND resource_id=m.room_id RETURNING next_seq-1 INTO STRICT n;
  INSERT INTO app.visible_events(tenant_id,stream_kind,stream_id,seq,event_key,event_type,resource_revision,payload)
    VALUES(m.tenant_id,'room',m.room_id,n,m.id,'message.reaction',-n,
     jsonb_build_object('id',m.id,'room_id',m.room_id,'reactions',m.reactions));
 END IF;
 RETURN m;
END $$;
REVOKE EXECUTE ON FUNCTION app.record_reaction(app.messages,uuid,text,boolean) FROM PUBLIC;
CREATE OR REPLACE FUNCTION app.react(token bytea,room uuid,k text,msg uuid,emoji text,enabled boolean) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'message.send',NULL); m app.messages; prior app.request_receipts;
 d bytea:=sha256(convert_to(jsonb_build_array(room,msg,emoji,enabled)::text,'UTF8'));
 result jsonb;
BEGIN
 IF emoji NOT IN ('👍','❤️','👎','😂','🎉','😮','😢','🙏','👏','🤔','✨','💡') OR enabled IS NULL THEN RAISE check_violation; END IF;
 SELECT x.* INTO STRICT m FROM app.rooms r JOIN app.messages x ON x.room_id=r.id
 JOIN app.room_members h ON h.room_id=r.id AND h.user_id=g.principal_id AND x.seq>=h.joined_seq
 WHERE x.id=msg AND r.id=room AND r.tenant_id=g.tenant_id AND x.state='published'
 AND 'bot.read'=ANY(g.actions) AND h.state='active' AND r.owner_user_id=g.principal_id AND r.state='active'
 AND ((r.kind='group' AND 'group.chat'=ANY(g.actions) AND app.personal_room(r,g.principal_id)
   AND NOT EXISTS(SELECT FROM app.room_members j WHERE j.room_id=r.id AND j.bot_id IS NOT NULL
     AND NOT coalesce(g.constraints->'group_bots' ? j.bot_id::text,false)))
  OR (r.kind='dm' AND x.sender_kind='bot' AND x.sender_id=r.dm_bot_id
    AND EXISTS(SELECT FROM app.bots b JOIN app.room_members j ON j.bot_id=b.id AND j.room_id=r.id
     WHERE b.tenant_id=r.tenant_id AND b.owner_user_id=g.principal_id AND b.default_dm_id=r.id
       AND b.id=r.dm_bot_id AND j.state='active' AND b.state='active')))
 FOR UPDATE OF r,x;
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=g.principal_id AND operation='group.react' AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 m:=app.record_reaction(m,g.principal_id,emoji,enabled);
 result:=app.public_view(m);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,expires_at,response)
 VALUES(g.tenant_id,'customer','user',g.principal_id,'group.react',k,d,200,now()+interval '1 day',result);
 RETURN result;
END $$;

-- 沿用 63 的授权与发送事务，增加私聊和主模型操作回合的纯表情终态。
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
 -- 只有当前用户的一条输入能接收表情。不能同时建群、派任务、发文字或替换目标。
 IF args ? 'reaction' THEN
  IF args->'reaction'<>'null' THEN
   IF a.task_id IS NOT NULL OR jsonb_array_length(answered) IS DISTINCT FROM 1 OR answered->>0 IS DISTINCT FROM src::text
    OR txt<>'' OR coalesce(args->'create_group','null'::jsonb)<>'null'
    OR ((m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb->'properties' ? 'reaction') IS NOT TRUE
    OR (CASE f.args_ref#>>'{call,Name}'
       WHEN 'TaskAction' THEN args-ARRAY['reaction','create_group']<>'{"task_description":"","reply":"","actions":[]}'::jsonb
       WHEN 'SendMessage' THEN args-ARRAY['reaction','create_group']<>'{"body":""}'::jsonb
       ELSE true END)
   THEN RAISE insufficient_privilege; END IF;
   reaction:=args->>'reaction';
  END IF;
  args:=args-'reaction';
 END IF;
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
  -- 私聊只贴表情也已处理该条输入。关联原输入事件，下一轮不能重驱或伪造回答消息。
  IF NOT (permit->'request_source_manifest' ? 'personal_group') THEN
   UPDATE app.dm_inputs i SET action_id=i.event_id WHERE i.source_id=src AND i.room_id=room AND i.tenant_id=a.tenant_id
    AND i.origin=a.root_id AND i.model_id=m.id AND i.answer_id IS NULL AND i.action_id IS NULL;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  END IF;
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
