-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,75)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 密码身份及历史会话沿用原主键，第三方仅保存不可展示的绑定摘要。
ALTER TABLE app.identities DROP CONSTRAINT identities_provider_check, DROP CONSTRAINT identities_issuer_check,
 ADD CHECK ((provider='password' AND issuer='hisuda') OR
 (provider IN ('sms','email','wechat','alipay','google','apple') AND issuer<>'' AND verified_at IS NOT NULL));
CREATE UNIQUE INDEX one_login_per_channel ON app.identities(user_id,provider) WHERE provider<>'password' AND state='active';

CREATE TABLE app.link_challenges(
 key_hash bytea PRIMARY KEY, state_hash bytea UNIQUE NOT NULL CHECK(length(state_hash)=32),
 channel text NOT NULL CHECK(channel IN ('sms','email','wechat','alipay','google','apple')),
 action text NOT NULL CHECK(action IN ('login','recover','bind','unbind','replace','payment','connection','revoke_payment','revoke_connection')),
 issuer text NOT NULL, audience text NOT NULL, target_hash bytea NOT NULL, bot_id uuid REFERENCES app.bots(id),
 actor uuid REFERENCES app.auth_sessions(id), prior uuid REFERENCES app.identities(id),
 delivery text NOT NULL DEFAULT 'unknown' CHECK(delivery IN ('unknown','sent')),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(), expires_at timestamptz NOT NULL DEFAULT clock_timestamp()+interval '2 minutes',
 attempts int NOT NULL DEFAULT 0 CHECK(attempts IN (0,1)), proof_hash bytea, consumed_at timestamptz,
 claim bytea UNIQUE, finished_at timestamptz,
 CHECK ((actor IS NULL)=(action IN ('login','recover')) AND (bot_id IS NOT NULL)=(action IN ('connection','revoke_connection')))
);
CREATE INDEX link_rate ON app.link_challenges(channel,target_hash,created_at);
-- 支付与机器人连接没有登录身份，也不能互认。
CREATE TABLE app.external_grants(
 id uuid PRIMARY KEY DEFAULT uuidv7(), tenant_id uuid NOT NULL,user_id uuid NOT NULL,
 kind text NOT NULL CHECK(kind IN ('payment','connection')),channel text NOT NULL,subject_hash bytea NOT NULL,
 bot_id uuid, granted_at timestamptz NOT NULL DEFAULT clock_timestamp(), revoked_at timestamptz,
 CHECK ((kind='connection')=(bot_id IS NOT NULL)),
 FOREIGN KEY(tenant_id,user_id) REFERENCES app.tenant_members(tenant_id,user_id),
 FOREIGN KEY(tenant_id,bot_id) REFERENCES app.bots(tenant_id,id)
);
CREATE UNIQUE INDEX external_active ON app.external_grants(tenant_id,user_id,kind,channel,bot_id) NULLS NOT DISTINCT WHERE revoked_at IS NULL;
ALTER TABLE app.link_challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.link_challenges FORCE ROW LEVEL SECURITY;
CREATE POLICY bootstrap ON app.link_challenges TO hisuda_owner USING(true);
ALTER TABLE app.external_grants ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.external_grants FORCE ROW LEVEL SECURITY;
CREATE POLICY bootstrap ON app.external_grants TO hisuda_owner USING(true);

CREATE FUNCTION app.link_actor(token bytea,bot uuid) RETURNS app.auth_sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE s app.auth_sessions;
BEGIN
 PERFORM app.authorize(token,'bot.read',bot);
 SELECT * INTO s FROM app.auth_sessions WHERE token_hash=token AND created_at>clock_timestamp()-interval '5 minutes';
 IF NOT FOUND THEN RAISE invalid_password; END IF;
 RETURN s;
END $$;

CREATE FUNCTION app.link_start(token bytea,k bytea,st bytea,ch text,act text,target bytea,bot text,iss text,aud text)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE s app.auth_sessions; b uuid:=nullif(bot,'')::uuid; prev uuid;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 IF act NOT IN ('login','recover') THEN
  s:=app.link_actor(token,b);
  SELECT id INTO prev FROM app.identities WHERE user_id=s.user_id AND provider=ch AND state='active';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(ch||encode(target,'hex'),75));
 IF EXISTS(SELECT FROM app.link_challenges WHERE key_hash=k) THEN RAISE unique_violation; END IF;
 IF (SELECT count(*) FROM app.link_challenges WHERE channel=ch AND target_hash=target AND created_at>now()-interval '1 minute'
  AND actor IS NOT DISTINCT FROM s.id)>=10 THEN RAISE SQLSTATE 'HS004'; END IF;
 INSERT INTO app.link_challenges(key_hash,state_hash,channel,action,target_hash,actor,bot_id,issuer,audience,prior)
 VALUES(k,st,ch,act,target,s.id,b,iss,aud,prev);
END $$;
CREATE FUNCTION app.link_sent(st bytea) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 UPDATE app.link_challenges SET delivery='sent' WHERE state_hash=st AND delivery='unknown' AND expires_at>clock_timestamp();
 IF NOT FOUND THEN RAISE invalid_password; END IF;
END $$;
CREATE FUNCTION app.link_claim(token bytea,st bytea,ticket bytea,proof bytea)
 RETURNS TABLE(ch text,kind text,target bytea,iss text,aud text) LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE x app.link_challenges;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 UPDATE app.link_challenges l SET attempts=1,claim=ticket,proof_hash=proof,consumed_at=clock_timestamp()
 WHERE state_hash=st AND attempts=0 AND delivery='sent' AND expires_at>clock_timestamp()
 AND (actor IS NULL OR actor=(SELECT id FROM app.auth_sessions WHERE token_hash=token AND revoked_at IS NULL))
 RETURNING * INTO x;
 IF NOT FOUND THEN RAISE invalid_password; END IF;
 IF x.actor IS NOT NULL THEN PERFORM app.link_actor(token,x.bot_id); END IF;
 RETURN QUERY SELECT x.channel,CASE WHEN x.action IN ('payment','revoke_payment') THEN 'payment'
  WHEN x.bot_id IS NOT NULL THEN 'connection' ELSE 'login' END,x.target_hash,x.issuer,x.audience;
END $$;

CREATE FUNCTION app.link_finish(token bytea,ticket bytea,sub bytea,fresh bytea)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE x app.link_challenges; s app.auth_sessions; i app.identities; prev app.identities; k text; t uuid; epoch bigint;
BEGIN
 IF NOT app.customer_ready() OR length(sub)<>32 THEN RAISE insufficient_privilege; END IF;
 UPDATE app.link_challenges SET finished_at=clock_timestamp() WHERE claim=ticket AND finished_at IS NULL
 AND attempts=1 AND expires_at>clock_timestamp() RETURNING * INTO x;
 IF NOT FOUND THEN RAISE invalid_password; END IF;
 IF x.actor IS NOT NULL THEN
  s:=app.link_actor(token,x.bot_id);
  IF s.id IS DISTINCT FROM x.actor THEN RAISE invalid_password; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(s.user_id::text,75));
  IF x.action IN ('payment','revoke_payment','connection','revoke_connection') THEN
   k:=CASE WHEN x.bot_id IS NULL THEN 'payment' ELSE 'connection' END;
   IF x.action=k THEN
    INSERT INTO app.external_grants(tenant_id,user_id,kind,channel,subject_hash,bot_id)
     VALUES(s.tenant_id,s.user_id,k,x.channel,sub,x.bot_id);
    RETURN 'authorized';
   END IF;
   UPDATE app.external_grants SET revoked_at=clock_timestamp() WHERE tenant_id=s.tenant_id AND user_id=s.user_id
    AND kind=k AND channel=x.channel AND subject_hash=sub AND bot_id IS NOT DISTINCT FROM x.bot_id AND revoked_at IS NULL;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
   RETURN 'revoked';
  END IF;
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(encode(sub,'hex'),76));
 SELECT * INTO i FROM app.identities WHERE provider=x.channel AND address_lookup_hash=sub FOR UPDATE;
 IF x.action IN ('login','recover') THEN
  SELECT z.id,u.security_epoch INTO t,epoch FROM app.users u JOIN app.tenants z ON z.owner_user_id=u.id
   JOIN app.tenant_members m ON m.tenant_id=z.id AND m.user_id=u.id
   WHERE u.id=i.user_id AND i.state='active' AND i.issuer=x.issuer AND u.realm='customer' AND u.state='active'
   AND z.kind='personal' AND z.state='active' AND z.settings @> '{"development":false}' AND m.state='active' AND m.role='owner'
   FOR SHARE OF u,z,m;
  IF NOT FOUND THEN RAISE invalid_password; END IF;
  IF x.action='recover' THEN
   UPDATE app.auth_sessions SET revoked_at=clock_timestamp(),revision=revision+1 WHERE user_id=i.user_id AND revoked_at IS NULL;
  END IF;
  INSERT INTO app.auth_sessions(user_id,identity_id,tenant_id,audience,token_hash,security_epoch,expires_at)
   VALUES(i.user_id,i.id,t,'customer',fresh,epoch,clock_timestamp()+interval '30 minutes');
  RETURN 'session';
 END IF;
 SELECT * INTO prev FROM app.identities WHERE user_id=s.user_id AND provider=x.channel AND state='active' FOR UPDATE;
 IF prev.id IS DISTINCT FROM x.prior OR (i.user_id IS NOT NULL AND i.user_id<>s.user_id) OR
  (x.action='bind' AND prev.id IS NOT NULL) THEN RAISE unique_violation; END IF;
 IF x.action IN ('unbind','replace') THEN
  IF prev.id IS NULL OR (x.action='unbind' AND prev.id IS DISTINCT FROM i.id) OR (x.action='replace' AND prev.id=i.id)
   THEN RAISE insufficient_privilege; END IF;
  IF x.action='unbind' AND NOT EXISTS(SELECT FROM app.identities WHERE user_id=s.user_id AND id<>prev.id AND state='active')
   THEN RAISE insufficient_privilege; END IF;
  UPDATE app.identities SET state='disabled',revision=revision+1 WHERE id=prev.id;
  UPDATE app.auth_sessions SET revoked_at=clock_timestamp(),revision=revision+1 WHERE identity_id=prev.id AND revoked_at IS NULL;
  IF x.action='unbind' THEN RETURN 'revoked'; END IF;
 END IF;
 IF i.id IS NULL THEN
  INSERT INTO app.identities(user_id,realm,provider,issuer,subject,address_lookup_hash,state,verified_at)
   VALUES(s.user_id,'customer',x.channel,x.issuer,encode(sub,'hex'),sub,'active',clock_timestamp());
 ELSE
  UPDATE app.identities SET state='active',verified_at=clock_timestamp(),revision=revision+1 WHERE id=i.id;
 END IF;
 RETURN 'bound';
END $$;
REVOKE EXECUTE ON FUNCTION app.link_actor(bytea,uuid),app.link_start(bytea,bytea,bytea,text,text,bytea,text,text,text),
 app.link_sent(bytea),app.link_claim(bytea,bytea,bytea,bytea),app.link_finish(bytea,bytea,bytea,bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.link_start(bytea,bytea,bytea,text,text,bytea,text,text,text),
 app.link_sent(bytea),app.link_claim(bytea,bytea,bytea,bytea),app.link_finish(bytea,bytea,bytea,bytea) TO hisuda_api;

-- +goose StatementEnd
