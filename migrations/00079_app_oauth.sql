-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,79)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 与登录及扣款分离。保留原模型凭据的 provider/purpose 联合约束。
ALTER TABLE app.credentials DROP CONSTRAINT credentials_provider_check,DROP CONSTRAINT credentials_purpose_check,
 ADD CHECK((purpose='model.responses' AND provider='tokenhub') OR (purpose='app.oauth' AND provider ~ '^[a-z0-9_-]{1,48}$'));
ALTER TABLE app.connections ADD credential_id uuid,ADD issuer text,ADD rotating boolean NOT NULL DEFAULT false,
 ADD revocation_pending boolean NOT NULL DEFAULT false,
 ADD FOREIGN KEY(tenant_id,credential_id) REFERENCES app.credentials(tenant_id,id);
CREATE TABLE app.remote_challenges(
 state_hash bytea PRIMARY KEY,session_hash bytea NOT NULL,grant_id uuid NOT NULL REFERENCES app.grants,
 revision bigint NOT NULL,provider text NOT NULL,config_hash text NOT NULL,account text NOT NULL,
 slot uuid NOT NULL DEFAULT uuidv7(),sealed text NOT NULL,expires_at timestamptz NOT NULL,
 consumed_at timestamptz,completed_at timestamptz);
CREATE TABLE app.connection_audit(slot uuid REFERENCES app.connections,revision bigint,action text,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),PRIMARY KEY(slot,revision,action));
ALTER TABLE app.remote_challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.remote_challenges FORCE ROW LEVEL SECURITY;
ALTER TABLE app.connection_audit ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.connection_audit FORCE ROW LEVEL SECURITY;
CREATE POLICY owner_only ON app.remote_challenges TO hisuda_owner USING(true);
CREATE POLICY owner_only ON app.connection_audit TO hisuda_owner USING(true);
CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON app.connection_audit FOR EACH ROW EXECUTE FUNCTION app.immutable_fact();

CREATE FUNCTION app.connection_log() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 INSERT INTO app.connection_audit(slot,revision,action) VALUES(NEW.id,NEW.credential_revision,
 CASE WHEN TG_OP='INSERT' THEN 'connected' WHEN NEW.state='revoked' THEN CASE WHEN OLD.state='revoked' THEN 'confirmed' ELSE 'revoked' END
 WHEN NEW.rotating THEN 'refresh_started' ELSE 'rotated' END);
 IF NEW.state='revoked' THEN
  UPDATE app.credentials SET state='revoked',updated_at=clock_timestamp() WHERE id=NEW.credential_id;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER audit AFTER INSERT OR UPDATE ON app.connections FOR EACH ROW EXECUTE FUNCTION app.connection_log();

CREATE FUNCTION app.oauth_step(tok bytea,op text,p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(tok,'apps.manage'); h app.remote_challenges; c app.connections;
 sh bytea:=sha256(convert_to(p->>'state','UTF8')); cid uuid; v bigint;
BEGIN
 IF op='start' THEN
  INSERT INTO app.remote_challenges(state_hash,session_hash,grant_id,revision,provider,config_hash,account,sealed,expires_at)
  VALUES(sh,tok,g.id,g.revision,p->>'provider',p->>'config',p->>'account',p->>'sealed',clock_timestamp()+interval '3 minutes');
  RETURN '{}';
 ELSIF op IN ('consume','store') THEN
  SELECT * INTO STRICT h FROM app.remote_challenges WHERE state_hash=sh AND session_hash=tok AND grant_id=g.id AND revision=g.revision
   AND config_hash=p->>'config' AND provider=p->>'provider' AND completed_at IS NULL AND expires_at>clock_timestamp() FOR UPDATE;
  IF op='consume' THEN
   UPDATE app.remote_challenges SET consumed_at=clock_timestamp() WHERE state_hash=sh AND consumed_at IS NULL;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
   RETURN jsonb_build_object('slot',h.slot,'tenant',g.tenant_id,'account',h.account,'sealed',h.sealed);
  END IF;
  IF h.consumed_at IS NULL OR h.account IS DISTINCT FROM p->>'account' THEN RAISE insufficient_privilege; END IF;
  UPDATE app.remote_challenges SET completed_at=clock_timestamp() WHERE state_hash=sh;
  cid:=h.slot; v:=1;
 ELSE
  SELECT * INTO STRICT c FROM app.connections WHERE id=(p->>'slot')::uuid AND owner_user_id=g.principal_id AND tenant_id=g.tenant_id
   AND credential_revision=(p->>'revision')::bigint AND credential_id IS NOT NULL FOR UPDATE;
  IF op='confirm' AND c.revocation_pending THEN
   UPDATE app.connections SET revocation_pending=false WHERE id=c.id; RETURN '{}';
  END IF;
  IF c.state<>'active' THEN RAISE insufficient_privilege; END IF;
  IF op='reserve' AND NOT c.rotating THEN
   UPDATE app.connections SET rotating=true WHERE id=c.id; RETURN '{}';
  ELSIF op='revoke' THEN
   UPDATE app.connections SET state='revoked',rotating=false,revocation_pending=true,credential_revision=credential_revision+1 WHERE id=c.id RETURNING * INTO c;
   RETURN app.remote_info(c);
  ELSIF op<>'rotate' OR NOT c.rotating OR c.external_account_id IS DISTINCT FROM p->>'account'
   OR c.issuer IS DISTINCT FROM p->>'issuer' THEN RAISE insufficient_privilege; END IF;
  cid:=c.id; v:=c.credential_revision+1;
  UPDATE app.credentials SET state='revoked',updated_at=clock_timestamp() WHERE id=c.credential_id;
 END IF;
 INSERT INTO app.credentials(id,tenant_id,owner_user_id,purpose,provider,endpoint,account,material_kind,
  ciphertext,wrapped_dek,nonce,key_version,aad,state,expires_at,revision)
 VALUES(uuidv7(),g.tenant_id,g.principal_id,'app.oauth',p->>'provider',p->>'endpoint',
  encode(sha256(convert_to(p->>'account','UTF8')),'hex'),'encrypted_secret',
  decode(p->>'data','base64'),decode(p->>'dek','base64'),decode(p->>'iv','base64'),1,decode(p->>'aad','base64'),
  'active',(p->>'expires')::timestamptz,v) RETURNING id INTO c.credential_id;
 IF op='store' THEN
  INSERT INTO app.connections(id,tenant_id,owner_user_id,provider,external_account_id,endpoint_origin,protocol,scopes,credential_id,issuer)
  VALUES(cid,g.tenant_id,g.principal_id,h.provider,h.account,p->>'endpoint',p->>'protocol',
   ARRAY(SELECT jsonb_array_elements_text(p->'scopes')),c.credential_id,p->>'issuer') RETURNING * INTO c;
 ELSE
  UPDATE app.connections a SET credential_id=c.credential_id,credential_revision=v,rotating=false WHERE a.id=cid RETURNING * INTO c;
 END IF;
 RETURN app.remote_info(c);
END $$;

CREATE FUNCTION app.remote_secret(s uuid,v bigint,mode text) RETURNS jsonb LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT jsonb_build_object('data',encode(k.ciphertext,'base64'),'dek',encode(k.wrapped_dek,'base64'),'iv',encode(k.nonce,'base64'))
 FROM app.connections c JOIN app.credentials k ON c.credential_id=k.id AND c.tenant_id=k.tenant_id AND k.owner_user_id=c.owner_user_id
 WHERE c.id=s AND k.revision=v AND k.key_version=1 AND k.purpose='app.oauth' AND k.provider=c.provider AND k.endpoint=c.endpoint_origin
 AND ((c.state='active' AND k.state='active' AND c.credential_revision=v AND
  (mode='rotate' AND c.rotating OR mode='call' AND NOT c.rotating AND k.expires_at>clock_timestamp())) OR
  (mode='revoke' AND c.state='revoked' AND c.revocation_pending AND c.credential_revision=v+1))
$$;
REVOKE EXECUTE ON FUNCTION app.oauth_step(bytea,text,jsonb),app.remote_secret(uuid,bigint,text),app.connection_log() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.oauth_step(bytea,text,jsonb),app.remote_secret(uuid,bigint,text) TO hisuda_api;

-- +goose StatementEnd
