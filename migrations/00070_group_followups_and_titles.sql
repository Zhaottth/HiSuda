-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,70)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

CREATE OR REPLACE FUNCTION app.personal_prior(a jsonb,m app.messages) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE prior jsonb;
BEGIN
 IF NOT EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'group.chat'=ANY(actions)
   AND constraints->'group_bots' ? (a->>'bot')) THEN RETURN '[]'; END IF;
  SELECT coalesce(jsonb_agg(x ORDER BY x.id),'[]') INTO prior FROM (
   SELECT y.id,y.room_id,q.id AS question,r.kind,CASE WHEN r.kind='group' THEN r.title END AS group_title,
    CASE WHEN c.room_id IS NULL THEN left(q.body,96) END AS input,left(y.body,128) AS answer,y.message_revision
   FROM app.publications p JOIN app.messages y ON y.id=p.message_id JOIN app.messages q ON q.id=y.reply_to_id
   JOIN app.rooms r ON r.id=y.room_id JOIN app.room_members h ON h.room_id=r.id AND h.bot_id=y.sender_id
   JOIN app.room_members u ON u.room_id=r.id AND u.user_id=r.owner_user_id
   JOIN run.history_entries z ON z.session_id=(a->>'session')::uuid AND z.entry_key='input/'||q.id AND z.redacted_at IS NULL
   -- 成员变更回执可按变更后的版本回看，仅投影已公开答复，不带入变更前的用户原话。
   LEFT JOIN app.group_changes c ON c.tenant_id=r.tenant_id AND c.room_id=r.id AND c.owner_id=r.owner_user_id
    AND c.request_key='bot/'||q.id AND c.response=p.receipts->'member_change' AND c.response->>'revision'=r.revision::text
    AND c.expected_revision::text=p.permit#>>'{request_source_manifest,audience}'
   WHERE y.room_id<>m.room_id AND y.tenant_id=m.tenant_id AND y.sender_id=(a->>'bot')::uuid AND y.sender_kind='bot'
    AND q.sender_id=m.sender_id AND q.room_id=r.id AND r.owner_user_id=m.sender_id AND r.state='active'
    AND h.state='active' AND u.state='active' AND greatest(h.joined_seq,u.joined_seq)<=q.seq
    AND ((r.kind='dm' AND r.dm_bot_id=y.sender_id) OR app.personal_room(r,m.sender_id))
    AND NOT EXISTS(SELECT FROM app.room_members z2 WHERE z2.room_id=r.id AND z2.joined_seq>CASE WHEN c.room_id IS NULL THEN q.seq ELSE y.seq END)
    AND NOT EXISTS(SELECT FROM run.history_entries e WHERE e.root_id=z.root_id AND e.session_id=z.session_id AND e.redacted_at IS NOT NULL)
    AND y.state='published' AND q.state='published' AND y.file_share IS NULL AND q.file_share IS NULL
    AND p.permit#>>'{request_source_manifest,session}'=a->>'session'
    AND p.permit#>>'{request_source_manifest,source_revision}'=q.message_revision::text
    AND (p.permit#>>'{request_source_manifest,audience}'=r.revision::text OR c.room_id IS NOT NULL)
    AND p.permit#>>'{request_source_manifest,grant}'=a->>'grant'
    AND p.permit#>>'{request_source_manifest,revision}'=a->>'revision'
    AND p.permit#>>'{request_source_manifest,security}'=a->>'security'
    AND p.permit#>>'{request_source_manifest,data}'=a->>'data'
    AND p.permit#>>'{request_source_manifest,policy}'=a->>'policy'
    AND z.body#>>'{message,content}'=q.body
   ORDER BY y.id DESC LIMIT 2 FOR SHARE OF q,y,z) x;
 RETURN prior;
END $$;

CREATE OR REPLACE FUNCTION app.dm_manifest(root uuid,sid uuid,spec jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a jsonb; t uuid; m app.messages; perm jsonb; src text; audience text; fingerprint text; work jsonb:='{}'; w jsonb; history jsonb:='[]'; material jsonb; content text; idx text; extra text; decision boolean; silent boolean:=false; delegates jsonb; candidates jsonb;
 prompt text:=app.frame_prompt();
BEGIN
 SELECT tenant_id,authority_snapshot INTO STRICT t,a FROM run.root_scopes WHERE id=root;
 perm:=app.turn_scope(t,root,a);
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
  IF delegates<>'[]' THEN
   material:=material||jsonb_build_object('delegate_bots',delegates);
   -- 名称只帮助模型匹配用户点名的对象。执行仍逐跳核对 ID、版本和受理策略。
   IF app.chat_text_allowed(root) THEN
    material:=material||jsonb_build_object('delegate_names',(SELECT jsonb_object_agg(b.id,b.name)
      FROM app.bots b WHERE b.tenant_id=t AND delegates ? b.id::text));
   END IF;
  END IF;
  prompt:='Use TaskAction alone for actions. For chat only, stream LF NDJSON: each record has v=1, capability=SendMessage, stream_key=STREAM_KEY. op=open with content_kind=text, then op=append with segment_seq from 1 and text, then op=seal with last_segment_seq and answered input IDs.';
 END IF;
 idx:=jsonb_build_object('task_index',material->'task_index')::text;
 fingerprint:=encode(sha256(convert_to(jsonb_build_array(a,CASE WHEN NOT decision AND app.work_allowed(root) AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=root AND wait_generation>0) THEN material-'task_index' ELSE material END)::text,'UTF8')),'hex');
 -- 完整来源仍参加授权指纹，模型只见有权读取的对话、来源类型和群名。
 IF material ? 'prior' THEN
  material:=jsonb_set(material,'{prior}',coalesce((SELECT jsonb_agg(jsonb_strip_nulls(
    x-ARRAY['id','room_id','question','message_revision']) ORDER BY i)
    FROM jsonb_array_elements(material->'prior') WITH ORDINALITY t(x,i)),'[]'));
 END IF;
 content:=(material-ARRAY['refs','ids'])::text;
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
 CASE WHEN spec IS NULL THEN jsonb_build_object('recipient_dm',
   decision AND delegates<>'[]' AND app.chat_text_allowed(root)
   AND EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'task.reply_dm'=ANY(actions)),
   'chat_tokens',
   CASE WHEN decision AND app.chat_text_allowed(root) THEN (SELECT token_limit FROM run.root_scopes WHERE id=root) ELSE 0 END,
   'index_text',idx,'turn_text',content,'batch_text',
  (material-ARRAY['refs','ids','task_index'])::text) ELSE '{}'::jsonb END||
 jsonb_build_object('sources',material->'ids','source_refs',material->'refs','read_scope',src,'audience_scope',audience,'request_source_manifest',a,
 'release_manifest',fingerprint,'body',m.body,'prompt',prompt,'file_share',app.current_share(m.room_id,(a->>'grant')::uuid),'act',EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions)));
END $$;

CREATE OR REPLACE FUNCTION app.group_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE m app.messages; refs jsonb; prior jsonb; recent jsonb; late boolean; choices jsonb; ref jsonb; previous_action text; previous_name text; via text;
BEGIN
 SELECT * INTO STRICT m FROM app.messages WHERE id=(a->>'source')::uuid AND room_id=(a->>'room')::uuid
  AND sender_id=(a->>'owner')::uuid AND state='published';
 IF EXISTS(SELECT FROM app.room_members WHERE room_id=m.room_id AND joined_seq>m.seq) THEN RAISE insufficient_privilege; END IF;
 SELECT EXISTS(SELECT FROM run.tasks WHERE root_id=turn) INTO late;
 IF NOT late THEN
  SELECT coalesce(jsonb_agg(x ORDER BY x.seq),'[]') INTO recent FROM (
   SELECT id,seq,sender_id,left(body,96) AS text,message_revision FROM (
     SELECT y.*,sum(160+octet_length(left(y.body,96))) OVER(ORDER BY y.seq DESC) AS size
     FROM app.messages y WHERE y.room_id=m.room_id
      AND y.seq>=(SELECT max(joined_seq) FROM app.room_members WHERE room_id=m.room_id)
      AND y.state='published' AND y.id<>m.id AND y.file_share IS NULL
     ORDER BY y.seq DESC LIMIT 24) recent_rows WHERE size<=900) x;
  prior:=app.personal_prior(a,m);
  -- 只取紧邻的群内已提交回执。正文、引用、私聊及其他群均不能提供操作目标。
  IF m.reply_to_id IS NULL AND cardinality(m.mentions)<=1 AND NOT EXISTS(
   SELECT FROM app.bots b WHERE b.tenant_id=m.tenant_id AND b.owner_user_id=m.sender_id AND b.state='active'
    AND strpos(lower(m.body),lower(b.name))>0 AND NOT (b.id=ANY(m.mentions)))
  THEN
   SELECT CASE WHEN c.operation='add' THEN 'remove:'||c.bot_id ELSE p.receipts#>>'{member_clarification,choice}' END,
    coalesce(c.response->>'name',p.receipts#>>'{member_clarification,name}'),
    CASE WHEN c.operation='add' THEN 'added' ELSE 'clarification' END
   INTO previous_action,previous_name,via
   FROM app.messages y JOIN app.publications p ON p.message_id=y.id AND p.room_id=y.room_id AND p.effect_id=y.effect_id
   JOIN run.effects e ON e.id=p.effect_id AND e.state='succeeded' AND e.receipt=p.receipts
   LEFT JOIN app.group_changes c ON c.room_id=m.room_id AND c.tenant_id=m.tenant_id AND c.owner_id=m.sender_id
    AND c.request_key='bot/'||y.reply_to_id AND c.response=p.receipts->'member_change' AND c.root_id=e.root_id
    AND c.response->>'revision'=a->>'audience' AND c.expected_revision::text=p.permit#>>'{request_source_manifest,audience}'
   WHERE y.room_id=m.room_id AND y.tenant_id=m.tenant_id AND y.state='published' AND y.seq=m.seq-1
    AND y.wave_epoch=m.wave_epoch-1 AND y.sender_kind='bot' AND y.message_revision::text=p.receipts->>'message_revision'
    AND y.seq>=(SELECT max(joined_seq) FROM app.room_members WHERE room_id=m.room_id)
    AND p.permit#>>'{request_source_manifest,grant}'=a->>'grant'
    AND p.permit#>>'{request_source_manifest,revision}'=a->>'revision'
    AND p.permit#>>'{request_source_manifest,owner}'=a->>'owner'
    AND p.permit#>>'{request_source_manifest,security}'=a->>'security'
    AND p.permit#>>'{request_source_manifest,policy}'=a->>'policy'
    AND p.permit#>>'{request_source_manifest,data}'=a->>'data'
    AND (c.operation='add' OR p.receipts ? 'member_clarification' AND p.permit#>>'{request_source_manifest,audience}'=a->>'audience');
  END IF;
  -- 只给首位发言者一个有效候选，方向由当前成员关系限定，意图由主模型判断。
  WITH named AS (
   SELECT b.id,b.name FROM app.bots b WHERE b.tenant_id=m.tenant_id AND b.owner_user_id=m.sender_id
    AND b.state='active' AND b.id<>(a->>'bot')::uuid AND (strpos(lower(m.body),lower(b.name))>0
     OR (b.id::text=split_part(previous_action,':',2) AND b.name=previous_name))
  )
  SELECT jsonb_build_object(k.action,b.name) INTO choices
  FROM app.rooms r JOIN app.grants g ON g.tenant_id=r.tenant_id AND g.principal_id=r.owner_user_id
   CROSS JOIN named b LEFT JOIN app.room_members h ON h.room_id=r.id AND h.bot_id=b.id
   CROSS JOIN LATERAL (SELECT (CASE WHEN h.bot_id IS NULL THEN 'add:' ELSE 'remove:' END)||b.id AS action) k
  WHERE r.id=m.room_id AND r.revision::text=a->>'audience' AND r.wave#>>'{current,root}'=turn::text
   AND r.wave#>>'{current,round}'='1' AND r.wave#>>'{current,cursor}'='0' AND cardinality(m.mentions)<=1
   AND g.id=(a->>'grant')::uuid AND g.revision::text=a->>'revision' AND 'group.manage'=ANY(g.actions)
   AND (SELECT count(*) FROM named)=1 AND (previous_action IS NULL OR previous_action=k.action)
   AND g.constraints->'group_bots' ? b.id::text AND NOT EXISTS(
    SELECT FROM app.bots x WHERE x.tenant_id=r.tenant_id AND x.owner_user_id=r.owner_user_id
     AND x.id<>b.id AND x.state='active' AND lower(x.name)=lower(b.name))
   AND (h.bot_id IS NOT NULL OR (SELECT count(*) FROM app.room_members j WHERE j.room_id=r.id AND j.bot_id IS NOT NULL)<6);
  IF choices IS NOT NULL AND previous_action IS NOT NULL THEN
   ref:=jsonb_build_object('via',via,'name',previous_name);
  END IF;
 END IF;
 refs:=jsonb_build_array(jsonb_build_array(m.id,m.seq,m.message_revision,m.reply_to_id,NULL));
 RETURN jsonb_build_object('ids',jsonb_build_array(m.id),'refs',refs,'inputs',jsonb_build_array(
   jsonb_build_object('id',m.id,'seq',m.seq,'revision',m.message_revision,'text',m.body,'parent',m.reply_to_id)),
   'recent',recent,'prior',prior,'author',a->'owner','task_index',app.task_index(a))||
   CASE WHEN choices IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('member_options',choices) END||
   CASE WHEN ref IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('member_reference',ref) END;
END $$;

CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE opened jsonb; dest jsonb; actual_bot uuid; via text; routed text; f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid; batch jsonb; quiet boolean:=false; reaction text; posted uuid; follow boolean:=true; member_action text; changed jsonb; grant_row app.grants; projection jsonb; member_room jsonb; clarification jsonb;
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
 -- 变动和答复共用一个已密封意图。拒绝越群、混合执行和客户端自报的成员。
 IF args ? 'member_change' THEN
  IF args->'member_change'<>'null' THEN
   member_action:=args->>'member_change';
   IF a.task_id IS NOT NULL OR a.mode='work'
    OR jsonb_array_length(answered) IS DISTINCT FROM 1 OR answered->>0 IS DISTINCT FROM src::text
    OR m.args_ref#>>'{spec,Purpose}' IS DISTINCT FROM 'dm.reply'
    OR args->'reaction' IS DISTINCT FROM 'null'::jsonb
    OR jsonb_typeof(args->'member_change')<>'string' OR (member_action<>'clarify' AND split_part(member_action,':',1) NOT IN ('add','remove'))
    OR ((m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb#>'{properties,member_change,enum}' ? member_action) IS NOT TRUE
    THEN RAISE insufficient_privilege; END IF;
   IF permit->'request_source_manifest' ? 'personal_group' THEN
    projection:=app.group_material(a.root_id,permit->'request_source_manifest')->'member_options';
    IF args->'continue_discussion' IS DISTINCT FROM 'false'::jsonb THEN RAISE insufficient_privilege; END IF;
    IF member_action='clarify' THEN
     -- 记录唯一待确认对象，不改成员，不准后续发言者重复代答。
     SELECT jsonb_build_object('choice',key,'name',value) INTO STRICT clarification FROM jsonb_each_text(projection);
    ELSIF (projection ? member_action) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
   ELSE
    -- 私聊变更只影响点名群。锁定后复核原模型所见群、版本、授权及动作，不搬运私聊内容。
    IF member_action='clarify' OR m.args_ref#>>'{spec,OutputMode}' NOT IN ('publish_complete','publish_frames') OR args ? 'continue_discussion'
     OR coalesce(args->'create_group','null')<>'null' OR coalesce(args->'post_group','null')<>'null'
     THEN RAISE insufficient_privilege; END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(a.tenant_id::text,103));
    member_room:=(m.args_ref#>>'{spec,Messages,-1,content}')::jsonb->'member_group';
    dest:=app.group_scope(a.tenant_id,(member_room->>'id')::uuid,(permit#>>'{request_source_manifest,owner}')::uuid,
     (permit#>>'{request_source_manifest,bot}')::uuid);
    projection:=app.turn_material(a.root_id,permit->'request_source_manifest');
    IF dest->>'grant' IS DISTINCT FROM permit#>>'{request_source_manifest,grant}'
     OR dest->>'revision' IS DISTINCT FROM permit#>>'{request_source_manifest,revision}'
     OR dest->>'audience' IS DISTINCT FROM member_room->>'revision'
     OR projection->'member_group' IS DISTINCT FROM member_room
     OR (projection->'member_options' ? member_action) IS NOT TRUE
     THEN RAISE insufficient_privilege; END IF;
   END IF;
   IF (CASE f.args_ref#>>'{call,Name}'
     WHEN 'TaskAction' THEN args-ARRAY['member_change','continue_discussion','reaction','create_group','post_group']<>jsonb_build_object('reply',txt,'task_description','','actions','[]'::jsonb)
     WHEN 'SendMessage' THEN args-ARRAY['member_change','continue_discussion','reaction','create_group','post_group']<>jsonb_build_object('body',txt)
     ELSE true END) OR (member_room IS NULL AND args ?| ARRAY['create_group','post_group'])
    THEN RAISE insufficient_privilege; END IF;
  END IF;
  args:=args-'member_change';
 END IF;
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
 ELSIF member_action IS NULL AND permit->'request_source_manifest' ? 'personal_group' AND a.task_id IS NULL AND batch IS NULL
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
 IF clarification IS NOT NULL THEN
  txt:='你是想把'||(clarification->>'name')||CASE WHEN split_part(clarification->>'choice',':',1)='remove' THEN '移出群聊吗？' ELSE '加入群聊吗？' END;
  UPDATE app.rooms SET wave=jsonb_set(wave,'{current}',(wave->'current')||jsonb_build_object(
   'state','closed','reason','member_clarification','published',(wave#>>'{current,published}')::int+1))
   WHERE id=room AND wave#>>'{current,state}'='open' AND wave#>>'{current,root}'=a.root_id::text
    AND revision::text=permit#>>'{request_source_manifest,audience}';
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 ELSIF member_action IS NOT NULL THEN
  SELECT * INTO STRICT grant_row FROM app.grants WHERE id=(permit#>>'{request_source_manifest,grant}')::uuid
   AND tenant_id=a.tenant_id AND principal_id=(permit#>>'{request_source_manifest,owner}')::uuid
   AND revision=(permit#>>'{request_source_manifest,revision}')::bigint FOR SHARE;
  IF member_room IS NOT NULL THEN
   changed:=app.edit_personal_group(grant_row,(member_room->>'id')::uuid,'dm/'||src,(member_room->>'revision')::bigint,
    split_part(member_action,':',1),split_part(member_action,':',2)::uuid,NULL);
   txt:='已将'||(changed->>'name')||CASE WHEN changed->>'operation'='add' THEN '加入' ELSE '移出' END||'群聊「'||(member_room->>'title')||'」。';
  ELSE
   changed:=app.edit_personal_group(grant_row,room,'bot/'||src,(permit#>>'{request_source_manifest,audience}')::bigint,
     split_part(member_action,':',1),split_part(member_action,':',2)::uuid,a.root_id);
   txt:=CASE WHEN changed->>'operation'='add' THEN '已将'||(changed->>'name')||'加入群聊。'
    ELSE '已将'||(changed->>'name')||'移出群聊。' END;
  END IF;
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
 IF clarification IS NOT NULL THEN result:=result||jsonb_build_object('member_clarification',clarification); END IF;
 IF changed IS NOT NULL THEN result:=result||jsonb_build_object('member_change',changed); END IF;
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
 IF changed IS NULL AND clarification IS NULL AND permit->'request_source_manifest' ? 'personal_group' AND a.task_id IS NULL THEN
  PERFORM app.advance_group(room,a.root_id,CASE WHEN result ? 'message_id' AND NOT follow THEN 'answered_once' WHEN result ? 'message_id' THEN 'published' WHEN result ? 'pass' THEN 'pass' WHEN result ? 'reacted' THEN 'reaction' ELSE 'accepted' END);
 END IF;
 IF change_id IS NOT NULL THEN
  UPDATE app.dm_inputs i SET action_id=e.id FROM run.events e WHERE e.kind='requirements_changed'
   AND e.source='task' AND e.tenant_id=i.tenant_id AND i.source_id=change_id AND e.dedupe_key=change_id::text;
 END IF;
 RETURN result;
END $$;

-- +goose StatementEnd
