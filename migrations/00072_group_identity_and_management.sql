-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,72)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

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
 -- 完整来源仍参加授权指纹，群聊保留稳定的群 ID 和显示名，私聊不带来源房间 ID。
 -- 群内工作接棒时没有跨会话历史，保留原来的 JSON null。
 IF jsonb_typeof(material->'prior')='array' THEN
  material:=jsonb_set(material,'{prior}',coalesce((SELECT jsonb_agg(jsonb_strip_nulls(
    (CASE WHEN x->>'kind'='group' THEN x ELSE x-'room_id' END)-ARRAY['id','question','message_revision']) ORDER BY i)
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
DECLARE m app.messages; refs jsonb; prior jsonb; recent jsonb; late boolean; choices jsonb; ref jsonb; previous_action text; previous_name text; via text; identity_data jsonb;
BEGIN
 SELECT * INTO STRICT m FROM app.messages WHERE id=(a->>'source')::uuid AND room_id=(a->>'room')::uuid
  AND sender_id=(a->>'owner')::uuid AND state='published';
 IF EXISTS(SELECT FROM app.room_members WHERE room_id=m.room_id AND joined_seq>m.seq) THEN RAISE insufficient_privilege; END IF;
 SELECT EXISTS(SELECT FROM run.tasks WHERE root_id=turn) INTO late;
 IF NOT late THEN
  -- 以 ID 区分同名群，群名仅用于展示。
  SELECT jsonb_build_object('room_id',r.id,'group_title',r.title) INTO STRICT identity_data
   FROM app.rooms r WHERE r.id=m.room_id AND r.tenant_id=m.tenant_id AND r.owner_user_id=m.sender_id AND r.kind='group' AND r.state='active';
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
  -- 每位受权成员轮到时都能管理，执行或澄清成功即收束。被点名接话的成员不作为操作目标。
  WITH named AS (
   SELECT b.id,b.name FROM app.bots b WHERE b.tenant_id=m.tenant_id AND b.owner_user_id=m.sender_id
    AND b.state='active' AND b.id<>(a->>'bot')::uuid
    AND NOT (b.id=ANY(m.mentions) AND strpos(lower(m.body),'@'||lower(b.name))>0)
    AND (strpos(lower(m.body),lower(b.name))>0
     OR (b.id::text=split_part(previous_action,':',2) AND b.name=previous_name))
  )
  SELECT jsonb_build_object(k.action,b.name) INTO choices
  FROM app.rooms r JOIN app.grants g ON g.tenant_id=r.tenant_id AND g.principal_id=r.owner_user_id
   CROSS JOIN named b LEFT JOIN app.room_members h ON h.room_id=r.id AND h.bot_id=b.id
   CROSS JOIN LATERAL (SELECT (CASE WHEN h.bot_id IS NULL THEN 'add:' ELSE 'remove:' END)||b.id AS action) k
  WHERE r.id=m.room_id AND r.revision::text=a->>'audience' AND r.wave#>>'{current,root}'=turn::text
   AND r.wave#>>'{current,bot}'=a->>'bot' AND r.wave#>>'{current,state}'='open'
   AND EXISTS(SELECT FROM app.room_members h1 WHERE h1.room_id=r.id AND h1.bot_id=(a->>'bot')::uuid AND h1.state='active')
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
   coalesce(identity_data,'{}'::jsonb)||
   CASE WHEN choices IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('member_options',choices) END||
   CASE WHEN ref IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('member_reference',ref) END;
END $$;

-- +goose StatementEnd
