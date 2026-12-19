-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,73)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 只建立说明类技能所需的版本事实。用户资源包、项目和脚本未开放。
CREATE TABLE app.documents(
 id uuid PRIMARY KEY DEFAULT uuidv7(), tenant_id uuid NOT NULL REFERENCES app.tenants(id),
 kind text NOT NULL DEFAULT 'skill' CHECK(kind='skill'),
 scope_type text NOT NULL CHECK(scope_type IN ('platform','user','bot')), scope_id uuid NOT NULL,
 title text NOT NULL CHECK(title ~ '^[a-z0-9]+(-[a-z0-9]+)*$' AND length(title)<=64),
 state text NOT NULL DEFAULT 'disabled' CHECK(state IN ('active','disabled','deleted')),
 current_version int NOT NULL DEFAULT 1, revision bigint NOT NULL DEFAULT 1,
 data_epoch bigint NOT NULL DEFAULT 1, approved int[] NOT NULL DEFAULT '{}',
 origin text NOT NULL DEFAULT 'explicit' CHECK(origin='explicit'), protected boolean NOT NULL DEFAULT true CHECK(protected),
 UNIQUE(tenant_id,id), CHECK(state<>'active' OR current_version=ANY(approved))
);
CREATE INDEX skill_scope ON app.documents(scope_type,scope_id,title,id) WHERE state='active';
CREATE TABLE app.document_versions(
 tenant_id uuid NOT NULL, document_id uuid NOT NULL, version int NOT NULL CHECK(version BETWEEN 1 AND 128),
 description text NOT NULL CHECK(octet_length(description) BETWEEN 1 AND 240 AND btrim(description)<>''),
 body text NOT NULL CHECK(octet_length(body) BETWEEN 1 AND 3072 AND btrim(body)<>''),
 source text NOT NULL CHECK(source IN ('builtin','owner')),
 license text NOT NULL CHECK(license IN ('MIT','Apache-2.0','CC0-1.0','private')),
 required_capabilities text[] NOT NULL DEFAULT '{}' CHECK(cardinality(required_capabilities)=0),
 resources jsonb NOT NULL DEFAULT '{}' CHECK(jsonb_typeof(resources)='object' AND octet_length(resources::text)<=4096
   AND (source='builtin' OR resources='{}')),
 content_hash text NOT NULL,
 PRIMARY KEY(document_id,version),
 FOREIGN KEY(tenant_id,document_id) REFERENCES app.documents(tenant_id,id)
);
ALTER TABLE app.documents ADD FOREIGN KEY(id,current_version) REFERENCES app.document_versions(document_id,version)
 DEFERRABLE INITIALLY DEFERRED;
ALTER TABLE app.documents ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.documents FORCE ROW LEVEL SECURITY;
ALTER TABLE app.document_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.document_versions FORCE ROW LEVEL SECURITY;
CREATE POLICY document_owner ON app.documents TO hisuda_owner USING(true);
CREATE POLICY version_owner ON app.document_versions TO hisuda_owner USING(true);
CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON app.document_versions FOR EACH ROW EXECUTE FUNCTION app.immutable_fact();

CREATE FUNCTION app.seal_skill() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE d app.documents;
BEGIN
 SELECT * INTO STRICT d FROM app.documents WHERE id=NEW.document_id AND tenant_id=NEW.tenant_id;
 IF (NEW.source='builtin')<>(d.scope_type='platform') OR d.state='deleted' THEN RAISE check_violation; END IF;
 NEW.content_hash:=encode(sha256(convert_to(jsonb_build_array(d.title,NEW.description,NEW.body,NEW.resources,
  NEW.license,NEW.source,NEW.required_capabilities)::text,'UTF8')),'hex');
 RETURN NEW;
END $$;
CREATE TRIGGER seal BEFORE INSERT ON app.document_versions FOR EACH ROW EXECUTE FUNCTION app.seal_skill();

-- 固定在受审迁移内的只读包，平台主体没有登录凭据。
DO $$
DECLARE u uuid; t uuid; doc uuid;
BEGIN
 INSERT INTO app.users(realm,display_name,locale,timezone,state) VALUES('staff','Built-in skills','en','UTC','active') RETURNING id INTO u;
 INSERT INTO app.tenants(kind,owner_user_id,name,state) VALUES('platform',u,'Built-in skills','active') RETURNING id INTO t;
 INSERT INTO app.documents(tenant_id,scope_type,scope_id,title,state,approved)
 VALUES(t,'platform',t,'review-notes','active','{1}') RETURNING id INTO doc;
 INSERT INTO app.document_versions(tenant_id,document_id,version,description,source,license,body,resources)
 VALUES(t,doc,1,'Check a short note against the supplied text.','builtin','CC0-1.0',
 E'# Review notes\nKeep original figures and whitespace. Use references/checklist.txt for a detailed check. Report discrepancies without inventing corrections.',
 '{"references/checklist.txt":"Verify units and decimal places. Compare names, dates and line breaks. Flag missing evidence."}');
END $$;

-- 所有作用域共用读取判断，先排除禁用项。平台包只能读，项目尚无真实授权域。
CREATE FUNCTION app.skill_visible(d app.documents,g app.grants) RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT d.kind='skill' AND d.state<>'deleted' AND NOT coalesce(g.constraints->'skill_denied' ? d.title,false)
 AND CASE d.scope_type WHEN 'platform' THEN d.tenant_id=d.scope_id AND d.state='active'
   AND EXISTS(SELECT FROM app.tenants WHERE id=d.tenant_id AND kind='platform' AND state='active')
 WHEN 'bot' THEN d.tenant_id=g.tenant_id AND d.scope_id::text=g.constraints->>'bot'
 WHEN 'user' THEN d.tenant_id=g.tenant_id AND d.scope_id=g.principal_id ELSE false END
$$;
CREATE FUNCTION app.skill_header(d app.documents,v app.document_versions) RETURNS jsonb LANGUAGE sql STABLE
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT jsonb_build_object('id',d.id,'scope',d.scope_type,'name',d.title,'description',v.description,
 'number',v.version,'revision',d.revision,'state',d.state,'hash',v.content_hash,'source',v.source,'license',v.license,
 'required_capabilities',v.required_capabilities,'pin',d.id||'@'||v.version||'@'||d.data_epoch)
$$;
CREATE FUNCTION app.skill_grant(token bytea,act text) RETURNS app.grants LANGUAGE plpgsql
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,act,NULL);
BEGIN
 IF NOT EXISTS(SELECT FROM app.bots b WHERE b.tenant_id=g.tenant_id AND b.id=(g.constraints->>'bot')::uuid
    AND b.owner_user_id=g.principal_id AND b.state='active' FOR SHARE) THEN RAISE insufficient_privilege; END IF;
 RETURN g;
END $$;

-- 以序列化字节保守估计 token，受后台额度和本轮工作窗口共同限制。按名称检索溢出的目录。
CREATE FUNCTION app.discover_skills(token bytea,q text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(token,'skills.read'); items jsonb:='[]'; rowdata jsonb; more boolean:=false;
 budget int:=least(4096,coalesce((g.constraints->>'skill_tokens')::int,2048),
    coalesce((g.constraints->>'work_tokens')::int,8192)/4);
BEGIN
 IF q IS NULL OR octet_length(q)>64 THEN RAISE check_violation; END IF;
 FOR rowdata IN
  WITH matches AS (
   SELECT d.id,d.title,d.current_version,CASE d.scope_type WHEN 'bot' THEN 1 WHEN 'user' THEN 2 ELSE 3 END AS priority
   FROM app.documents d WHERE d.state='active' AND (q='' OR d.title=q) AND app.skill_visible(d,g)
  ), ranked AS (
   SELECT *,min(priority) OVER(PARTITION BY title) AS best,count(*) OVER(PARTITION BY title,priority) AS peers FROM matches
  )
  SELECT app.skill_header(d,v)||jsonb_build_object('ambiguous',r.peers>1)
  FROM ranked r JOIN app.documents d ON d.id=r.id JOIN app.document_versions v ON v.document_id=r.id AND v.version=r.current_version
  WHERE r.priority=r.best ORDER BY r.title,r.id LIMIT 17
 LOOP
  IF jsonb_array_length(items)>=16 OR octet_length((items||rowdata)::text)>budget THEN more:=true; EXIT; END IF;
  items:=items||rowdata;
 END LOOP;
 RETURN jsonb_build_object('items',items,'more',more);
END $$;

CREATE FUNCTION app.read_skill(token bytea,doc uuid,num int,rev bigint,op text,path text) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(token,'skills.read'); d app.documents; v app.document_versions;
BEGIN
 SELECT * INTO STRICT d FROM app.documents x WHERE x.id=doc AND app.skill_visible(x,g) FOR SHARE;
 IF d.revision IS DISTINCT FROM rev THEN RAISE SQLSTATE 'HS001'; END IF;
 IF op='export' THEN
  IF d.scope_type='platform' OR NOT 'skills.manage'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
 ELSIF d.state<>'active' OR NOT num=ANY(d.approved) THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT v FROM app.document_versions WHERE document_id=d.id AND version=num;
 IF op='read_skill_resource' THEN
  IF v.source<>'builtin' OR NOT v.resources ? path THEN RAISE no_data_found; END IF;
  RETURN app.skill_header(d,v)||jsonb_build_object('resource',v.resources->>path);
 ELSIF op IN ('load_skill','export') THEN
  RETURN app.skill_header(d,v)||jsonb_build_object('body',v.body);
 END IF;
 RAISE check_violation;
END $$;

-- 与其他产品写共用幂等回执，不保存正文副本。
ALTER TABLE app.request_receipts
 DROP CONSTRAINT request_receipts_check,
 ADD CHECK(response IS NOT NULL AND (
 (device_id IS NOT NULL AND device_session IS NOT NULL AND device_grant_revision IS NOT NULL
  AND operation IN ('device.register','device.ticket','device.redeem','device.handback','device.revoke')
  AND (ticket_hash IS NOT NULL)=(operation IN ('device.ticket','device.redeem'))
  AND file_version_id IS NULL AND http_status=200 AND message_id IS NULL AND result_ref IS NULL)
 OR (device_id IS NULL AND device_session IS NULL AND device_grant_revision IS NULL AND ticket_hash IS NULL AND (
 (operation IN ('files.begin','files.complete','files.cancel','files.delete','files.share','files.revoke')
  AND file_version_id IS NOT NULL AND http_status=200 AND message_id IS NULL AND result_ref IS NULL)
 OR (file_version_id IS NULL AND (
 (operation='composer.predict' AND http_status IN (200,202) AND message_id IS NULL AND result_ref IS NULL) OR
 (operation IN ('chat.preferences','group.create','group.react','skill.change') AND http_status=200 AND message_id IS NULL AND result_ref IS NULL) OR
 (result_ref IS NOT NULL AND (
 (message_id IS NULL AND ((operation='bot.create' AND http_status=201) OR
 (operation IN ('bot.lifecycle','bot.avatar','bot.rename','bot.rename_queued','bot.probe_cancel') AND http_status=200)
 OR (operation='bot.probe' AND http_status=202))) OR
 (operation='message.send' AND http_status=202 AND message_id IS NOT NULL)))))))));


CREATE FUNCTION app.change_skill(token bytea,k text,doc uuid,op text,p jsonb) RETURNS jsonb LANGUAGE plpgsql
 SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(token,'skills.manage'); scope text:=p->>'scope'; d app.documents;
 v app.document_versions; prior app.request_receipts; result jsonb; n int:=(p->>'number')::int;
 h bytea:=sha256(convert_to(jsonb_build_array(g.constraints->'bot',doc,op,p)::text,'UTF8'));
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended(g.principal_id::text,73));
 SELECT * INTO prior FROM app.request_receipts WHERE tenant_id=g.tenant_id AND actor_id=g.principal_id
   AND operation='skill.change' AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash IS DISTINCT FROM h THEN RAISE SQLSTATE 'HS001'; END IF;
  IF NOT EXISTS(SELECT FROM app.documents x WHERE x.id=(prior.response->>'id')::uuid AND
     (app.skill_visible(x,g) OR op='delete' AND x.state='deleted' AND x.tenant_id=g.tenant_id))
   THEN RAISE no_data_found; END IF;
  RETURN prior.response;
 END IF;
 IF op='create' AND doc IS NULL THEN
  IF scope IS NULL OR scope NOT IN ('bot','user') OR g.constraints->'skill_denied' ? (p->>'name')
    THEN RAISE insufficient_privilege; END IF;
  INSERT INTO app.documents(tenant_id,scope_type,scope_id,title)
   VALUES(g.tenant_id,scope,CASE scope WHEN 'bot' THEN (g.constraints->>'bot')::uuid ELSE g.principal_id END,p->>'name')
   RETURNING * INTO d;
  n:=1;
 ELSE
  SELECT * INTO STRICT d FROM app.documents x WHERE x.id=doc AND app.skill_visible(x,g) FOR UPDATE;
  IF d.scope_type='platform' THEN RAISE insufficient_privilege; END IF;
  IF d.revision IS DISTINCT FROM (p->>'expected_revision')::bigint THEN RAISE SQLSTATE 'HS001'; END IF;
  CASE op
   WHEN 'version' THEN SELECT max(version)+1 INTO n FROM app.document_versions WHERE document_id=doc;
   WHEN 'enable','rollback' THEN
    IF op='rollback' AND NOT n=ANY(d.approved) THEN RAISE insufficient_privilege; END IF;
    IF NOT n=ANY(d.approved) THEN d.approved:=array_append(d.approved,n); END IF;
    d.current_version:=n; d.state:='active';
   WHEN 'disable','delete' THEN
    IF n IS DISTINCT FROM d.current_version THEN RAISE SQLSTATE 'HS001'; END IF;
    d.state:=CASE op WHEN 'disable' THEN 'disabled' ELSE 'deleted' END;
    d.data_epoch:=d.data_epoch+1;
   ELSE RAISE check_violation;
  END CASE;
  UPDATE app.documents SET state=d.state,current_version=d.current_version,revision=d.revision+1,
   approved=d.approved,data_epoch=d.data_epoch WHERE id=doc RETURNING * INTO d;
 END IF;
 IF op IN ('create','version') THEN
  INSERT INTO app.document_versions(tenant_id,document_id,version,description,body,source,license)
   VALUES(g.tenant_id,d.id,n,p->>'description',p->>'body','owner',p->>'license') RETURNING * INTO v;
 ELSE
  SELECT * INTO STRICT v FROM app.document_versions WHERE document_id=doc AND version=n;
 END IF;
 result:=app.skill_header(d,v);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,expires_at,response)
  VALUES(g.tenant_id,'customer','user',g.principal_id,'skill.change',k,h,200,now()+interval '1 day',result);
 RETURN result;
END $$;

-- 工作授权只认原私聊、指定 Bot、已启用版本和唯一资源，绝不从自然语言推导。
CREATE FUNCTION app.skill_bound(g app.grants,a jsonb) RETURNS boolean LANGUAGE plpgsql
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE src jsonb:=g.constraints->'work_read';
BEGIN
 IF src->>'kind' IS DISTINCT FROM 'skill' THEN RETURN true; END IF;
 RETURN g.actions @> ARRAY['skills.read','information.read.skill','task.child']
  AND g.principal_id::text=a->>'owner' AND g.constraints->>'bot'=a->>'bot' AND NOT a ? 'personal_group'
  AND NOT g.constraints ?| ARRAY['work_parts','peer','reproduction']
  AND src-ARRAY['kind','target','resource']='{}'
  AND EXISTS(SELECT FROM app.documents d JOIN app.document_versions v ON v.document_id=d.id
    WHERE d.id::text=split_part(src->>'target','@',1) AND d.state='active' AND app.skill_visible(d,g)
     AND v.version=ANY(d.approved) AND src->>'target'=d.id||'@'||v.version||'@'||d.data_epoch
     AND (NOT src ? 'resource' OR v.source='builtin' AND v.resources ? (src->>'resource')) FOR SHARE OF d);
END $$;

-- 复用原工作资格判断，来源撤销后领取、在途与交付共同失效。
CREATE OR REPLACE FUNCTION app.work_allowed(root uuid) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.root_scopes g JOIN app.grants p ON p.tenant_id=g.tenant_id
 AND p.id=(g.authority_snapshot->>'grant')::uuid WHERE g.id=root AND p.revision=(g.authority_snapshot->>'revision')::bigint
 AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp() AND 'task.work'=ANY(p.actions)
 AND (NOT g.authority_snapshot ? 'personal_group' OR (g.authority_snapshot->>'bot'=p.constraints->>'bot' AND 'task.action'=ANY(p.actions)
  AND NOT EXISTS(SELECT FROM run.tasks other WHERE other.tenant_id=g.tenant_id AND other.owner_bot_id=(g.authority_snapshot->>'bot')::uuid
    AND other.goal->>'source'=g.authority_snapshot->>'source' AND other.root_id<>g.id)))
 AND NOT EXISTS(SELECT FROM app.occurrences o JOIN app.automations a ON a.id=o.automation_id
  WHERE o.root_id=g.id AND (a.state<>'active' OR a.definition_version<>o.definition_version OR a.expires_at<=clock_timestamp()
   OR a.grant_id<>p.id OR a.grant_revision<>p.revision OR a.bot_id::text<>g.authority_snapshot->>'bot'
   OR p.constraints->>'proactive' IS DISTINCT FROM 'auto' OR NOT 'automation.run'=ANY(p.actions)))
 AND (g.authority_snapshot ? 'personal_group' OR p.constraints->>'bot'=g.authority_snapshot->>'bot')
 AND (p.constraints->>'work_hash'=g.authority_snapshot->>'source_hash' OR app.chat_text_allowed(root))
 AND app.delegation_current(root) AND app.skill_bound(p,g.authority_snapshot))
$$;



-- 保留原 queue_work 的派发者与固定分项规则，来源白名单新增只读技能。
CREATE OR REPLACE FUNCTION app.queue_work(a run.runs,brief text,g app.grants) RETURNS run.tasks LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; delivery text:=coalesce(g.constraints->>'work_delivery','original'); share_id uuid; branch uuid; data jsonb; total int; cid uuid; sid uuid; k text;
BEGIN
 IF NOT 'task.child'=ANY(g.actions) AND NOT EXISTS(SELECT FROM jsonb_each(g.constraints->'proofs') p WHERE p.value->>'kind'='tool')
  THEN RAISE insufficient_privilege; END IF;
 t:=run.create_work(a,true);
 data:=jsonb_build_object('schema_version',1,'generation',0);
 IF 'task.child'=ANY(g.actions) THEN
  IF NOT 'files.task'=ANY(g.actions) OR coalesce((g.constraints->>'handoff_read_tokens')::int,0)<1024
     OR (SELECT draining FROM run.worker_gate) OR NOT EXISTS(SELECT FROM run.dispatch_scopes
        WHERE tenant_id=a.tenant_id AND consumer='runtime' AND admission_limit>=2)
     OR NOT EXISTS(SELECT FROM jsonb_each(g.constraints->'proofs') x WHERE x.value->>'kind'='delivery')
  THEN RAISE insufficient_privilege; END IF;
  IF g.constraints ? 'work_read' AND (g.constraints ? 'work_parts'
    OR coalesce(g.constraints#>>'{work_read,kind}','') NOT IN ('screenshot','page','skill')
    OR NOT app.skill_bound(g,t.authority_ref)
    OR coalesce(g.constraints#>>'{work_read,target}','')=''
    OR NOT ('information.read.'||(g.constraints#>>'{work_read,kind}'))=ANY(g.actions)) THEN RAISE insufficient_privilege; END IF;
  IF delivery NOT IN ('original','plain','code','document','summary','both') OR
    delivery IN ('summary','both') AND g.constraints ? 'work_parts' THEN RAISE insufficient_privilege; END IF;
  IF delivery='both' THEN
   share_id:=app.current_share((t.authority_ref->>'room')::uuid,g.id);
   IF share_id IS NULL OR NOT EXISTS(SELECT FROM app.dm_inputs WHERE source_id=(t.goal->>'source')::uuid
    AND dm_inputs.share_id IS NOT DISTINCT FROM app.current_share((t.authority_ref->>'room')::uuid,g.id) AND bot_id=t.owner_bot_id) THEN RAISE insufficient_privilege; END IF;
  END IF;
  UPDATE run.root_scopes SET max_children=least(8,coalesce((g.constraints->>'root_starts')::int,8))
   WHERE id=t.root_id AND children_started=0 AND children_created=0;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  data:=data||'{"child":true}';
 END IF;
 UPDATE run.tasks SET state='ready',checkpoint=checkpoint||jsonb_build_object('description',brief)||CASE WHEN data ? 'child' THEN jsonb_strip_nulls(jsonb_build_object('worker',true,'delivery',delivery,'original_share',share_id,'work_read',g.constraints->'work_read')) ELSE '{}' END,
  wait_spec=jsonb_build_object('type','attention','reason','queued','help_key',id||'/0','deadline',deadline)
 WHERE id=t.id RETURNING * INTO STRICT t;
 -- 只接受本次获准的分项计划。一次 start，先持久化独立会话和分配，不取得工作写权。
 IF data ? 'child' AND g.constraints ? 'work_parts' THEN
  IF NOT 'task.parts'=ANY(g.actions) OR t.authority_ref ? 'personal_group'
     OR g.constraints#>>'{work_parts,goal}' IS DISTINCT FROM brief
     OR coalesce(g.constraints#>>'{work_parts,count}','') !~ '^[2-8]$'
     OR g.constraints->>'work_hash' IS DISTINCT FROM t.goal->>'digest' THEN RAISE insufficient_privilege; END IF;
  total:=(g.constraints#>>'{work_parts,count}')::int;
  UPDATE run.root_scopes SET children_created=total WHERE id=t.root_id AND max_children>=total
    AND children_started=0 AND children_created=0 AND max_steps-steps_used>=total;
  IF NOT FOUND OR (SELECT count(*) FROM run.events WHERE tenant_id=t.tenant_id AND consumer='runtime'
      AND state IN ('ready','claimed','parked'))+total>128 THEN RAISE insufficient_privilege; END IF;
  UPDATE run.tasks SET checkpoint=checkpoint||jsonb_build_object('parts',total,
   'nested',g.constraints->'work_parts' @> '{"nested":true}',
   'replace_empty',g.constraints->'work_parts' @> '{"replace_empty":true}') WHERE id=t.id RETURNING * INTO t;
  FOR i IN 1..total LOOP
   cid:=uuidv7(); k:=t.id||'/0/'||i;
   INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,kind,config_version,scope_ref)
    SELECT tenant_id,tenant_id,bot_id,'child',config_version,jsonb_build_object('schema_version',1,
      'purpose','work','root',t.root_id,'task',cid) FROM run.sessions WHERE id=t.session_id RETURNING id INTO STRICT sid;
   INSERT INTO run.tasks(id,tenant_id,root_id,parent_id,owner_bot_tenant_id,owner_bot_id,session_id,kind,goal,constraints,
    authority_ref,state,checkpoint,request_hash,deadline,wait_spec,spawn_key)
   VALUES(cid,t.tenant_id,t.root_id,coalesce(branch,t.id),t.tenant_id,t.owner_bot_id,sid,'child',t.goal,t.constraints,t.authority_ref,
    'ready',t.checkpoint||jsonb_build_object('part',i),t.request_hash,t.deadline,
    jsonb_build_object('type','attention','reason','queued','help_key',k,'deadline',t.deadline),k);
   IF i=1 AND t.checkpoint @> '{"nested":true}' THEN branch:=cid; END IF;
   data:=data||jsonb_build_object('assignment',cid,'part',i);
   INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
    payload,payload_hash,priority,deadline,foreground)
   VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',k,
    data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),5,t.deadline,false);
  END LOOP;
  PERFORM pg_notify('hisuda_ready','');
  RETURN t;
 END IF;
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
  payload,payload_hash,priority,deadline,foreground)
 VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',t.id||'/0',
  data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),5,t.deadline,false);
 PERFORM pg_notify('hisuda_ready','');
 RETURN t;
END $$;

-- 只有当前工作租约能打开来源。内部只读包在同一事务按原 Effect 入账，
-- 不把可伪造的回执、资源地址或正文写入请求参数。
ALTER FUNCTION app.child_source(run.runs,uuid,uuid,jsonb) RENAME TO child_source_base;
REVOKE EXECUTE ON FUNCTION app.child_source_base(run.runs,uuid,uuid,jsonb) FROM hisuda_execution;
CREATE FUNCTION app.child_source(a run.runs,worker uuid,eid uuid,proof jsonb) RETURNS text
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE src jsonb; cmd jsonb; d app.documents; v app.document_versions; data jsonb; evidence text;
BEGIN
 SELECT p.checkpoint->'work_read' INTO src FROM run.tasks c JOIN run.tasks p ON p.id=c.parent_id WHERE c.id=a.task_id;
 IF src->>'kind' IS DISTINCT FROM 'skill' THEN RETURN app.child_source_base(a,worker,eid,proof); END IF;
 IF eid IS NOT NULL OR proof IS NOT NULL THEN RAISE insufficient_privilege; END IF;
 cmd:=app.child_source_base(a,worker,NULL,NULL)::jsonb;
 SELECT * INTO STRICT d FROM app.documents WHERE id=split_part(src->>'target','@',1)::uuid AND state='active' FOR SHARE;
 SELECT * INTO STRICT v FROM app.document_versions WHERE document_id=d.id AND version=split_part(src->>'target','@',2)::int
   AND version=ANY(d.approved) AND src->>'target'=d.id||'@'||version||'@'||d.data_epoch;
 data:=app.skill_header(d,v)||jsonb_build_object('body',v.body);
 IF src ? 'resource' THEN
  IF v.source<>'builtin' OR NOT v.resources ? (src->>'resource') THEN RAISE insufficient_privilege; END IF;
  data:=data||jsonb_build_object('path',src->>'resource','resource',v.resources->>(src->>'resource'));
 END IF;
 proof:=jsonb_build_object('effect',cmd->>'ID','url',src->>'target','accessed',clock_timestamp(),
   'sha256',v.content_hash,'license',v.license,'result',data);
 evidence:=app.child_source_base(a,worker,(cmd->>'ID')::uuid,proof);
 RETURN (cmd||jsonb_build_object('Evidence',evidence))::text;
END $$;

REVOKE EXECUTE ON FUNCTION app.seal_skill(),app.skill_visible(app.documents,app.grants),
 app.skill_header(app.documents,app.document_versions),app.skill_grant(bytea,text),app.skill_bound(app.grants,jsonb),
 app.discover_skills(bytea,text),app.read_skill(bytea,uuid,int,bigint,text,text),
 app.change_skill(bytea,text,uuid,text,jsonb),app.child_source(run.runs,uuid,uuid,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.discover_skills(bytea,text),app.read_skill(bytea,uuid,int,bigint,text,text),
 app.change_skill(bytea,text,uuid,text,jsonb) TO hisuda_api;
GRANT EXECUTE ON FUNCTION app.child_source(run.runs,uuid,uuid,jsonb) TO hisuda_execution;
-- +goose StatementEnd
