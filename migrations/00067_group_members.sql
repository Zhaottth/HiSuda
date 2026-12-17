-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,67)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 只归档个人群。保留原房间、历史消息、成员变更凭据和私聊。
ALTER TABLE app.rooms DROP CONSTRAINT rooms_state_check,
 ADD CHECK(state='active' OR (kind='group' AND state='archived'));
CREATE TABLE app.group_changes(
 tenant_id uuid NOT NULL, owner_id uuid NOT NULL, room_id uuid NOT NULL,
 request_key text NOT NULL, expected_revision bigint NOT NULL, operation text NOT NULL,
 bot_id uuid, root_id uuid, response jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,owner_id,request_key), UNIQUE(room_id,expected_revision),
 FOREIGN KEY(tenant_id,room_id) REFERENCES app.rooms(tenant_id,id),
 CHECK(operation IN ('add','remove','archive') AND (bot_id IS NULL)=(operation='archive'))
);
ALTER TABLE app.group_changes ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.group_changes FORCE ROW LEVEL SECURITY;
CREATE POLICY changes_owner ON app.group_changes TO hisuda_owner USING(true);
REVOKE ALL ON app.group_changes FROM PUBLIC,hisuda_api,hisuda_runtime;
CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON app.group_changes FOR EACH ROW EXECUTE FUNCTION app.immutable_fact();

-- 群主和主模型共用一笔事务，先查原键，拒绝旧版本覆盖和越权操作。
CREATE FUNCTION app.edit_personal_group(g app.grants,rid uuid,k text,expected bigint,op text,target uuid,origin uuid)
 RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r app.rooms; prior app.group_changes; result jsonb; label text; total int;
BEGIN
 IF NOT g.actions @> ARRAY['group.manage','group.chat','bot.read','message.send','dm.infer']
  OR g.revoked_at IS NOT NULL OR g.expires_at<=clock_timestamp()
  OR jsonb_typeof(g.constraints->'group_bots') IS DISTINCT FROM 'array'
  THEN RAISE insufficient_privilege; END IF;
 IF expected IS NULL OR expected<1 OR k IS NULL OR length(k) NOT BETWEEN 4 AND 260 OR op IS NULL
   OR op NOT IN ('add','remove','archive') OR (op='archive')<>(target IS NULL)
   OR (op='archive' AND origin IS NOT NULL) THEN RAISE check_violation; END IF;
 SELECT * INTO STRICT r FROM app.rooms WHERE id=rid AND tenant_id=g.tenant_id
  AND owner_user_id=g.principal_id AND kind='group' FOR UPDATE;
 SELECT * INTO prior FROM app.group_changes WHERE tenant_id=g.tenant_id AND owner_id=g.principal_id AND request_key=k;
 IF FOUND THEN
  IF prior.room_id<>rid OR prior.expected_revision<>expected OR prior.operation<>op OR prior.bot_id IS DISTINCT FROM target
    OR prior.root_id IS DISTINCT FROM origin THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 IF NOT app.personal_room(r,g.principal_id) THEN RAISE no_data_found; END IF;
 IF r.revision<>expected THEN RAISE SQLSTATE 'HS001'; END IF;
 IF EXISTS(SELECT FROM app.room_members h WHERE h.room_id=rid AND h.bot_id IS NOT NULL
    AND NOT (g.constraints->'group_bots' ? h.bot_id::text)) THEN RAISE insufficient_privilege; END IF;
 -- 群回合和工作未结束时不改受众，仅允许当前回合自身的明确成员指令收束本轮。
 IF r.wave#>>'{retiring,state}'='retiring' OR
  (origin IS NULL AND r.wave#>>'{current,state}'='open') OR
  (origin IS NOT NULL AND (r.wave#>>'{current,state}' IS DISTINCT FROM 'open' OR r.wave#>>'{current,root}' IS DISTINCT FROM origin::text))
  OR EXISTS(SELECT FROM run.tasks t JOIN run.root_scopes s ON s.id=t.root_id
     WHERE s.tenant_id=g.tenant_id AND s.authority_snapshot->>'room'=rid::text AND t.state IN ('ready','waiting','running'))
  OR EXISTS(SELECT FROM run.effects f JOIN run.root_scopes s ON s.id=f.root_id
     WHERE s.tenant_id=g.tenant_id AND s.authority_snapshot->>'room'=rid::text AND f.root_id IS DISTINCT FROM origin
      AND f.state IN ('dispatching','unknown','pending'))
  THEN RAISE SQLSTATE 'HS001'; END IF;
 IF op='archive' THEN
  UPDATE app.rooms SET state='archived',revision=revision+1,creation_key='archived/'||rid WHERE id=rid;
 ELSE
  SELECT name INTO label FROM app.bots WHERE id=target AND owner_user_id=g.principal_id
    AND tenant_id=g.tenant_id AND state='active' AND g.constraints->'group_bots' ? id::text FOR SHARE;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  SELECT count(*) INTO total FROM app.room_members WHERE room_id=rid AND bot_id IS NOT NULL;
  IF op='add' THEN
   IF total>=6 THEN RAISE SQLSTATE 'HS001'; END IF;
   INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,bot_id,role,state,joined_seq)
    VALUES(g.tenant_id,rid,g.tenant_id,target,'bot','active',r.next_message_seq);
  ELSE
   IF total<=1 THEN RAISE SQLSTATE 'HS001'; END IF;
   DELETE FROM app.room_members WHERE room_id=rid AND tenant_id=g.tenant_id AND bot_id=target AND role='bot';
   IF NOT FOUND THEN RAISE SQLSTATE 'HS001'; END IF;
  END IF;
  -- 原有成员触发器已递增房间版本。成员相同的两个已有群不能合并历史。
  UPDATE app.rooms SET creation_key='edited/'||rid WHERE id=rid;
 END IF;
 IF origin IS NOT NULL THEN
  UPDATE app.rooms SET wave=jsonb_set(wave,'{current}',(wave->'current')||
   jsonb_build_object('state','closed','reason','members_changed','published',(wave#>>'{current,published}')::int+1)) WHERE id=rid;
 END IF;
 SELECT jsonb_build_object('version',1,'room_id',id,'revision',revision,'operation',op,'bot_id',target,'name',label) INTO result FROM app.rooms WHERE id=rid;
 INSERT INTO app.group_changes(tenant_id,owner_id,room_id,request_key,expected_revision,operation,bot_id,root_id,response)
 VALUES(g.tenant_id,g.principal_id,rid,k,expected,op,target,origin,result);
 RETURN result;
END $$;
REVOKE EXECUTE ON FUNCTION app.edit_personal_group(app.grants,uuid,text,bigint,text,uuid,uuid) FROM PUBLIC,hisuda_api,hisuda_runtime;

CREATE FUNCTION app.change_group(token bytea,rid uuid,k text,expected bigint,op text,target uuid)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'group.manage',NULL);
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended(g.tenant_id::text,103));
 RETURN app.edit_personal_group(g,rid,'ui/'||k,expected,op,target,NULL);
END $$;
REVOKE EXECUTE ON FUNCTION app.change_group(bytea,uuid,text,bigint,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.change_group(bytea,uuid,text,bigint,text,uuid) TO hisuda_api;
CREATE OR REPLACE FUNCTION app.personal_groups(token bytea) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'group.chat',NULL); result jsonb;
BEGIN
 IF NOT g.actions @> ARRAY['bot.read','message.send','dm.infer'] THEN RAISE insufficient_privilege; END IF;
 WITH allowed AS MATERIALIZED (
  SELECT r.id,r.title,r.revision,r.wave_epoch,r.wave#>>'{current,state}'='open' AS speaking,
   ARRAY(SELECT h.bot_id FROM app.room_members h WHERE h.room_id=r.id AND h.bot_id IS NOT NULL ORDER BY h.bot_id) AS members
  FROM app.rooms r WHERE r.tenant_id=g.tenant_id AND r.owner_user_id=g.principal_id AND r.kind='group'
   AND app.personal_room(r,g.principal_id)
   AND NOT EXISTS(SELECT FROM app.room_members h LEFT JOIN app.bots b ON b.id=h.bot_id
    WHERE h.room_id=r.id AND h.bot_id IS NOT NULL AND (b.state IS DISTINCT FROM 'active'
     OR NOT coalesce(g.constraints->'group_bots' ? h.bot_id::text,false)))
 ), notes AS (
  SELECT n.* FROM app.group_quota_notices n JOIN allowed a ON a.id=n.room_id
  JOIN app.messages m ON m.id=n.source_id AND m.room_id=n.room_id AND m.state='published'
  WHERE n.tenant_id=g.tenant_id AND n.payer=g.principal_id AND n.grant_id=g.id AND n.grant_revision=g.revision
  ORDER BY n.created_at DESC,n.source_id LIMIT 32
 )
 SELECT jsonb_build_object('groups',coalesce((SELECT jsonb_agg(jsonb_build_object('room_id',id,'title',title,
  'bots',members,'revision',revision,'manageable','group.manage'=ANY(g.actions),
  'eligible',ARRAY(SELECT b.id FROM app.bots b WHERE b.tenant_id=g.tenant_id AND b.owner_user_id=g.principal_id
   AND b.state='active' AND 'group.manage'=ANY(g.actions) AND g.constraints->'group_bots' ? b.id::text ORDER BY b.id),'speaking',coalesce(speaking,false),'wave_epoch',wave_epoch) ORDER BY id) FROM allowed),'[]'),
  'notices',coalesce((SELECT jsonb_agg(jsonb_build_object('room_id',room_id,'source_id',source_id,
   'wave_epoch',wave_epoch,'code','group_quota') ORDER BY created_at DESC,source_id) FROM notes),'[]')) INTO result;
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION app.ensure_personal_group(g app.grants,k text,label text,ids uuid[]) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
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
 -- 查询当前成员组合。旧建群键只查原群，已移除或成员变更后不能复建。
 SELECT q.* INTO r FROM app.rooms q WHERE q.tenant_id=g.tenant_id AND q.owner_user_id=g.principal_id
  AND q.kind='group' AND q.state='active' AND (prior.id IS NULL OR q.id=(prior.response->>'room_id')::uuid)
  AND ARRAY(SELECT h.bot_id FROM app.room_members h WHERE h.room_id=q.id AND h.bot_id IS NOT NULL ORDER BY h.bot_id)=members
  ORDER BY (q.creation_key=target) DESC,q.id LIMIT 1 FOR UPDATE;
 IF NOT FOUND AND prior.id IS NOT NULL THEN RAISE SQLSTATE 'HS001'; END IF;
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

CREATE OR REPLACE FUNCTION app.group_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE m app.messages; refs jsonb; prior jsonb; recent jsonb; late boolean; choices jsonb;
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
  -- 仅首位发言者可处理当前本人直接点名的一位成员。匹配名称只限定候选，动作由主模型决定。
  SELECT jsonb_object_agg((CASE WHEN h.bot_id IS NULL THEN 'add:' ELSE 'remove:' END)||b.id,b.name) INTO choices
  FROM app.rooms r JOIN app.grants g ON g.tenant_id=r.tenant_id AND g.principal_id=r.owner_user_id
   JOIN app.bots b ON b.tenant_id=r.tenant_id AND b.owner_user_id=r.owner_user_id AND b.state='active'
   LEFT JOIN app.room_members h ON h.room_id=r.id AND h.bot_id=b.id
  WHERE r.id=m.room_id AND r.revision::text=a->>'audience' AND r.wave#>>'{current,root}'=turn::text
   AND r.wave#>>'{current,round}'='1' AND r.wave#>>'{current,cursor}'='0' AND cardinality(m.mentions)<=1
   AND g.id=(a->>'grant')::uuid AND g.revision::text=a->>'revision' AND 'group.manage'=ANY(g.actions)
   AND g.constraints->'group_bots' ? b.id::text AND b.id<>(a->>'bot')::uuid
   AND strpos(lower(m.body),lower(b.name))>0
   AND NOT EXISTS(SELECT FROM app.bots x WHERE x.tenant_id=b.tenant_id AND x.owner_user_id=b.owner_user_id
      AND x.id<>b.id AND x.state='active' AND lower(x.name)=lower(b.name))
   AND (h.bot_id IS NOT NULL OR (SELECT count(*) FROM app.room_members j WHERE j.room_id=r.id AND j.bot_id IS NOT NULL)<6);
 END IF;
 refs:=jsonb_build_array(jsonb_build_array(m.id,m.seq,m.message_revision,m.reply_to_id,NULL));
 RETURN jsonb_build_object('ids',jsonb_build_array(m.id),'refs',refs,'inputs',jsonb_build_array(
   jsonb_build_object('id',m.id,'seq',m.seq,'revision',m.message_revision,'text',m.body,'parent',m.reply_to_id)),
   'recent',recent,'prior',prior,'author',a->'owner','task_index',app.task_index(a))||
   CASE WHEN choices IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('member_options',choices) END;
END $$;

CREATE OR REPLACE FUNCTION app.check_group_receipt(f run.effects) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE auth jsonb; scope jsonb;
BEGIN
 SELECT authority_snapshot INTO STRICT auth FROM run.root_scopes WHERE id=f.root_id AND tenant_id=f.tenant_id;
 IF NOT auth ? 'personal_group' THEN RETURN false; END IF;
 scope:=app.group_scope(f.tenant_id,(auth->>'room')::uuid,(auth->>'owner')::uuid,(auth->>'bot')::uuid);
 -- 变更回执只允许本次事务产生的受众版本增量，仍需现授权和发布事实。
 IF f.receipt ? 'member_change' AND EXISTS(SELECT FROM app.group_changes c WHERE c.root_id=f.root_id
   AND c.room_id=(auth->>'room')::uuid AND c.owner_id=(auth->>'owner')::uuid
   AND c.expected_revision=(auth->>'audience')::bigint AND c.response=f.receipt->'member_change'
   AND c.response->>'revision'=scope->>'audience' AND c.request_key='bot/'||(auth->>'source')) THEN
  scope:=jsonb_set(scope,'{audience}',auth->'audience');
 ELSE
  IF EXISTS(SELECT FROM app.room_members WHERE room_id=(auth->>'room')::uuid AND joined_seq>
     (SELECT seq FROM app.messages WHERE id=(auth->>'source')::uuid)) THEN RAISE insufficient_privilege; END IF;
 END IF;
 IF scope IS DISTINCT FROM auth-ARRAY['turn','epoch','source','source_hash','source_revision']
    OR auth->>'session' IS DISTINCT FROM f.session_id::text OR f.state<>'succeeded'
    OR NOT EXISTS(SELECT FROM app.messages x WHERE x.room_id=(auth->>'room')::uuid AND x.id=(auth->>'source')::uuid
      AND x.sender_id=(auth->>'owner')::uuid AND x.state='published' AND x.message_revision=(auth->>'source_revision')::bigint
      AND encode(sha256(convert_to(x.body,'UTF8')),'hex')=auth->>'source_hash'
      )
    OR f.receipt ? 'message_id' AND NOT EXISTS(SELECT FROM app.messages x JOIN app.publications p ON p.message_id=x.id
      WHERE x.id=(f.receipt->>'message_id')::uuid AND x.room_id=(auth->>'room')::uuid AND x.sender_id=(auth->>'bot')::uuid
       AND x.effect_id=f.id AND x.state='published' AND p.effect_id=f.id AND p.receipts=f.receipt)
 THEN RAISE insufficient_privilege; END IF;
 RETURN true;
END $$;

CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE opened jsonb; dest jsonb; actual_bot uuid; via text; routed text; f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid; batch jsonb; quiet boolean:=false; reaction text; posted uuid; follow boolean:=true; member_action text; changed jsonb; grant_row app.grants;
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
   IF a.task_id IS NOT NULL OR a.mode='work' OR NOT permit->'request_source_manifest' ? 'personal_group'
    OR jsonb_array_length(answered) IS DISTINCT FROM 1 OR answered->>0 IS DISTINCT FROM src::text
    OR m.args_ref#>>'{spec,Purpose}' IS DISTINCT FROM 'dm.reply'
    OR args->'continue_discussion' IS DISTINCT FROM 'false'::jsonb OR args->'reaction' IS DISTINCT FROM 'null'::jsonb
    OR jsonb_typeof(args->'member_change')<>'string' OR split_part(member_action,':',1) NOT IN ('add','remove')
    OR ((m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb#>'{properties,member_change,enum}' ? member_action) IS NOT TRUE
    OR (app.group_material(a.root_id,permit->'request_source_manifest')->'member_options' ? member_action) IS NOT TRUE
    OR (CASE f.args_ref#>>'{call,Name}'
      WHEN 'TaskAction' THEN args-ARRAY['member_change','continue_discussion','reaction']<>jsonb_build_object('reply',txt,'task_description','','actions','[]'::jsonb)
      WHEN 'SendMessage' THEN args-ARRAY['member_change','continue_discussion','reaction']<>jsonb_build_object('body',txt)
      ELSE true END)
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
 IF member_action IS NOT NULL THEN
  SELECT * INTO STRICT grant_row FROM app.grants WHERE id=(permit#>>'{request_source_manifest,grant}')::uuid
   AND tenant_id=a.tenant_id AND principal_id=(permit#>>'{request_source_manifest,owner}')::uuid
   AND revision=(permit#>>'{request_source_manifest,revision}')::bigint FOR SHARE;
  changed:=app.edit_personal_group(grant_row,room,'bot/'||src,(permit#>>'{request_source_manifest,audience}')::bigint,
    split_part(member_action,':',1),split_part(member_action,':',2)::uuid,a.root_id);
  txt:=CASE WHEN changed->>'operation'='add' THEN '已将'||(changed->>'name')||'加入群聊。'
   ELSE '已将'||(changed->>'name')||'移出群聊。' END;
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
 IF changed IS NULL AND permit->'request_source_manifest' ? 'personal_group' AND a.task_id IS NULL THEN
  PERFORM app.advance_group(room,a.root_id,CASE WHEN result ? 'message_id' AND NOT follow THEN 'answered_once' WHEN result ? 'message_id' THEN 'published' WHEN result ? 'pass' THEN 'pass' WHEN result ? 'reacted' THEN 'reaction' ELSE 'accepted' END);
 END IF;
 IF change_id IS NOT NULL THEN
  UPDATE app.dm_inputs i SET action_id=e.id FROM run.events e WHERE e.kind='requirements_changed'
   AND e.source='task' AND e.tenant_id=i.tenant_id AND i.source_id=change_id AND e.dedupe_key=change_id::text;
 END IF;
 RETURN result;
END $$;

-- +goose StatementEnd
