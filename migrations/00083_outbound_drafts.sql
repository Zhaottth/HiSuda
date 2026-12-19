-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,83)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 只追加草稿版本，审批只消费当前内容的一次性摘要。正式附件必须在原账号内。
CREATE TABLE app.outbound_drafts(
 id uuid NOT NULL,version bigint NOT NULL CHECK(version>0),slot uuid NOT NULL REFERENCES app.connections,
 credential_revision bigint NOT NULL,grant_id uuid NOT NULL REFERENCES app.grants,grant_revision bigint NOT NULL,
 bot_id uuid NOT NULL REFERENCES app.bots, tool text NOT NULL CHECK(tool IN ('mail_send','calendar_invite','im_post','issue_submit')),
 schema_digest text NOT NULL,receipt_schema text NOT NULL,args jsonb NOT NULL,digest text NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 request_key text NOT NULL,approved_at timestamptz,permit uuid UNIQUE REFERENCES app.remote_permits,
 PRIMARY KEY(id,version),UNIQUE(grant_id,request_key));
ALTER TABLE app.outbound_drafts ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.outbound_drafts FORCE ROW LEVEL SECURITY;
CREATE POLICY owner_only ON app.outbound_drafts TO hisuda_owner USING(true);

CREATE FUNCTION app.attachment_valid(g app.grants,params jsonb) RETURNS boolean LANGUAGE sql SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT (params->>'file'='' AND params->>'sha'='') OR (g.actions @> ARRAY['files.read','files.share'] AND EXISTS(
 SELECT FROM app.files f JOIN app.file_versions v ON f.id=v.file_id AND f.tenant_id=v.tenant_id
 WHERE f.tenant_id=g.tenant_id AND f.owner_user_id=g.principal_id AND f.state='active' AND f.classification='formal'
 AND v.id::text=params->>'file' AND v.sha256=params->>'sha' AND f.current_version=v.version AND v.bytes BETWEEN 1 AND 4096
 AND v.state='committed' AND v.scan_state='clean' AND v.object_key=v.id FOR SHARE OF f,v))
$$;
CREATE FUNCTION app.draft_card(d app.outbound_drafts) RETURNS jsonb LANGUAGE sql SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT d.args||jsonb_build_object('draft',d.id,'version',d.version,'slot',d.slot,'tool',d.tool,'bot',d.bot_id,
  'hash',d.digest,'revision',d.credential_revision,'permit',d.permit,'approved',d.approved_at IS NOT NULL)
$$;

CREATE FUNCTION app.outbound(tok bytea,op text,p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(tok,'apps.manage');c app.connections;d app.outbound_drafts;
 f run.effects;data jsonb;draft_id uuid;ver bigint:=1;params jsonb;res jsonb;
BEGIN
 IF p->>'draft'<>'' THEN
  SELECT * INTO STRICT d FROM app.outbound_drafts WHERE id=(p->>'draft')::uuid AND grant_id=g.id ORDER BY version DESC LIMIT 1 FOR UPDATE;
  IF op='review' THEN RETURN app.draft_card(d); END IF;
  IF d.version IS DISTINCT FROM (p->>'version')::bigint OR d.slot::text IS DISTINCT FROM p->>'slot'
    OR d.tool IS DISTINCT FROM p->>'tool' OR d.bot_id::text IS DISTINCT FROM p->>'bot' THEN RAISE insufficient_privilege; END IF;
  IF op='status' THEN
   SELECT z.* INTO STRICT f FROM app.remote_permits x JOIN run.effects z ON z.id=x.effect_id WHERE x.id=d.permit
    AND z.action='app.write' AND z.tenant_id=g.tenant_id;
   RETURN jsonb_build_object('effect',f.id,'operation',f.operation_key,'status',f.state,'receipt',f.receipt,
    'hash',d.digest,'schema',d.receipt_schema,'revision',d.credential_revision,'recipient',d.args->>'recipient');
  END IF;
  IF d.approved_at IS NOT NULL OR d.digest IS DISTINCT FROM p->>'digest' OR d.grant_revision<>g.revision THEN RAISE insufficient_privilege; END IF;
  draft_id:=d.id;ver:=d.version+1;
 ELSE
  IF op<>'draft' THEN RAISE insufficient_privilege; END IF;
  draft_id:=uuidv7();
 END IF;
 SELECT * INTO STRICT c FROM app.connections WHERE id=(p->>'slot')::uuid AND state='active' AND NOT rotating
  AND credential_id IS NOT NULL AND credential_revision=(p->>'revision')::bigint AND tenant_id=g.tenant_id
  AND owner_user_id=g.principal_id AND scopes @> ARRAY[p->>'tool','receipt'] FOR UPDATE;
 IF p->>'bot' IS DISTINCT FROM g.constraints->>'bot' OR NOT g.actions @> ARRAY['apps.'||(p->>'tool'),'apps.receipt','apps.approve']
  OR g.constraints ?| ARRAY['reproduction','peer','proactive','work_parts'] THEN RAISE insufficient_privilege; END IF;
 IF op='draft' THEN
  params:=p->'args';
  IF app.attachment_valid(g,params) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  data:=jsonb_build_array(c.id,c.credential_revision,draft_id,ver,g.id,g.revision,p->>'bot',p->>'tool',p->>'hash',p->>'receipt',params);
  INSERT INTO app.outbound_drafts(id,version,slot,credential_revision,grant_id,grant_revision,bot_id,tool,schema_digest,receipt_schema,args,digest,request_key)
  VALUES(draft_id,ver,c.id,c.credential_revision,g.id,g.revision,(p->>'bot')::uuid,p->>'tool',p->>'hash',p->>'receipt',
   params,encode(sha256(convert_to(data::text,'UTF8')),'hex'),p->>'key') RETURNING * INTO d;
 ELSIF op='approve' THEN
  IF d.id IS NULL OR d.credential_revision<>c.credential_revision OR d.schema_digest IS DISTINCT FROM p->>'hash'
   OR d.receipt_schema IS DISTINCT FROM p->>'receipt' OR d.created_at<clock_timestamp()-interval '10 minutes'
   OR app.attachment_valid(g,d.args) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  res:=app.remote_access(tok,'bind',p||jsonb_build_object('args',d.args||jsonb_build_object('digest',d.digest)));
  UPDATE app.outbound_drafts SET approved_at=clock_timestamp(),permit=(res->>'permit')::uuid WHERE id=d.id AND version=d.version AND approved_at IS NULL
    AND NOT EXISTS(SELECT FROM app.outbound_drafts newer WHERE newer.id=d.id AND newer.version>d.version) RETURNING * INTO STRICT d;
 ELSE RAISE insufficient_privilege; END IF;
 RETURN app.draft_card(d);
END $$;

-- 只认可信账号的原操作键和原载荷回执。撤销、停机或晚到不抹去已发生的写入。
CREATE FUNCTION app.outbound_record(tok bytea,eid uuid,proof jsonb) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(tok,'apps.manage');
BEGIN
 UPDATE run.effects f SET state='succeeded',receipt=proof,dispatch_owner=NULL,dispatch_until=NULL,revision=f.revision+1,
  updated_at=clock_timestamp(),next_check_at=NULL FROM app.outbound_drafts d JOIN app.remote_permits x ON x.id=d.permit
  WHERE x.effect_id=eid AND d.grant_id=g.id AND f.id=eid AND f.action='app.write' AND f.tenant_id=g.tenant_id
  AND f.state='unknown' AND proof->>'operation'=f.operation_key AND proof->>'digest'=d.digest
  AND proof->>'recipient'=d.args->>'recipient' AND proof->>'tool'=d.tool AND proof->>'status'='confirmed';
 RETURN FOUND;
END $$;
REVOKE EXECUTE ON FUNCTION app.draft_card(app.outbound_drafts),app.attachment_valid(app.grants,jsonb),
 app.outbound(bytea,text,jsonb),app.outbound_record(bytea,uuid,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.outbound(bytea,text,jsonb),app.outbound_record(bytea,uuid,jsonb) TO hisuda_api;

-- 只在当前指纹匹配的原函数内增加写动作。保留既有领取、预算、回执、Stop 和恢复逻辑。
DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.child_source_base(run.runs,uuid,uuid,jsonb)'::regprocedure);
 IF strpos(src,$q$'child.read',src->>'kind'$q$)=0 THEN RAISE check_violation; END IF;
 src:=replace(src,$q$'read/'||a.task_id$q$,$q$CASE WHEN src->>'tool' IN ('mail_send','calendar_invite','im_post','issue_submit')
  THEN 'app/'||(src->>'target') ELSE 'read/'||a.task_id END$q$);
 src:=replace(src,$q$'child.read',src->>'kind'$q$,$q$CASE WHEN src->>'tool' IN ('mail_send','calendar_invite','im_post','issue_submit')
  THEN 'app.write' ELSE 'child.read' END,src->>'kind'$q$);
 src:=replace(src,$q$'Kind',f.tool_name$q$,$q$'Kind',CASE WHEN f.action='app.write' THEN 'mcp_write' ELSE f.tool_name END$q$);
 EXECUTE replace(src,$q$action='child.read'$q$,$q$action IN ('child.read','app.write')$q$);
 src:=pg_get_functiondef('app.reserve_model(run.effects)'::regprocedure);
 EXECUTE replace(src,$q$z.action='child.read'$q$,$q$z.action IN ('child.read','app.write')$q$);
 src:=pg_get_functiondef('app.remote_open(uuid,boolean)'::regprocedure);
 src:=replace(src,$q$action='child.read'$q$,$q$action IN ('child.read','app.write')$q$);
 EXECUTE replace(src,$q$IF claim THEN UPDATE$q$,$q$IF f.action='app.write' AND NOT EXISTS(
  SELECT FROM app.outbound_drafts d JOIN app.grants g ON g.id=d.grant_id WHERE d.permit=x.id AND d.slot=c.id
   AND d.bot_id=x.bot_id AND d.tool=x.tool AND d.credential_revision=x.revision AND d.approved_at IS NOT NULL
   AND d.digest=x.args->>'digest' AND d.args=x.args-'digest' AND d.schema_digest=x.schema_digest
   AND g.actions @> ARRAY['apps.approve','apps.receipt'] AND app.attachment_valid(g,d.args) FOR SHARE OF d,g)
  THEN RAISE insufficient_privilege; END IF;
 IF claim THEN UPDATE$q$);
END $patch$;
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
DO $patch$
DECLARE fn regprocedure;src text;
BEGIN
 FOREACH fn IN ARRAY ARRAY['run.unconfirmed_task()'::regprocedure,'run.finish_task()'::regprocedure] LOOP
  src:=pg_get_functiondef(fn);
  IF strpos(src,$q$action='child.read'$q$)=0 THEN RAISE check_violation; END IF;
  EXECUTE replace(src,$q$action='child.read'$q$,$q$action IN ('child.read','app.write')$q$);
 END LOOP;
END $patch$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- +goose StatementEnd
