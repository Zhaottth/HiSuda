-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
CREATE OR REPLACE FUNCTION app.file_list(token bytea) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'files.read',NULL); rows jsonb;
BEGIN
 SELECT coalesce(jsonb_agg(x),'[]') INTO rows FROM (
 SELECT f.id file_id,f.name,v.id version_id,v.version,v.bytes,v.media_type,v.sha256,
  v.version=f.current_version AS current_version,h.room_id
 FROM app.files f JOIN app.file_versions v ON v.file_id=f.id AND v.state='committed'
 LEFT JOIN app.file_shares h ON h.version_id=v.id AND h.revoked_at IS NULL AND h.grant_id=g.id AND h.grant_revision=g.revision
  AND app.current_share(h.room_id,g.id)=h.id
 WHERE f.owner_user_id=g.principal_id AND f.tenant_id=g.tenant_id AND f.classification='formal' AND f.state='active'
 ORDER BY v.created_at DESC LIMIT 100) x;
 RETURN jsonb_build_object('files',rows,'write','files.write'=ANY(g.actions),'share_room',
  CASE WHEN 'files.share'=ANY(g.actions) THEN (SELECT default_dm_id FROM app.bots WHERE tenant_id=g.tenant_id
   AND owner_user_id=g.principal_id AND state='active' AND id=(g.constraints->>'bot')::uuid) END);
END $$;

CREATE OR REPLACE FUNCTION app.file_access(token bytea,op text,k text,fid uuid,ver bigint,room uuid,shared uuid,proof bytea,purpose text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants; f app.files; v app.file_versions; h app.file_shares; rec app.request_receipts; previous bytea;
 result jsonb; permit jsonb; audience_version bigint;
BEGIN
 IF op IS NULL OR op NOT IN ('share','revoke','delete','ticket','read') THEN RAISE check_violation; END IF;
 g:=app.authorize(token,CASE WHEN op='delete' THEN 'files.write' WHEN op IN ('share','revoke') THEN 'files.share' ELSE 'files.read' END,NULL);
 IF op='share' THEN
  permit:=app.dm_scope(g.tenant_id,room,g.principal_id);
  IF permit->>'grant' IS DISTINCT FROM g.id::text OR NOT 'files.read'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
  audience_version:=(permit->>'audience')::bigint;
 END IF;
 IF shared IS NOT NULL THEN
  IF op NOT IN ('ticket','read') THEN RAISE check_violation; END IF;
  SELECT * INTO STRICT h FROM app.file_shares WHERE id=shared AND tenant_id=g.tenant_id AND grant_id=g.id;
  PERFORM app.dm_scope(g.tenant_id,h.room_id,g.principal_id);
  SELECT file_id,version INTO STRICT fid,ver FROM app.file_versions WHERE id=h.version_id;
 END IF;
 SELECT * INTO STRICT f FROM app.files WHERE tenant_id=g.tenant_id AND owner_user_id=g.principal_id
  AND id=fid AND classification='formal' FOR UPDATE;
 SELECT * INTO STRICT v FROM app.file_versions WHERE file_id=f.id AND version=ver FOR UPDATE;
 IF shared IS NOT NULL THEN
  IF app.current_share(h.room_id,g.id) IS DISTINCT FROM shared OR NOT EXISTS(
   SELECT FROM app.messages WHERE room_id=h.room_id AND file_share=shared AND state='published')
  THEN RAISE insufficient_privilege; END IF;
 END IF;
 IF op IN ('share','revoke','delete') THEN
  IF k IS NULL OR k !~ '^[A-Za-z0-9._-]{1,128}$' THEN RAISE check_violation; END IF;
  previous:=sha256(convert_to(jsonb_build_array(v.id,room)::text,'UTF8'));
  SELECT * INTO rec FROM app.request_receipts WHERE tenant_id=g.tenant_id AND actor_id=g.principal_id AND operation='files.'||op AND idempotency_key=k;
  IF FOUND THEN
   IF rec.request_hash<>previous THEN RAISE SQLSTATE 'HS001'; END IF;
   RETURN rec.response;
  END IF;
 END IF;
 IF f.state<>'active' OR v.state<>'committed' OR v.scan_state<>'clean' THEN RAISE no_data_found; END IF;
 IF op IN ('ticket','read') THEN
  IF proof IS NULL OR length(proof)<>32 OR purpose NOT IN ('download','preview') OR purpose IS NULL THEN RAISE check_violation; END IF;
  IF op='ticket' THEN
   IF (SELECT count(*) FROM app.file_tickets WHERE login=token AND expires_at>clock_timestamp() AND consumed_at IS NULL)>=16 THEN RAISE SQLSTATE 'HS004'; END IF;
   INSERT INTO app.file_tickets(proof,tenant_id,version_id,login,acl_epoch,data_epoch,grant_revision,purpose,share_id,expires_at)
    VALUES(proof,g.tenant_id,v.id,token,f.acl_epoch,f.data_epoch,g.revision,purpose,shared,least(clock_timestamp()+interval '30 seconds',g.expires_at));
  ELSE
   UPDATE app.file_tickets x SET consumed_at=clock_timestamp() WHERE x.proof=file_access.proof AND login=token AND version_id=v.id
    AND x.purpose=file_access.purpose AND x.share_id IS NOT DISTINCT FROM shared AND acl_epoch=f.acl_epoch AND data_epoch=f.data_epoch
    AND x.grant_revision=g.revision AND x.consumed_at IS NULL AND x.expires_at>clock_timestamp();
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  END IF;
  RETURN jsonb_build_object('version_id',v.id,'sha256',v.sha256,'bytes',v.bytes,'media_type',v.media_type,'name',f.name);
 END IF;
 UPDATE app.file_shares SET revoked_at=clock_timestamp() WHERE version_id IN (SELECT id FROM app.file_versions WHERE file_id=f.id) AND revoked_at IS NULL;
 UPDATE app.files SET acl_epoch=acl_epoch+1 WHERE id=f.id RETURNING * INTO f;
 IF op='share' THEN
  -- dm_scope holds this owner's room lock. A live release on another
  -- file still requires explicit revocation, even by its owner.
  UPDATE app.file_shares x SET revoked_at=clock_timestamp()
   WHERE x.tenant_id=g.tenant_id AND x.room_id=room AND x.revoked_at IS NULL
    AND app.current_share(room,g.id) IS DISTINCT FROM x.id;
  INSERT INTO app.file_shares(tenant_id,room_id,grant_id,grant_revision,version_id,acl_epoch,audience)
   VALUES(f.tenant_id,room,g.id,g.revision,v.id,f.acl_epoch,audience_version) RETURNING * INTO h;
  IF app.current_share(room,g.id) IS DISTINCT FROM h.id THEN RAISE insufficient_privilege; END IF;
 ELSIF op='delete' THEN
  UPDATE app.file_versions SET state='deleted' WHERE id=v.id;
  UPDATE app.files SET current_version=CASE WHEN current_version=ver THEN NULL ELSE current_version END,
   data_epoch=data_epoch+1 WHERE id=f.id;
 END IF;
 result:=jsonb_build_object('version_id',v.id,'operation',op,'share_id',h.id);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,file_version_id,expires_at,response)
 VALUES(g.tenant_id,'customer','user',g.principal_id,'files.'||op,k,previous,200,v.id,clock_timestamp()+interval '1 day',result);
 RETURN result;
END $$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
