-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,78)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 个人连接与单次能力。只由受信服务写入，保留原账号和使用证据。
CREATE TABLE app.connections(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,owner_user_id uuid NOT NULL,
 provider text NOT NULL,external_account_id text NOT NULL,endpoint_origin text NOT NULL,
 protocol text NOT NULL, scopes text[] NOT NULL,credential_revision bigint NOT NULL DEFAULT 1,
 state text NOT NULL DEFAULT 'active' CHECK(state IN ('active','revoked')),
 UNIQUE(tenant_id,owner_user_id,provider,external_account_id,endpoint_origin),
 FOREIGN KEY(tenant_id,owner_user_id) REFERENCES app.tenant_members(tenant_id,user_id));
CREATE TABLE app.remote_permits(
 id uuid PRIMARY KEY DEFAULT uuidv7(),connection_id uuid NOT NULL REFERENCES app.connections,
 grant_id uuid NOT NULL REFERENCES app.grants,bot_id uuid NOT NULL REFERENCES app.bots,
 revision bigint NOT NULL,tool text NOT NULL,schema_digest text NOT NULL CHECK(schema_digest ~ '^[a-f0-9]{64}$'),
 args jsonb NOT NULL,source_hash text NOT NULL,expires_at timestamptz NOT NULL,
 request_key text NOT NULL, effect_id uuid UNIQUE REFERENCES run.effects, UNIQUE(grant_id,request_key));
ALTER TABLE app.connections ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.connections FORCE ROW LEVEL SECURITY;
CREATE POLICY owner_only ON app.connections TO hisuda_owner USING(true);
ALTER TABLE app.remote_permits ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.remote_permits FORCE ROW LEVEL SECURITY;
CREATE POLICY owner_only ON app.remote_permits TO hisuda_owner USING(true);

CREATE FUNCTION app.remote_info(c app.connections) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('slot',c.id,'tenant',c.tenant_id,'provider',c.provider,'account',c.external_account_id,
 'protocol',c.protocol,'endpoint',c.endpoint_origin,'revision',c.credential_revision,'scopes',c.scopes,'state',c.state)
$$;
CREATE FUNCTION app.remote_access(tok bytea,op text,p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(tok,'apps.manage'); c app.connections; x app.remote_permits;
BEGIN
 IF op='list' THEN RETURN (SELECT jsonb_build_object('items',coalesce(jsonb_agg(app.remote_info(a)-'tenant'),'[]'))
  FROM app.connections a WHERE tenant_id=g.tenant_id AND owner_user_id=g.principal_id); END IF;
 IF op='connect' THEN
  INSERT INTO app.connections(tenant_id,owner_user_id,provider,external_account_id,endpoint_origin,protocol,scopes)
  VALUES(g.tenant_id,g.principal_id,p->>'provider','public',p->>'endpoint',p->>'protocol',ARRAY['lookup'])
  RETURNING * INTO c;
  RETURN app.remote_info(c);
 END IF;
 SELECT * INTO STRICT c FROM app.connections WHERE id=(p->>'slot')::uuid AND tenant_id=g.tenant_id
  AND owner_user_id=g.principal_id AND state='active' FOR UPDATE;
 IF op='get' THEN RETURN app.remote_info(c); END IF;
 IF op='revoke' THEN
  UPDATE app.connections SET state='revoked',credential_revision=credential_revision+1 WHERE id=c.id RETURNING * INTO c;
  RETURN app.remote_info(c);
 END IF;
 IF op<>'bind' OR (p->>'revision')::bigint IS DISTINCT FROM c.credential_revision
  OR NOT coalesce(p->>'tool'=ANY(c.scopes) AND ('apps.'||(p->>'tool'))=ANY(g.actions),false)
  OR NOT g.actions @> ARRAY['information.read.mcp','task.child']
  OR g.constraints ?| ARRAY['peer','reproduction','work_parts'] OR NOT g.constraints ? 'work_hash'
  OR p->>'bot' IS DISTINCT FROM g.constraints->>'bot' THEN RAISE insufficient_privilege; END IF;
 INSERT INTO app.remote_permits(connection_id,grant_id,bot_id,revision,tool,schema_digest,args,source_hash,expires_at,request_key)
 VALUES(c.id,g.id,(p->>'bot')::uuid,c.credential_revision,p->>'tool',p->>'hash',p->'args',g.constraints->>'work_hash',
  least(g.expires_at,clock_timestamp()+interval '5 minutes'),p->>'key') RETURNING * INTO x;
 UPDATE app.grants SET revision=revision+1,constraints=constraints||jsonb_build_object('work_read',
  jsonb_build_object('kind','mcp','target',x.id,'schema',x.schema_digest,'slot',c.id,'revision',x.revision,
  'tool',x.tool,'payload',encode(sha256(convert_to(x.args::text,'UTF8')),'hex'))) WHERE id=g.id AND revision=g.revision;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('permit',x.id);
END $$;

-- 领取、派发、交付重验同一账号和原话，匿名连接不继承应用权。
CREATE FUNCTION app.remote_bound(g app.grants,a jsonb) RETURNS boolean LANGUAGE sql
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT g.constraints#>>'{work_read,kind}' IS DISTINCT FROM 'mcp' OR
 (NOT a ? 'personal_group' AND NOT g.constraints ?| ARRAY['peer','reproduction','work_parts']
 AND g.principal_id::text=a->>'owner' AND g.constraints->>'bot'=a->>'bot'
 AND EXISTS(SELECT FROM app.remote_permits x JOIN app.connections c ON c.id=x.connection_id
 WHERE x.id::text=g.constraints#>>'{work_read,target}' AND c.tenant_id=g.tenant_id AND c.owner_user_id=g.principal_id
 AND x.bot_id::text=a->>'bot' AND x.grant_id=g.id AND x.source_hash=a->>'source_hash'
 AND c.state='active' AND x.revision=c.credential_revision AND x.expires_at>clock_timestamp()
 AND x.tool=ANY(c.scopes) AND ('apps.'||x.tool)=ANY(g.actions) AND 'information.read.mcp'=ANY(g.actions)
 AND x.schema_digest=g.constraints#>>'{work_read,schema}' AND c.id::text=g.constraints#>>'{work_read,slot}'
 AND encode(sha256(convert_to(x.args::text,'UTF8')),'hex')=g.constraints#>>'{work_read,payload}' FOR SHARE OF c))
$$;
CREATE FUNCTION app.remote_open(eid uuid,claim boolean) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; x app.remote_permits; c app.connections;
BEGIN
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND state='dispatching' AND executor='product' AND action='child.read'
  AND tool_name='mcp' AND dispatch_until>clock_timestamp() AND cancel_requested_at IS NULL
  AND app.work_allowed(root_id) AND NOT (SELECT draining FROM run.worker_gate) FOR UPDATE;
 SELECT * INTO STRICT x FROM app.remote_permits WHERE id=(f.args_ref#>>'{source,target}')::uuid
  AND (CASE WHEN claim THEN effect_id IS NULL ELSE effect_id=eid END) FOR UPDATE;
 SELECT * INTO STRICT c FROM app.connections WHERE id=x.connection_id AND state='active' AND tenant_id=f.tenant_id AND credential_revision=x.revision;
 IF claim THEN UPDATE app.remote_permits SET effect_id=eid WHERE id=x.id; END IF;
 RETURN app.remote_info(c)||jsonb_build_object('tool',x.tool,'hash',x.schema_digest,'args',x.args,'operation',f.operation_key);
END $$;
REVOKE EXECUTE ON FUNCTION app.remote_info(app.connections),app.remote_bound(app.grants,jsonb),app.remote_access(bytea,text,jsonb),app.remote_open(uuid,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.remote_access(bytea,text,jsonb),app.remote_open(uuid,boolean) TO hisuda_api;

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
 AND app.delegation_current(root) AND app.skill_bound(p,g.authority_snapshot) AND app.remote_bound(p,g.authority_snapshot))
$$;



-- 保留原 queue_work 的派发者与固定分项规则，增加已批准的远端来源。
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
    OR coalesce(g.constraints#>>'{work_read,kind}','') NOT IN ('screenshot','page','skill','mcp')
    OR NOT app.skill_bound(g,t.authority_ref) OR NOT app.remote_bound(g,t.authority_ref)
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

CREATE OR REPLACE FUNCTION app.reap_delegations() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test' OR NOT run.schema_ready() THEN RAISE insufficient_privilege; END IF;
 FOR t IN SELECT w.* FROM run.tasks w JOIN run.root_scopes r ON w.root_id=r.id
  WHERE w.kind='work' AND (w.checkpoint ? 'delegation' OR w.checkpoint#>>'{work_read,kind}' IN ('skill','mcp')) AND w.state IN ('ready','running','waiting') AND r.state='active'
   AND least(r.deadline,w.deadline)>clock_timestamp() AND NOT app.work_allowed(w.root_id) ORDER BY w.id LIMIT 8 LOOP
  t:=app.lock_task_control(t);
  IF t.state IN ('ready','running','waiting') AND NOT app.work_allowed(t.root_id) THEN PERFORM app.request_cancel(t); END IF;
 END LOOP;
END $$;



-- +goose StatementEnd
