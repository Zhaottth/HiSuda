-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,43)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;


CREATE OR REPLACE FUNCTION app.room_feed(token bytea,room uuid,marker text,seen bigint DEFAULT NULL,after_seq bigint DEFAULT NULL)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); h app.room_members; s app.visible_streams;
 who bytea; n bigint; high bigint; rows jsonb; start_at bigint;
BEGIN
 SELECT m.* INTO STRICT h FROM app.room_members m JOIN app.rooms r ON r.id=m.room_id

 WHERE r.tenant_id=g.tenant_id AND r.owner_user_id=g.principal_id AND m.user_id=g.principal_id
 AND r.id=room AND m.state='active' AND r.state='active' AND ((r.kind='dm' AND EXISTS(SELECT FROM app.bots b WHERE b.id=r.dm_bot_id AND b.default_dm_id=r.id
    AND b.state IN ('active','paused','archived'))) OR app.personal_room(r,g.principal_id)) FOR SHARE OF r,m;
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
 FROM (SELECT e.*,m.seq>=h.joined_seq AND (e.event_type<>'message.reaction' OR m.state='published') AND (e.event_type<>'task.link' OR (m.state='published' AND 'task.plan'=ANY(g.actions) AND EXISTS(
 SELECT FROM run.tasks t WHERE t.id=(e.payload->>'task_id')::uuid AND t.tenant_id=g.tenant_id AND t.goal->>'source'=m.id::text
 AND t.authority_ref->>'revision'=g.revision::text AND t.authority_ref->>'grant'=g.id::text))) AND e.redacted_at IS NULL AS allowed FROM app.visible_events e
 JOIN app.messages m ON m.id=e.event_key WHERE e.stream_id=room AND e.seq>n AND e.seq<=high ORDER BY e.seq LIMIT 16) x;
 IF jsonb_array_length(rows)<>least(16,high-n) THEN RAISE SQLSTATE 'HS010'; END IF;
 RETURN jsonb_build_object('events',rows,'high',high);
END $$;
CREATE OR REPLACE FUNCTION app.reap_groups() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE selected app.rooms;
BEGIN
 FOR selected IN SELECT q.* FROM app.rooms q JOIN run.events e ON e.id=(q.wave#>>'{current,event}')::uuid
  WHERE q.kind='group' AND q.wave#>>'{current,state}'='open' AND (e.state='dead' OR
    e.state='done' AND NOT EXISTS(SELECT FROM run.runs s WHERE s.root_id=e.root_id AND s.state='active' AND s.claim_until>clock_timestamp()))
  LIMIT 16 FOR UPDATE OF q SKIP LOCKED LOOP
  PERFORM app.advance_group(selected.id,(selected.wave#>>'{current,root}')::uuid,CASE WHEN EXISTS(SELECT FROM app.quota_periods q WHERE q.tenant_id=selected.tenant_id AND q.beneficiary_id=selected.owner_user_id AND q.quota_key='advanced.week' AND q.period_start<=clock_timestamp() AND q.period_end>clock_timestamp() AND q.used_units+q.reserved_units>=q.limit_units) THEN 'quota' ELSE 'failed' END);
 END LOOP;
 UPDATE app.rooms r SET wave=wave-'retiring' WHERE kind='group' AND wave#>>'{retiring,state}'='retiring' AND
  NOT EXISTS(SELECT FROM run.events e WHERE e.id=(r.wave#>>'{retiring,event}')::uuid AND e.state IN ('ready','claimed','parked'))
  AND NOT EXISTS(SELECT FROM run.runs s WHERE s.root_id=(r.wave#>>'{retiring,root}')::uuid AND s.state='active');
END $$;

-- 反应不更改内容版本。沿用房间可见流，正文版本为正、Task 链接为 0，反应用负的可见序号去重。
ALTER TABLE app.visible_events DROP CONSTRAINT visible_events_check,
 ADD CHECK((stream_kind='room' AND event_type IN ('message.published','message.append','message.interrupted','message.redacted','task.link','message.reaction'))
 OR (stream_kind='task' AND event_type='task.updated' AND stream_id=event_key));
CREATE FUNCTION app.record_reaction(m app.messages,actor uuid,emoji text,enabled boolean) RETURNS app.messages
 LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE item jsonb:=jsonb_build_object('actor',actor,'emoji',emoji); next_items jsonb; n bigint;
BEGIN
 IF actor IS NULL OR emoji IS NULL OR emoji NOT IN ('👍','❤️','🎉','😂','😮','😢') OR enabled IS NULL OR m.state<>'published'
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
DECLARE g app.grants:=app.authorize(token,'group.chat',NULL); m app.messages; prior app.request_receipts;
 d bytea:=sha256(convert_to(jsonb_build_array(room,msg,emoji,enabled)::text,'UTF8'));
 result jsonb;
BEGIN
 IF emoji NOT IN ('👍','❤️','🎉','😂','😮','😢') OR enabled IS NULL THEN RAISE check_violation; END IF;
 SELECT x.* INTO STRICT m FROM app.rooms r JOIN app.messages x ON x.room_id=r.id
 JOIN app.room_members h ON h.room_id=r.id AND h.user_id=g.principal_id AND x.seq>=h.joined_seq
 WHERE x.id=msg AND r.id=room AND r.tenant_id=g.tenant_id AND x.state='published'
 AND 'bot.read'=ANY(g.actions) AND app.personal_room(r,g.principal_id) FOR UPDATE OF r,x;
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

CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid; batch jsonb; quiet boolean:=false; reaction text;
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
 UPDATE run.effects SET state='dispatching',dispatch_owner=worker,dispatch_until=least(a.claim_until,clock_timestamp()+interval '5 seconds'),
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

-- 聊天授权按所选成员逐次重验。另一位 Bot 停用，不阻断剩余成员。
CREATE OR REPLACE FUNCTION app.group_scope(t uuid,room uuid,actor uuid,who uuid) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r app.rooms; b app.bots; g app.grants; auth jsonb; epoch bigint;
BEGIN
 SELECT * INTO r FROM app.rooms WHERE id=room AND tenant_id=t AND kind='group' FOR UPDATE;
 IF NOT FOUND OR NOT app.personal_room(r,actor) THEN RAISE insufficient_privilege; END IF;
 SELECT p.* INTO g FROM app.grants p
 JOIN app.tenants a ON a.id=p.tenant_id AND a.owner_user_id=p.principal_id
 JOIN app.tenant_members m ON m.tenant_id=a.id AND m.user_id=p.principal_id
 JOIN app.users u ON u.id=p.principal_id
 WHERE p.tenant_id=t AND p.principal_id=actor AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp()
 AND a.state='active' AND a.kind='personal' AND a.settings @> '{"development":false}'
 AND u.state='active' AND u.realm='customer' AND m.role='owner' AND m.state='active'
 AND p.policy_epoch=a.policy_epoch AND p.data_epoch=a.data_epoch AND p.data_release_scope='owner'
 AND p.actions @> ARRAY['message.send','dm.infer'] AND p.constraints @> '{"execution":true,"schema_version":1}'
 AND p.constraints->>'account' ~ '^[a-f0-9]{64}$' AND (p.constraints->>'cost')::bigint BETWEEN 1 AND 10000000
 AND p.actions @> ARRAY['group.chat','bot.read'] AND jsonb_typeof(p.constraints->'group_bots')='array'
 AND p.constraints->'group_bots' ? who::text FOR SHARE OF p,a,m,u;
 IF NOT FOUND OR current_database()<>'hisuda_test' OR NOT run.schema_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT security_epoch INTO STRICT epoch FROM app.users WHERE id=actor;
 SELECT x.* INTO b FROM app.bots x JOIN app.room_members h ON h.bot_id=x.id
 WHERE x.id=who AND x.owner_user_id=actor AND x.tenant_id=t AND x.state='active' AND h.room_id=room
 AND NOT EXISTS(SELECT FROM app.room_members m WHERE m.room_id=room AND m.joined_seq>r.next_message_seq) FOR SHARE OF x,h;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 auth:=jsonb_build_object('schema_version',1,'purpose','dm.reply','development',false,'owner',actor,
 'grant',g.id,'revision',g.revision,'security',epoch,'policy',g.policy_epoch,'data',g.data_epoch,
 'account',g.constraints->>'account','cost',(g.constraints->>'cost')::bigint);
 RETURN auth||jsonb_build_object('personal_group',true,'room',room,'audience',r.revision,'bot',b.id,'config',b.config_version,'session',b.main_session_id);
END $$;

-- 已公开后的同键查询只读原回执。仍核原输入、当前范围和发布事实，无需重新申请发言权。
CREATE FUNCTION app.check_group_receipt(f run.effects) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE auth jsonb; scope jsonb;
BEGIN
 SELECT authority_snapshot INTO STRICT auth FROM run.root_scopes WHERE id=f.root_id AND tenant_id=f.tenant_id;
 IF NOT auth ? 'personal_group' THEN RETURN false; END IF;
 scope:=app.group_scope(f.tenant_id,(auth->>'room')::uuid,(auth->>'owner')::uuid,(auth->>'bot')::uuid);
 IF scope IS DISTINCT FROM auth-ARRAY['turn','epoch','source','source_hash','source_revision']
    OR auth->>'session' IS DISTINCT FROM f.session_id::text OR f.state<>'succeeded'
    OR NOT EXISTS(SELECT FROM app.messages x WHERE x.room_id=(auth->>'room')::uuid AND x.id=(auth->>'source')::uuid
      AND x.sender_id=(auth->>'owner')::uuid AND x.state='published' AND x.message_revision=(auth->>'source_revision')::bigint
      AND encode(sha256(convert_to(x.body,'UTF8')),'hex')=auth->>'source_hash'
      AND NOT EXISTS(SELECT FROM app.room_members WHERE room_id=x.room_id AND joined_seq>x.seq))
    OR f.receipt ? 'message_id' AND NOT EXISTS(SELECT FROM app.messages x JOIN app.publications p ON p.message_id=x.id
      WHERE x.id=(f.receipt->>'message_id')::uuid AND x.room_id=(auth->>'room')::uuid AND x.sender_id=(auth->>'bot')::uuid
       AND x.effect_id=f.id AND x.state='published' AND p.effect_id=f.id AND p.receipts=f.receipt)
 THEN RAISE insufficient_privilege; END IF;
 RETURN true;
END $$;
REVOKE EXECUTE ON FUNCTION app.check_group_receipt(run.effects) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.check_group_receipt(run.effects) TO hisuda_execution;

SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.send_receipt(rid uuid,worker uuid,gen bigint,req uuid,cid text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; spec jsonb;
BEGIN
 SELECT x.* INTO STRICT f FROM run.effects x JOIN run.runs a ON a.id=x.originating_run_id
 WHERE a.id=rid AND a.claim_owner=worker AND a.claim_generation=gen AND x.request_id=req
 AND x.call_id=cid AND x.executor='product' AND x.action='SendMessage' AND x.state='succeeded';
 SELECT args_ref->'spec' INTO STRICT spec FROM run.effects WHERE id=(f.args_ref->>'model')::uuid AND kind='model';
 IF app.check_group_receipt(f) THEN RETURN f.receipt; END IF;
 IF spec#>>'{ToolSpecs,0,Name}'='TaskAction' THEN
  PERFORM app.verify_turn(f.root_id,f.session_id,spec);
 ELSE PERFORM app.dm_manifest(f.root_id,f.session_id,spec); END IF;
 RETURN f.receipt;
END $$;
SET LOCAL ROLE hisuda_owner;

-- 再次轮到同一 Bot 时，不得把同一输入另建一次工作。
CREATE OR REPLACE FUNCTION app.work_allowed(root uuid) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.root_scopes g JOIN app.grants p ON p.tenant_id=g.tenant_id
 AND p.id=(g.authority_snapshot->>'grant')::uuid WHERE g.id=root AND p.revision=(g.authority_snapshot->>'revision')::bigint
 AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp() AND 'task.work'=ANY(p.actions)
 AND (NOT g.authority_snapshot ? 'personal_group' OR (g.authority_snapshot->>'bot'=p.constraints->>'bot' AND 'task.action'=ANY(p.actions)
  AND NOT EXISTS(SELECT FROM run.tasks other WHERE other.tenant_id=g.tenant_id AND other.owner_bot_id=(g.authority_snapshot->>'bot')::uuid
    AND other.goal->>'source'=g.authority_snapshot->>'source' AND other.root_id<>g.id)))
 AND p.constraints->>'work_hash'=g.authority_snapshot->>'source_hash')
$$;
CREATE OR REPLACE FUNCTION app.advance_group(room uuid,prior_root uuid,outcome text) RETURNS uuid LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r app.rooms; w jsonb; m app.messages; g app.grants; b uuid; ev uuid:=uuidv7(); root uuid; auth jsonb;
 data jsonb; pos int; round_no int; total int; closed text; members uuid[]; named uuid[]; start_pos int; count_members int;
BEGIN
 SELECT * INTO STRICT r FROM app.rooms WHERE id=room AND kind='group' FOR UPDATE;
 w:=r.wave->'current';
 IF w->>'state' IS DISTINCT FROM 'open' OR (w->>'root')::uuid IS DISTINCT FROM prior_root THEN RETURN NULL; END IF;
 pos:=(w->>'cursor')::int; round_no:=(w->>'round')::int; total:=(w->>'published')::int;
 SELECT * INTO STRICT m FROM app.messages WHERE room_id=room AND id=(w->>'source')::uuid;
 IF prior_root IS NOT NULL THEN
  IF outcome='published' THEN total:=total+1; END IF;
  w:=w||jsonb_build_object('last',outcome,'published',total);
  pos:=pos+1;
  IF outcome IN ('failed','quota','denied','stopped') THEN closed:=outcome;
  ELSIF total>=10 THEN closed:='message_limit';
  ELSIF pos>=jsonb_array_length(w->'order') THEN
   IF total=(w->>'before')::int THEN closed:='quiet';
   ELSIF round_no>=3 THEN closed:='round_limit';
   ELSE
    round_no:=round_no+1; pos:=0;
    w:=w||jsonb_build_object('before',total);
   END IF;
  END IF;
 END IF;
 IF closed IS NULL AND pos=0 THEN
  named:=m.mentions;
  -- 后续轮只读取本波确认发出的文字。普通词中的 @ 不识别为成员。
  IF round_no>1 AND cardinality(named)>0 THEN
   IF EXISTS(SELECT FROM app.messages x WHERE x.room_id=room AND x.wave_epoch=r.wave_epoch AND x.state='published'
        AND x.body ~* '@(all|everyone)\M') THEN named:='{}';
   ELSE
    SELECT named||coalesce(array_agg(DISTINCT b.id),'{}') INTO named FROM app.messages x
     JOIN app.room_members z ON z.room_id=x.room_id JOIN app.bots b ON b.id=z.bot_id AND b.state='active'
     WHERE x.room_id=room AND x.wave_epoch=r.wave_epoch AND x.sender_kind='bot' AND x.state='published'
      AND ('@'||lower(b.name))=ANY(regexp_split_to_array(lower(x.body),'[[:space:],，。！？、]+'))
      AND NOT EXISTS(SELECT FROM app.room_members h JOIN app.bots other ON other.id=h.bot_id AND other.state='active'
       WHERE h.room_id=room AND other.id<>b.id AND lower(other.name)=lower(b.name));
   END IF;
  END IF;
  SELECT array_agg(h.bot_id ORDER BY h.created_at,h.id) INTO members FROM app.room_members h JOIN app.bots x ON x.id=h.bot_id
   WHERE h.room_id=room AND x.state='active' AND h.state='active'
    AND EXISTS(SELECT FROM app.grants p WHERE p.id=(w->>'grant')::uuid AND p.constraints->'group_bots' ? h.bot_id::text) AND
    (cardinality(named)=0 OR h.bot_id=ANY(named));
  count_members:=cardinality(members);
  IF count_members IS NULL THEN closed:='no_member';
  ELSE
   start_pos:=(round_no-1)%count_members;
   w:=w||jsonb_build_object('order',members[start_pos+1:count_members]||members[1:start_pos]);
  END IF;
 END IF;
 IF closed IS NULL THEN
  b:=(w->'order'->>pos)::uuid;
  BEGIN
   auth:=app.group_scope(r.tenant_id,room,r.owner_user_id,b);
   IF auth->>'revision' IS DISTINCT FROM w->>'grant_revision' OR auth->>'grant' IS DISTINCT FROM w->>'grant'
     OR auth->>'audience' IS DISTINCT FROM w->>'audience' OR m.state<>'published'
     OR m.message_revision<>(w->>'source_revision')::bigint THEN RAISE insufficient_privilege; END IF;
   SELECT * INTO STRICT g FROM app.grants WHERE id=(auth->>'grant')::uuid;
  EXCEPTION WHEN insufficient_privilege OR no_data_found THEN
   IF prior_root IS NULL THEN RAISE; END IF;
   closed:='denied';
  END;
 END IF;
 IF closed IS NOT NULL THEN
  UPDATE app.rooms SET wave=jsonb_set(wave,'{current}',w||jsonb_build_object('state','closed','reason',closed)) WHERE id=room;
  RETURN NULL;
 END IF;
 auth:=auth||jsonb_build_object('source',m.id,'source_revision',m.message_revision,
  'source_hash',encode(sha256(convert_to(m.body,'UTF8')),'hex'),'epoch',r.wave_epoch,'turn',ev);
 INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,cost_limit_micro,deadline)
 VALUES(r.tenant_id,ev,auth,4096,(auth->>'cost')::bigint,least(g.expires_at,m.created_at+interval '1 hour')) RETURNING id INTO root;
 data:=jsonb_build_object('schema_version',1,'input',jsonb_build_object('kind','user_input','input',m.id,'mode','direct',
  'message',jsonb_build_object('role','user','content',m.body)));
 INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id)
 VALUES(ev,r.tenant_id,'runtime','dm','input',m.id||'/'||ev,encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,r.tenant_id,b);
 UPDATE app.rooms SET wave=jsonb_set(wave,'{current}',w||jsonb_build_object('cursor',pos,'round',round_no,
  'bot',b,'root',root,'event',ev,'origin_root',coalesce(w->>'origin_root',root::text))) WHERE id=room;
 PERFORM pg_notify('hisuda_ready','');
 RETURN ev;
END $$;
CREATE FUNCTION app.personal_prior(a jsonb,m app.messages) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE prior jsonb;
BEGIN
 IF NOT EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'group.chat'=ANY(actions)
   AND constraints->'group_bots' ? (a->>'bot')) THEN RETURN '[]'; END IF;
  SELECT coalesce(jsonb_agg(x ORDER BY x.id),'[]') INTO prior FROM (
   SELECT y.id,y.room_id,q.id AS question,left(q.body,96) AS input,left(y.body,128) AS answer,y.message_revision
   FROM app.publications p JOIN app.messages y ON y.id=p.message_id JOIN app.messages q ON q.id=y.reply_to_id
   JOIN app.rooms r ON r.id=y.room_id JOIN app.room_members h ON h.room_id=r.id AND h.bot_id=y.sender_id
   JOIN app.room_members u ON u.room_id=r.id AND u.user_id=r.owner_user_id
   JOIN run.history_entries z ON z.session_id=(a->>'session')::uuid AND z.entry_key='input/'||q.id AND z.redacted_at IS NULL
   WHERE y.room_id<>m.room_id AND y.tenant_id=m.tenant_id AND y.sender_id=(a->>'bot')::uuid AND y.sender_kind='bot'
    AND q.sender_id=m.sender_id AND q.room_id=r.id AND r.owner_user_id=m.sender_id AND r.state='active'
    AND h.state='active' AND u.state='active' AND greatest(h.joined_seq,u.joined_seq)<=q.seq
    AND ((r.kind='dm' AND r.dm_bot_id=y.sender_id) OR app.personal_room(r,m.sender_id))
    AND NOT EXISTS(SELECT FROM app.room_members z2 WHERE z2.room_id=r.id AND z2.joined_seq>q.seq)
    AND NOT EXISTS(SELECT FROM run.history_entries e WHERE e.root_id=z.root_id AND e.session_id=z.session_id AND e.redacted_at IS NOT NULL)
    AND y.state='published' AND q.state='published' AND y.file_share IS NULL AND q.file_share IS NULL
    AND p.permit#>>'{request_source_manifest,session}'=a->>'session'
    AND p.permit#>>'{request_source_manifest,source_revision}'=q.message_revision::text
    AND p.permit#>>'{request_source_manifest,audience}'=r.revision::text
    AND p.permit#>>'{request_source_manifest,grant}'=a->>'grant'
    AND p.permit#>>'{request_source_manifest,revision}'=a->>'revision'
    AND p.permit#>>'{request_source_manifest,security}'=a->>'security'
    AND p.permit#>>'{request_source_manifest,data}'=a->>'data'
    AND p.permit#>>'{request_source_manifest,policy}'=a->>'policy'
    AND z.body#>>'{message,content}'=q.body
   ORDER BY y.id DESC LIMIT 2 FOR SHARE OF q,y,z) x;
 RETURN prior;
END $$;
REVOKE EXECUTE ON FUNCTION app.personal_prior(jsonb,app.messages) FROM PUBLIC;
CREATE OR REPLACE FUNCTION app.group_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE m app.messages; refs jsonb; prior jsonb; recent jsonb; late boolean;
BEGIN
 SELECT * INTO STRICT m FROM app.messages WHERE id=(a->>'source')::uuid AND room_id=(a->>'room')::uuid
  AND sender_id=(a->>'owner')::uuid AND state='published';
 IF EXISTS(SELECT FROM app.room_members WHERE room_id=m.room_id AND joined_seq>m.seq) THEN RAISE insufficient_privilege; END IF;
 SELECT EXISTS(SELECT FROM run.tasks WHERE root_id=turn) INTO late;
 IF NOT late THEN
  SELECT coalesce(jsonb_agg(x ORDER BY x.seq),'[]') INTO recent FROM (
   SELECT id,seq,sender_id,left(body,96) AS text,message_revision FROM (
     SELECT y.*,sum(160+octet_length(left(y.body,96))) OVER(ORDER BY y.seq DESC) AS size
     FROM app.messages y WHERE y.room_id=m.room_id AND y.state='published' AND y.id<>m.id AND y.file_share IS NULL
     ORDER BY y.seq DESC LIMIT 24) recent_rows WHERE size<=900) x;
  prior:=app.personal_prior(a,m);
 END IF;
 refs:=jsonb_build_array(jsonb_build_array(m.id,m.seq,m.message_revision,m.reply_to_id,NULL));
 RETURN jsonb_build_object('ids',jsonb_build_array(m.id),'refs',refs,'inputs',jsonb_build_array(
   jsonb_build_object('id',m.id,'seq',m.seq,'revision',m.message_revision,'text',m.body,'parent',m.reply_to_id)),
   'recent',recent,'prior',prior,'author',a->'owner','task_index',app.task_index(a));
END $$;
CREATE OR REPLACE FUNCTION app.turn_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE i app.dm_inputs; m app.messages; refs jsonb:='[]'; ids jsonb:='[]'; data jsonb:='[]'; prefix jsonb; current_id uuid; prior jsonb:='[]';
BEGIN
 IF a ? 'personal_group' THEN RETURN app.group_material(turn,a); END IF;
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
  IF m.id=(a->>'source')::uuid AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=turn) THEN
   prior:=app.personal_prior(a,m);
  END IF;
  ids:=ids||to_jsonb(m.id);
  refs:=refs||jsonb_build_array(jsonb_build_array(m.id,m.seq,m.message_revision,m.reply_to_id,i.share_id));
  data:=data||jsonb_strip_nulls(jsonb_build_object('id',m.id,'seq',m.seq,'revision',m.message_revision,'parent',m.reply_to_id,
    'text',m.body,'interrupted',prefix,'attachment',i.share_id));
 END LOOP;
 IF NOT ids ? (a->>'source') THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('ids',ids,'refs',refs,'inputs',data,'author',a->'owner','task_index',app.task_index(a))||CASE WHEN prior='[]' THEN '{}'::jsonb ELSE jsonb_build_object('prior',prior) END;
END $$;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
