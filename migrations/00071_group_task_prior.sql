-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,71)::bigint)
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
 -- 完整来源仍参加授权指纹，模型只见有权读取的对话、来源类型和群名。
 -- 群内工作接棒时没有跨会话历史，保留原来的 JSON null。
 IF jsonb_typeof(material->'prior')='array' THEN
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

-- +goose StatementEnd
