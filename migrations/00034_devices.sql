-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 本门只有受控开发端，不提前创建 Box 或本机配对凭据。
CREATE TABLE app.devices(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,owner_user_id uuid NOT NULL,
 kind text NOT NULL CHECK(kind='development'),endpoint_session uuid NOT NULL,
 screen_generation bigint NOT NULL DEFAULT 1 CHECK(screen_generation>0),
 capabilities text[] NOT NULL CHECK(capabilities IN (ARRAY['view'],ARRAY['control'],ARRAY['view','control'])),
 state text NOT NULL DEFAULT 'active' CHECK(state IN ('active','revoked')),
 control_epoch bigint NOT NULL DEFAULT 1 CHECK(control_epoch>0),
 control_holder uuid, control_until timestamptz,
 UNIQUE(tenant_id,id),
 FOREIGN KEY(tenant_id,owner_user_id) REFERENCES app.tenant_members(tenant_id,user_id),
 FOREIGN KEY(tenant_id,endpoint_session) REFERENCES app.auth_sessions(tenant_id,id),
 FOREIGN KEY(tenant_id,control_holder) REFERENCES app.auth_sessions(tenant_id,id),
 CHECK((control_holder IS NULL)=(control_until IS NULL)),
 CHECK(control_holder IS NULL OR (state='active' AND 'control'=ANY(capabilities)))
);
ALTER TABLE app.devices ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.devices FORCE ROW LEVEL SECURITY;
CREATE POLICY device_owner ON app.devices TO hisuda_owner USING(true);

-- 保留历史回执条件。票据签发、兑换共用原回执，分别只能登记一次。
ALTER TABLE app.request_receipts
 ADD COLUMN device_id uuid, ADD COLUMN device_session uuid, ADD COLUMN device_grant_revision bigint,
 ADD COLUMN ticket_hash bytea CHECK(octet_length(ticket_hash)=32),
 ADD FOREIGN KEY(tenant_id,device_id) REFERENCES app.devices(tenant_id,id),
 ADD FOREIGN KEY(tenant_id,device_session) REFERENCES app.auth_sessions(tenant_id,id),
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
 (operation='chat.preferences' AND http_status=200 AND message_id IS NULL AND result_ref IS NULL) OR
 (result_ref IS NOT NULL AND (
 (message_id IS NULL AND ((operation='bot.create' AND http_status=201) OR
 (operation IN ('bot.avatar','bot.rename','bot.rename_queued','bot.probe_cancel') AND http_status=200)
 OR (operation='bot.probe' AND http_status=202))) OR
 (operation='message.send' AND http_status=202 AND message_id IS NOT NULL)))))))));
CREATE UNIQUE INDEX device_ticket_once ON app.request_receipts(operation,ticket_hash) WHERE ticket_hash IS NOT NULL;

CREATE FUNCTION app.device_view(d app.devices) RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object('version',1,'id',d.id,'kind',d.kind,'state',d.state,'capabilities',d.capabilities,
  'screen_generation',d.screen_generation,'control_epoch',d.control_epoch,'control_until',d.control_until)
$$;
CREATE FUNCTION app.customer_devices(token bytea) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'device.manage',NULL);
BEGIN
 RETURN jsonb_build_object('version',1,'devices',coalesce((SELECT jsonb_agg(app.device_view(d) ORDER BY d.id)
 FROM app.devices d WHERE d.tenant_id=g.tenant_id AND d.owner_user_id=g.principal_id),'[]'));
END $$;

CREATE FUNCTION app.device_command(token bytea,op text,target uuid,k text,expected bigint,caps text[],purpose text,proof bytea)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants; sid uuid; d app.devices; prior app.request_receipts; issued app.request_receipts;
 req bytea; result jsonb; deadline timestamptz; endpoint_until timestamptz; issuer_until timestamptz;
BEGIN
 IF op IS NULL OR op NOT IN ('register','ticket','redeem','handback','revoke') OR k IS NULL OR k !~ '^[a-zA-Z0-9._-]{1,128}$'
 OR expected IS NULL OR (op='register')<>(target IS NULL) OR (op<>'register' AND expected<1)
 OR (op='register')<>(caps IS NOT NULL) OR (op IN ('ticket','redeem'))<>(proof IS NOT NULL)
 OR purpose IS NULL OR (op IN ('ticket','redeem') AND (purpose NOT IN ('view','control') OR octet_length(proof)<>32))
 OR (op NOT IN ('ticket','redeem') AND purpose<>'') THEN RAISE check_violation; END IF;
 g:=app.authorize(token,CASE WHEN purpose='' THEN 'device.manage' ELSE 'device.'||purpose END,NULL);
 SELECT id,expires_at INTO STRICT sid,issuer_until FROM app.auth_sessions WHERE token_hash=token;
 req:=sha256(convert_to(jsonb_build_array(sid,op,target,expected,caps,purpose,proof)::text,'UTF8'));
 PERFORM pg_advisory_xact_lock(hashtextextended(g.tenant_id::text,1703));
 IF target IS NOT NULL THEN
  SELECT * INTO STRICT d FROM app.devices WHERE tenant_id=g.tenant_id AND owner_user_id=g.principal_id AND id=target FOR UPDATE;
  IF purpose<>'' AND NOT purpose=ANY(d.capabilities) THEN RAISE insufficient_privilege; END IF;
 END IF;
 SELECT * INTO prior FROM app.request_receipts WHERE tenant_id=g.tenant_id AND actor_id=g.principal_id
  AND operation='device.'||op AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>req THEN RAISE SQLSTATE 'HS001'; END IF;
  IF op='redeem' THEN RAISE SQLSTATE 'HS001'; END IF;
  IF op<>'ticket' THEN RETURN prior.response; END IF;
  IF prior.expires_at<=clock_timestamp() OR prior.device_grant_revision<>g.revision THEN RAISE insufficient_privilege; END IF;
 END IF;
 deadline:=clock_timestamp()+interval '1 day';
 IF op='register' THEN
  INSERT INTO app.devices(tenant_id,owner_user_id,kind,endpoint_session,capabilities)
  VALUES(g.tenant_id,g.principal_id,'development',sid,ARRAY(SELECT unnest(caps) ORDER BY 1 DESC)) RETURNING * INTO d;
 ELSE
  IF d.state<>'active' OR d.control_epoch<>expected THEN RAISE SQLSTATE 'HS001'; END IF;
  IF op IN ('handback','revoke') THEN
   IF op='handback' AND (d.control_holder IS NULL OR sid NOT IN (d.control_holder,d.endpoint_session)) THEN RAISE insufficient_privilege; END IF;
   UPDATE app.devices SET control_epoch=control_epoch+1,control_holder=NULL,control_until=NULL,
    state=CASE WHEN op='revoke' THEN 'revoked' ELSE state END WHERE id=d.id RETURNING * INTO d;
  ELSE
   SELECT expires_at INTO endpoint_until FROM app.auth_sessions WHERE id=d.endpoint_session AND user_id=g.principal_id
    AND tenant_id=g.tenant_id AND audience='customer' AND revoked_at IS NULL AND expires_at>clock_timestamp();
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
   IF purpose='control' AND d.control_until>clock_timestamp() THEN RAISE SQLSTATE 'HS001'; END IF;
   IF EXISTS(SELECT FROM app.request_receipts WHERE operation='device.redeem' AND ticket_hash=proof)
   THEN RAISE SQLSTATE 'HS001'; END IF;
   IF op='ticket' THEN
    IF prior.id IS NOT NULL THEN RETURN prior.response; END IF;
    -- 短票最多三十秒，且不能超过任一登录及原授权。
    deadline:=least(clock_timestamp()+interval '30 seconds',g.expires_at,endpoint_until,issuer_until);
   ELSE
    IF d.endpoint_session<>sid THEN RAISE insufficient_privilege; END IF;
    SELECT r.* INTO issued FROM app.request_receipts r JOIN app.auth_sessions a ON a.id=r.device_session
     WHERE r.tenant_id=g.tenant_id AND r.actor_id=g.principal_id AND r.operation='device.ticket' AND r.device_id=target
     AND r.ticket_hash=proof AND r.device_grant_revision=g.revision AND r.expires_at>clock_timestamp()
     AND r.response->>'purpose'=purpose AND (r.response->>'control_epoch')::bigint=expected
     AND (r.response->>'screen_generation')::bigint=d.screen_generation AND a.revoked_at IS NULL AND a.expires_at>clock_timestamp();
    IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
    IF purpose='control' THEN
     UPDATE app.devices SET control_holder=issued.device_session,control_until=issued.expires_at,
      control_epoch=control_epoch+1 WHERE id=d.id RETURNING * INTO d;
    END IF;
   END IF;
  END IF;
 END IF;
 result:=app.device_view(d);
 IF purpose<>'' THEN result:=result||jsonb_build_object('purpose',purpose,'expires_at',coalesce(issued.expires_at,deadline)); END IF;
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
  http_status,device_id,device_session,device_grant_revision,ticket_hash,expires_at,response)
 VALUES(g.tenant_id,'customer','user',g.principal_id,'device.'||op,k,req,200,d.id,sid,g.revision,proof,deadline,result);
 RETURN result;
END $$;

-- 登出与撤权在原事务内释放控制权，旧代次不能再兑换。
CREATE FUNCTION app.fence_devices() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF TG_TABLE_NAME='auth_sessions' THEN
  UPDATE app.devices SET control_holder=NULL,control_until=NULL,control_epoch=control_epoch+1,
   state=CASE WHEN endpoint_session=NEW.id THEN 'revoked' ELSE state END
   WHERE tenant_id=NEW.tenant_id AND state='active' AND NEW.id IN (endpoint_session,control_holder);
 ELSE
  UPDATE app.devices SET control_holder=NULL,control_until=NULL,control_epoch=control_epoch+1
   WHERE tenant_id=NEW.tenant_id AND owner_user_id=NEW.principal_id AND control_holder IS NOT NULL;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER device_logout AFTER UPDATE OF revoked_at ON app.auth_sessions FOR EACH ROW
 WHEN (OLD.revoked_at IS NULL AND NEW.revoked_at IS NOT NULL) EXECUTE FUNCTION app.fence_devices();
CREATE TRIGGER device_policy AFTER UPDATE ON app.grants FOR EACH ROW
 WHEN (OLD.revision<>NEW.revision OR OLD.revoked_at IS DISTINCT FROM NEW.revoked_at) EXECUTE FUNCTION app.fence_devices();
REVOKE EXECUTE ON FUNCTION app.device_view(app.devices),app.fence_devices(),app.customer_devices(bytea),
 app.device_command(bytea,text,uuid,text,bigint,text[],text,bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.customer_devices(bytea),app.device_command(bytea,text,uuid,text,bigint,text[],text,bytea) TO hisuda_api;
-- +goose StatementEnd