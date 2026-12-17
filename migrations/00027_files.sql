-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
CREATE TABLE app.files(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,owner_user_id uuid NOT NULL,
 name text NOT NULL CHECK(octet_length(name) BETWEEN 1 AND 180 AND name !~ '[[:cntrl:]/]' AND strpos(name,chr(92))=0 AND name NOT IN ('.','..')),
 media_type text NOT NULL,classification text NOT NULL CHECK(classification IN ('formal','intermediate')),
 state text NOT NULL DEFAULT 'active' CHECK(state IN ('active','deleted')),
 current_version bigint,acl_epoch bigint NOT NULL DEFAULT 1 CHECK(acl_epoch>0),data_epoch bigint NOT NULL DEFAULT 1 CHECK(data_epoch>0),
 root_id uuid,task_id uuid,retention_until timestamptz,
 UNIQUE(tenant_id,id), FOREIGN KEY(tenant_id,owner_user_id) REFERENCES app.tenant_members(tenant_id,user_id),
 FOREIGN KEY(tenant_id,root_id,task_id) REFERENCES run.tasks(tenant_id,root_id,id),
 CHECK ((classification='formal' AND task_id IS NULL AND root_id IS NULL AND retention_until IS NULL)
 OR (classification='intermediate' AND task_id IS NOT NULL AND root_id IS NOT NULL AND retention_until IS NOT NULL))
);
CREATE TABLE app.file_versions(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,file_id uuid NOT NULL,version bigint NOT NULL CHECK(version>0),
 object_key uuid UNIQUE,sha256 text NOT NULL CHECK(sha256~'^[0-9a-f]{64}$'),bytes bigint NOT NULL CHECK(bytes BETWEEN 1 AND 67108864),
 media_type text NOT NULL CHECK(media_type IN ('text/plain','image/png','image/jpeg')),
 state text NOT NULL DEFAULT 'staging' CHECK(state IN ('staging','committed','quarantined','deleted')),
 scan_state text NOT NULL DEFAULT 'pending' CHECK(scan_state IN ('pending','clean','unsafe')),
 source_effect_id uuid,source_ref jsonb NOT NULL,upload_state jsonb,created_by uuid NOT NULL,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 UNIQUE(file_id,version), UNIQUE(tenant_id,file_id,version), UNIQUE(tenant_id,id),
 FOREIGN KEY(tenant_id,file_id) REFERENCES app.files(tenant_id,id),
 FOREIGN KEY(tenant_id,created_by) REFERENCES app.tenant_members(tenant_id,user_id),
 FOREIGN KEY(tenant_id,source_effect_id) REFERENCES run.effects(tenant_id,id),
 CHECK(state<>'committed' OR (object_key IS NOT NULL AND scan_state='clean' AND upload_state IS NULL)),
 CHECK((state='staging')=(upload_state IS NOT NULL))
);
ALTER TABLE app.files ADD FOREIGN KEY(tenant_id,id,current_version) REFERENCES app.file_versions(tenant_id,file_id,version);
ALTER TABLE app.files ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.files FORCE ROW LEVEL SECURITY;
CREATE POLICY file_owner ON app.files TO hisuda_owner USING(true);
ALTER TABLE app.file_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.file_versions FORCE ROW LEVEL SECURITY;
CREATE POLICY version_owner ON app.file_versions TO hisuda_owner USING(true);

CREATE FUNCTION app.guard_version() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF (to_jsonb(NEW)-ARRAY['state','scan_state','upload_state','object_key']) IS DISTINCT FROM
    (to_jsonb(OLD)-ARRAY['state','scan_state','upload_state','object_key'])
 OR OLD.state<>'staging' AND (NEW.state<>'deleted' OR NEW.object_key IS DISTINCT FROM OLD.object_key OR NEW.scan_state<>OLD.scan_state)
 THEN RAISE check_violation; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER immutable_version BEFORE UPDATE ON app.file_versions FOR EACH ROW EXECUTE FUNCTION app.guard_version();

ALTER TABLE app.request_receipts ADD COLUMN file_version_id uuid,
 ADD FOREIGN KEY(tenant_id,file_version_id) REFERENCES app.file_versions(tenant_id,id),
 DROP CONSTRAINT request_receipts_check,
 ADD CHECK(response IS NOT NULL AND (
 (operation IN ('files.begin','files.complete','files.cancel','files.delete','files.share','files.revoke')
  AND file_version_id IS NOT NULL AND http_status=200 AND message_id IS NULL AND result_ref IS NULL)
 OR (file_version_id IS NULL AND (
 (operation='composer.predict' AND http_status IN (200,202) AND message_id IS NULL AND result_ref IS NULL) OR
 (operation='chat.preferences' AND http_status=200 AND message_id IS NULL AND result_ref IS NULL) OR
 (result_ref IS NOT NULL AND (
 (message_id IS NULL AND ((operation='bot.create' AND http_status=201) OR
 (operation IN ('bot.avatar','bot.rename','bot.rename_queued','bot.probe_cancel') AND http_status=200)
 OR (operation='bot.probe' AND http_status=202))) OR
 (operation='message.send' AND http_status=202 AND message_id IS NOT NULL)))))));

CREATE FUNCTION app.check_file_task(g app.grants,tid uuid) RETURNS run.tasks LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks;
BEGIN
 IF tid IS NULL THEN RETURN NULL; END IF;
 SELECT x.* INTO STRICT t FROM run.tasks x JOIN run.root_scopes r ON r.id=x.root_id AND r.tenant_id=x.tenant_id
 WHERE x.id=tid AND x.tenant_id=g.tenant_id AND x.authority_ref->>'owner'=g.principal_id::text
 AND x.authority_ref->>'grant'=g.id::text AND x.authority_ref->>'revision'=g.revision::text
 AND 'files.task'=ANY(g.actions) AND x.cancel_epoch=0 AND x.pause_requested_at IS NULL
 AND x.state IN ('running','waiting','ready') AND r.state='active' AND x.deadline>clock_timestamp() FOR SHARE OF x,r;
 RETURN t;
END $$;

CREATE FUNCTION app.file_upload(token bytea,op text,k text,vid uuid,p jsonb) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'files.write',NULL); t run.tasks; f app.files; v app.file_versions;
 prior app.request_receipts; response_data jsonb; amount bigint; used bigint; off bigint; chunk jsonb;
 hash bytea:=sha256(convert_to(jsonb_build_array(vid,CASE WHEN op='complete' THEN NULL ELSE p END)::text,'UTF8')); promote boolean; permit jsonb;
BEGIN
 IF op NOT IN ('begin','inspect','chunk','complete','cancel') OR op IS NULL OR p IS NULL OR
 (op NOT IN ('inspect','chunk') AND (k IS NULL OR k !~ '^[A-Za-z0-9._-]{1,128}$')) THEN RAISE check_violation; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(g.tenant_id::text,1501));
 SELECT * INTO prior FROM app.request_receipts WHERE tenant_id=g.tenant_id AND actor_id=g.principal_id
 AND operation='files.'||op AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>hash THEN RAISE SQLSTATE 'HS001'; END IF;
  SELECT x.* INTO STRICT f FROM app.files x JOIN app.file_versions y ON y.file_id=x.id AND y.tenant_id=x.tenant_id
   WHERE y.id=prior.file_version_id AND x.tenant_id=g.tenant_id AND x.owner_user_id=g.principal_id AND x.state='active'
   AND (op='cancel' OR y.state<>'deleted');
  PERFORM app.check_file_task(g,f.task_id);
  RETURN prior.response;
 END IF;
 IF op='begin' THEN
  amount:=(p->>'bytes')::bigint;
  t:=app.check_file_task(g,(p->>'task_id')::uuid);
  SELECT coalesce(sum(bytes),0) INTO used FROM app.file_versions WHERE tenant_id=g.tenant_id
    AND (state='committed' OR state='staging' AND (upload_state->>'expires')::timestamptz>clock_timestamp());
  IF used+amount>coalesce((g.constraints->>'storage_bytes')::bigint,0) THEN RAISE SQLSTATE 'HS005'; END IF;
  IF p ? 'file_id' THEN
   SELECT * INTO STRICT f FROM app.files WHERE tenant_id=g.tenant_id AND owner_user_id=g.principal_id
    AND id=(p->>'file_id')::uuid AND state='active' AND task_id IS NOT DISTINCT FROM t.id FOR UPDATE;
   IF f.current_version IS DISTINCT FROM (p->>'base_version')::bigint OR f.current_version IS NULL
    OR f.media_type<>p->>'media_type' THEN RAISE SQLSTATE 'HS001'; END IF;
  ELSE
   IF p ? 'base_version' THEN RAISE check_violation; END IF;
   INSERT INTO app.files(tenant_id,owner_user_id,name,media_type,classification,task_id,root_id,retention_until)
   VALUES(g.tenant_id,g.principal_id,p->>'name',p->>'media_type',CASE WHEN t.id IS NULL THEN 'formal' ELSE 'intermediate' END,
    t.id,t.root_id,t.deadline) RETURNING * INTO f;
  END IF;
  permit:=jsonb_build_object('nonce',uuidv7(),'expires',least(clock_timestamp()+interval '15 minutes',g.expires_at,t.deadline),
    'received',0,'parts','{}'::jsonb,'grant',g.id,'revision',g.revision,'acl',f.acl_epoch,'data',f.data_epoch);
  INSERT INTO app.file_versions(tenant_id,file_id,version,sha256,bytes,media_type,source_ref,upload_state,created_by)
  VALUES(f.tenant_id,f.id,(SELECT coalesce(max(version),0)+1 FROM app.file_versions WHERE file_id=f.id),
   p->>'sha256',amount,f.media_type,jsonb_build_object('base',f.current_version,'task',t.id,'requirements',t.checkpoint->'constraint_revision'),permit,g.principal_id)
  RETURNING * INTO v;
  response_data:=jsonb_build_object('upload_id',v.id,'file_id',v.file_id,'version',v.version,'expires',permit->'expires','state',v.state);
 ELSE
  SELECT x.* INTO STRICT f FROM app.files x JOIN app.file_versions y ON y.file_id=x.id AND y.tenant_id=x.tenant_id
   WHERE y.id=vid AND x.tenant_id=g.tenant_id AND x.owner_user_id=g.principal_id AND x.state='active' FOR UPDATE OF x;
  SELECT * INTO STRICT v FROM app.file_versions WHERE file_id=f.id AND id=vid FOR UPDATE;
  t:=app.check_file_task(g,f.task_id);
  IF v.state='committed' AND op='inspect' THEN RETURN jsonb_build_object('state',v.state,'sha256',v.sha256,'bytes',v.bytes,'media_type',v.media_type); END IF;
  IF v.state<>'staging' THEN RAISE SQLSTATE 'HS001'; END IF;
  permit:=v.upload_state;
  IF op='cancel' THEN
   UPDATE app.file_versions SET state='deleted',upload_state=NULL WHERE id=vid;
   response_data:=jsonb_build_object('state','deleted','upload_id',vid);
  ELSE
   IF (permit->>'expires')::timestamptz<=clock_timestamp() OR NOT permit @> jsonb_build_object('grant',g.id,'revision',g.revision,'acl',f.acl_epoch,'data',f.data_epoch)
    OR v.source_ref->'requirements' IS DISTINCT FROM coalesce(t.checkpoint->'constraint_revision','null'::jsonb)
    THEN RAISE insufficient_privilege; END IF;
   IF op='inspect' THEN
    RETURN permit||jsonb_build_object('sha256',v.sha256,'bytes',v.bytes,'media_type',v.media_type,'state',v.state);
   ELSIF op='chunk' THEN
    off:=(p->>'offset')::bigint; amount:=(p->>'bytes')::bigint;
    chunk:=permit->'parts'->(off::text);
    IF chunk IS NOT NULL THEN
     IF chunk<>p THEN RAISE SQLSTATE 'HS001'; END IF;
    ELSE
     IF off IS DISTINCT FROM (permit->>'received')::bigint OR amount IS DISTINCT FROM least(1048576,v.bytes-off)
       OR amount<=0 OR p->>'sha256' IS NULL OR p->>'sha256' !~ '^[0-9a-f]{64}$' THEN RAISE SQLSTATE 'HS001'; END IF;
     permit:=jsonb_set(permit,ARRAY['parts',off::text],p)||jsonb_build_object('received',off+amount);
     UPDATE app.file_versions SET upload_state=permit WHERE id=vid;
    END IF;
    RETURN jsonb_build_object('received',permit->'received','state','staging');
   END IF;
   IF (permit->>'received')::bigint<>v.bytes OR p IS DISTINCT FROM jsonb_build_object('sha256',v.sha256,'bytes',v.bytes,'media_type',v.media_type) THEN RAISE check_violation; END IF;
   promote:=(v.source_ref->>'base')::bigint IS NOT DISTINCT FROM f.current_version;
   UPDATE app.file_versions SET state='committed',scan_state='clean',object_key=vid,upload_state=NULL WHERE id=vid;
   IF promote THEN UPDATE app.files SET current_version=v.version WHERE id=f.id; END IF;
   response_data:=jsonb_build_object('file_id',f.id,'version_id',v.id,'version',v.version,'state','committed',
    'promoted',promote,'sha256',v.sha256,'bytes',v.bytes,'classification',f.classification);
  END IF;
 END IF;
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,file_version_id,expires_at,response)
 VALUES(g.tenant_id,'customer','user',g.principal_id,'files.'||op,k,hash,200,v.id,clock_timestamp()+interval '1 day',response_data);
 RETURN response_data;
END $$;
GRANT EXECUTE ON FUNCTION app.file_upload(bytea,text,text,uuid,jsonb) TO hisuda_api;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
