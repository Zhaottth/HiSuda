-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,65)::bigint)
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
 -- 锁内替换自己的选择，迟到的取消只能移除仍选中的表情。其他人不受影响。
 IF enabled IS DISTINCT FROM (m.reactions @> jsonb_build_array(item)) THEN
  SELECT coalesce(jsonb_agg(x ORDER BY ord),'[]') INTO next_items
   FROM jsonb_array_elements(m.reactions) WITH ORDINALITY e(x,ord) WHERE x->>'actor'<>actor::text;
  IF enabled THEN next_items:=next_items||jsonb_build_array(item); END IF;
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

CREATE OR REPLACE FUNCTION app.turn_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE material jsonb:=app.turn_material_v62(turn,a); choices jsonb; history jsonb; targets jsonb; last_group uuid;
BEGIN
 IF a ? 'personal_group' OR jsonb_array_length(material->'ids')<>1 THEN RETURN material; END IF;
 -- 复用已验证的同一私聊窗口，只从前两轮本人输入补充提名，历史不授予执行权。
 IF EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND actions @> ARRAY['dm.history','group.chat']) THEN
  history:=app.history_window(turn,(a->>'session')::uuid);
  SELECT (p.receipts->>'group_room_id')::uuid INTO last_group FROM app.publications p
   WHERE p.message_id=(history#>>'{refs,-1,6}')::uuid AND p.room_id=(a->>'room')::uuid;
 END IF;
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
 AND (b.id=i.bot_id OR ((strpos(lower(m.body),lower(b.name))>0 OR
    strpos(lower(coalesce(history#>>'{messages,-2,content}','')),lower(b.name))>0 OR
    strpos(lower(coalesce(history#>>'{messages,-4,content}','')),lower(b.name))>0) AND NOT EXISTS(
  SELECT FROM app.bots n WHERE n.tenant_id=b.tenant_id AND n.owner_user_id=b.owner_user_id
   AND n.state='active' AND n.id<>b.id AND lower(n.name)=lower(b.name))));
 IF choices IS NOT NULL THEN material:=material||jsonb_build_object('group_options',choices,'group_self',a->'bot'); END IF;
 -- 只暴露当前点名的唯一群，或紧接上次本人建群的回执。发言者必须是本群成员。
 IF choices IS NOT NULL THEN
  WITH eligible AS (
   SELECT r.id,r.title,m.body FROM app.rooms r JOIN app.grants g ON g.tenant_id=r.tenant_id
    JOIN app.messages m ON m.id=(a->>'source')::uuid AND m.room_id=(a->>'room')::uuid AND m.sender_id=g.principal_id
   WHERE g.id=(a->>'grant')::uuid AND 'group.post'=ANY(g.actions)
    AND r.kind='group' AND app.personal_room(r,g.principal_id)
    AND EXISTS(SELECT FROM app.room_members h WHERE h.room_id=r.id AND h.bot_id=(a->>'bot')::uuid)
    AND NOT EXISTS(SELECT FROM app.room_members h LEFT JOIN app.bots b ON b.id=h.bot_id
      WHERE h.room_id=r.id AND h.bot_id IS NOT NULL AND (b.state IS DISTINCT FROM 'active'
       OR b.tenant_id IS DISTINCT FROM r.tenant_id OR NOT (g.constraints->'group_bots' ? h.bot_id::text)))
  ), named AS (SELECT * FROM eligible WHERE strpos(lower(body),lower(title))>0)
  SELECT jsonb_object_agg(id,title) INTO targets FROM eligible
   WHERE id IN (SELECT id FROM named) OR (id=last_group AND NOT EXISTS(SELECT FROM named))
   HAVING count(*)=1;
  IF targets IS NOT NULL THEN material:=material||jsonb_build_object('group_targets',targets); END IF;
 END IF;
 RETURN material;
END $$;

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
  -- 发言计入十条上限。已答完的发言不要求其他成员再开一轮。
  IF outcome IN ('published','answered_once') THEN total:=total+1; END IF;
  IF outcome='answered_once' THEN w:=w||jsonb_build_object('before',(w->>'before')::int+1); END IF;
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

CREATE OR REPLACE FUNCTION app.record_dm_evidence() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE ids jsonb; anchor uuid;
BEGIN
 IF NEW.kind='model' AND NEW.state='dispatching' AND NEW.args_ref#>>'{spec,Purpose}'='dm.reply'
    AND NEW.args_ref#>>'{spec,OutputMode}'<>'context.compact' THEN
  UPDATE app.dm_inputs SET model_id=NEW.id WHERE tenant_id=NEW.tenant_id AND answer_id IS NULL
   AND (NEW.args_ref#>'{spec,InputIDs}') ? source_id::text;
 ELSIF NEW.action='SendMessage' AND NEW.state='succeeded' AND NEW.receipt->>'message_id' IS NOT NULL
   AND NOT NEW.receipt ? 'posted_group' THEN
  SELECT reply_to_id INTO STRICT anchor FROM app.messages WHERE effect_id=NEW.id AND state='published';
  ids:=coalesce(NEW.receipt->'answered',NEW.receipt#>'{frames,seal,answered}',
   CASE WHEN jsonb_array_length(NEW.args_ref->'sources')=1 THEN jsonb_build_array(anchor) ELSE '[]'::jsonb END);
  UPDATE app.dm_inputs SET answer_id=(NEW.receipt->>'message_id')::uuid
   WHERE tenant_id=NEW.tenant_id AND answer_id IS NULL AND ids ? source_id::text
    AND model_id=(NEW.args_ref->>'model')::uuid;
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION app.read_message(token bytea,room uuid,msg uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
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
 THEN
  delivery:='read';
  -- 只有同一次私聊确已在个人群发布时，才提示用户去群里看。
  IF EXISTS(SELECT FROM app.dm_inputs i JOIN app.publications p ON p.model_id=i.model_id
    JOIN app.messages b ON b.id=p.message_id AND b.room_id=p.room_id AND b.state='published'
    JOIN app.rooms r ON r.id=b.room_id JOIN app.grants g ON g.id=(p.permit#>>'{request_source_manifest,grant}')::uuid
    WHERE i.source_id=msg AND i.room_id=room AND p.receipts->>'posted_group'=r.id::text
     AND app.personal_room(r,g.principal_id) AND g.actions @> ARRAY['group.chat','group.post']
     AND g.revision::text=p.permit#>>'{request_source_manifest,revision}'
     AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp())
  THEN result:=result||jsonb_build_object('posted',true); END IF;
 ELSIF EXISTS(SELECT FROM app.dm_inputs i JOIN run.events e ON e.id=i.event_id WHERE i.source_id=msg AND e.state='dead')
  OR EXISTS(SELECT FROM app.rooms q WHERE q.id=room AND q.kind='group' AND
    (q.wave#>>'{current,source}' IS DISTINCT FROM msg::text OR q.wave#>>'{current,state}'='closed'))
 THEN delivery:='unconfirmed'; END IF;
 RETURN result||jsonb_build_object('delivery',delivery);
END $$;

CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE opened jsonb; dest jsonb; actual_bot uuid; via text; routed text; f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid; batch jsonb; quiet boolean:=false; reaction text; posted uuid; follow boolean:=true;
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
 IF args ? 'continue_discussion' THEN
  IF NOT permit->'request_source_manifest' ? 'personal_group' OR jsonb_typeof(args->'continue_discussion')<>'boolean'
   OR ((m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb->'properties' ? 'continue_discussion') IS NOT TRUE
   THEN RAISE check_violation; END IF;
  follow:=(args->>'continue_discussion')::boolean;
  args:=args-'continue_discussion';
 END IF;
 -- 一次只发布到一个目的地。模型只能从密封候选选群，不能改发言者、转发历史或混合执行。
 IF args ? 'post_group' THEN
  IF args->'post_group'<>'null' THEN
   IF a.task_id IS NOT NULL OR a.mode='work' OR permit->'request_source_manifest' ? 'personal_group'
    OR jsonb_array_length(answered) IS DISTINCT FROM 1 OR m.args_ref#>>'{spec,Purpose}' IS DISTINCT FROM 'dm.reply'
    OR m.args_ref#>>'{spec,OutputMode}' NOT IN ('publish_complete','publish_frames')
    OR jsonb_typeof(args->'post_group')<>'string' OR octet_length(txt)>1024
    OR ((m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb#>'{properties,post_group,enum}' ? (args->>'post_group')) IS NOT TRUE
    OR coalesce(args->'create_group','null')<>'null' OR coalesce(args->'reaction','null')<>'null'
    OR (CASE f.args_ref#>>'{call,Name}'
       WHEN 'TaskAction' THEN args-ARRAY['post_group','create_group','reaction']<>jsonb_build_object('reply',txt,'task_description','','actions','[]'::jsonb)
       WHEN 'SendMessage' THEN args-ARRAY['post_group','create_group','reaction']<>jsonb_build_object('body',txt)
       ELSE true END)
    THEN RAISE insufficient_privilege; END IF;
   posted:=(args->>'post_group')::uuid;
   dest:=app.group_scope(a.tenant_id,posted,(permit#>>'{request_source_manifest,owner}')::uuid,
    (permit#>>'{request_source_manifest,bot}')::uuid);
   IF dest->>'grant' IS DISTINCT FROM permit#>>'{request_source_manifest,grant}'
    OR dest->>'revision' IS DISTINCT FROM permit#>>'{request_source_manifest,revision}'
    OR (app.turn_material(a.root_id,permit->'request_source_manifest')->'group_targets' ? posted::text) IS NOT TRUE
    THEN RAISE insufficient_privilege; END IF;
  END IF;
  args:=args-'post_group';
 END IF;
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
 IF posted IS NOT NULL THEN
  -- 将原私聊标为已处理，不生成第二条消息，群内没有私聊父消息或附件。
  UPDATE app.dm_inputs i SET action_id=i.event_id WHERE i.source_id=src AND i.room_id=room AND i.tenant_id=a.tenant_id
   AND i.origin=a.root_id AND i.model_id=m.id AND i.answer_id IS NULL AND i.action_id IS NULL;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  room:=posted;
  src:=NULL;
  permit:=permit||jsonb_build_object('delivery_scope',dest);
 ELSIF a.mode='work' AND target.checkpoint ? 'reply_scope' THEN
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
 IF posted IS NOT NULL THEN result:=result||jsonb_build_object('posted_group',posted); END IF;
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
  PERFORM app.advance_group(room,a.root_id,CASE WHEN result ? 'message_id' AND NOT follow THEN 'answered_once' WHEN result ? 'message_id' THEN 'published' WHEN result ? 'pass' THEN 'pass' WHEN result ? 'reacted' THEN 'reaction' ELSE 'accepted' END);
 END IF;
 IF change_id IS NOT NULL THEN
  UPDATE app.dm_inputs i SET action_id=e.id FROM run.events e WHERE e.kind='requirements_changed'
   AND e.source='task' AND e.tenant_id=i.tenant_id AND i.source_id=change_id AND e.dedupe_key=change_id::text;
 END IF;
 RETURN result;
END $$;

-- +goose StatementEnd
