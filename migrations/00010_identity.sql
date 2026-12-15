-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10]::bigint[]
$$;
GRANT EXECUTE ON FUNCTION run.schema_ready() TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

ALTER TABLE app.auth_challenges DROP CONSTRAINT auth_challenges_purpose_check,
 ADD CHECK(purpose IN ('login','register'));
CREATE UNIQUE INDEX challenge_nonce ON app.auth_challenges(proof_hash);
CREATE UNIQUE INDEX challenge_key ON app.auth_challenges(target_lookup_hash,purpose,(flow_metadata->>'key'));
CREATE INDEX challenge_rate ON app.auth_challenges(target_lookup_hash,created_at);
CREATE FUNCTION app.customer_ready() RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT session_user='hisuda_api' AND current_database()='hisuda_test' AND run.schema_ready()
$$;

CREATE FUNCTION app.password_challenge(target bytea,proof bytea,flow text,k text) RETURNS void
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF NOT app.customer_ready() OR length(k) NOT BETWEEN 1 AND 128 THEN RAISE insufficient_privilege; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(encode(target,'hex'),102));
 IF (SELECT count(*) FROM app.auth_challenges WHERE target_lookup_hash=target AND created_at>now()-interval '1 minute')>=10
 THEN RAISE SQLSTATE 'HS004'; END IF;
 INSERT INTO app.auth_challenges(purpose,channel,target_lookup_hash,proof_hash,flow_metadata,expires_at)
 VALUES(flow,'password',target,proof,jsonb_build_object('schema_version',1,'key',k),now()+interval '2 minutes');
END $$;

CREATE FUNCTION app.password_record(target bytea,proof bytea,flow text) RETURNS text
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE h text;
BEGIN
 IF NOT app.customer_ready() OR NOT EXISTS(SELECT FROM app.auth_challenges WHERE proof_hash=proof AND purpose=flow
 AND target_lookup_hash=target AND state='issued' AND expires_at>clock_timestamp()) THEN RAISE invalid_password; END IF;
 SELECT u.password_hash INTO h FROM app.identities i JOIN app.users u ON u.id=i.user_id
 WHERE i.address_lookup_hash=target AND i.realm='customer' AND i.provider='password' AND i.state='active'
 AND u.realm='customer' AND u.state='active';
 RETURN coalesce(h,'');
END $$;

CREATE FUNCTION app.password_session(target bytea,proof bytea,flow text,stored text,token bytea,agreement text)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE u uuid; t uuid; i uuid; epoch bigint;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 UPDATE app.auth_challenges SET attempts=1,state='failed',consumed_at=clock_timestamp(),
 updated_at=clock_timestamp(),revision=revision+1 WHERE proof_hash=proof AND purpose=flow AND channel='password'
 AND target_lookup_hash=target AND state='issued' AND expires_at>clock_timestamp();
 IF NOT FOUND OR stored IS NULL OR stored NOT LIKE '$argon2id$v=19$m=65536,t=3,p=1$%' THEN RETURN 'denied'; END IF;
 IF flow='register' THEN
  IF agreement IS DISTINCT FROM 'dev-1' THEN RETURN 'denied'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(encode(target,'hex'),102));
  IF EXISTS(SELECT FROM app.identities WHERE address_lookup_hash=target AND provider='password') THEN RETURN 'conflict'; END IF;
  INSERT INTO app.users(realm,display_name,locale,timezone,state,password_hash)
   VALUES('customer','user','zh-CN','UTC','active',stored) RETURNING id,security_epoch INTO u,epoch;
  INSERT INTO app.identities(user_id,realm,provider,issuer,subject,address_lookup_hash,state)
   VALUES(u,'customer','password','hisuda',encode(target,'hex'),target,'active') RETURNING id INTO i;
  INSERT INTO app.tenants(kind,owner_user_id,name,state) VALUES('personal',u,'personal','active') RETURNING id INTO t;
  INSERT INTO app.tenant_members(tenant_id,user_id,role,state) VALUES(t,u,'owner','active');
  INSERT INTO app.grants(tenant_id,principal_kind,principal_id,resource_kind,resource_id,actions,constraints,
   data_release_scope,policy_epoch,data_epoch) VALUES(t,'user',u,'personal',t,ARRAY['bot.create','bot.read'],
   '{"schema_version":1,"bots":4,"execution":false,"cost":0}','owner',1,1);
 ELSIF flow='login' THEN
  SELECT x.id,y.id,z.id,x.security_epoch INTO u,i,t,epoch FROM app.users x JOIN app.identities y ON y.user_id=x.id
   JOIN app.tenants z ON z.owner_user_id=x.id JOIN app.tenant_members m ON m.tenant_id=z.id AND m.user_id=x.id
   WHERE x.realm='customer' AND x.state='active' AND y.state='active' AND y.address_lookup_hash=target
   AND y.provider='password' AND x.password_hash=stored AND m.state='active' AND z.state='active'
   AND z.kind='personal' AND z.settings @> '{"development":false}' FOR SHARE OF x,y,z,m;
  IF NOT FOUND THEN RETURN 'denied'; END IF;
 ELSE RETURN 'denied'; END IF;
 UPDATE app.auth_challenges SET state='consumed',user_id=u,flow_metadata=flow_metadata||jsonb_build_object('agreement',agreement)
 WHERE proof_hash=proof;
 INSERT INTO app.auth_sessions(user_id,identity_id,tenant_id,audience,token_hash,security_epoch,expires_at)
 VALUES(u,i,t,'customer',token,epoch,clock_timestamp()+interval '30 minutes');
 RETURN t::text;
END $$;

CREATE FUNCTION app.logout(token bytea) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 UPDATE app.auth_sessions SET revoked_at=clock_timestamp(),revision=revision+1
 WHERE token_hash=token AND audience='customer' AND revoked_at IS NULL;
END $$;

-- This is the single customer decision point. All consumers recheck it in their transaction.
CREATE FUNCTION app.authorize(token bytea,act text,target uuid) RETURNS app.grants
 LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE s app.auth_sessions; g app.grants;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT a.* INTO s FROM app.auth_sessions a JOIN app.users u ON u.id=a.user_id
 JOIN app.identities i ON (i.id,i.user_id)=(a.identity_id,u.id)
 JOIN app.tenants t ON t.id=a.tenant_id AND t.owner_user_id=u.id
 JOIN app.tenant_members m ON m.tenant_id=t.id AND m.user_id=u.id
 WHERE a.token_hash=token AND a.audience='customer' AND a.expires_at>clock_timestamp() AND a.revoked_at IS NULL
 AND u.security_epoch=a.security_epoch AND u.realm='customer' AND t.settings @> '{"development":false}'
 AND t.kind='personal' AND m.role='owner' AND i.state='active' AND u.state='active' AND t.state='active' AND m.state='active'
 FOR SHARE OF a,u,i,t,m;
 IF NOT FOUND THEN RAISE invalid_password; END IF;
 SELECT p.* INTO g FROM app.grants p JOIN app.tenants t ON t.id=p.tenant_id
 WHERE p.tenant_id=s.tenant_id AND p.principal_id=s.user_id AND p.revoked_at IS NULL
 AND (p.expires_at IS NULL OR p.expires_at>clock_timestamp()) AND p.policy_epoch=t.policy_epoch AND p.data_epoch=t.data_epoch
 AND act=ANY(p.actions) AND p.constraints @> '{"schema_version":1,"execution":false,"cost":0}' FOR SHARE OF p;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 IF target IS NOT NULL THEN
  PERFORM FROM app.bots b JOIN app.rooms r ON r.id=b.default_dm_id AND r.dm_bot_id=b.id AND r.tenant_id=b.tenant_id
  JOIN app.room_members m ON m.room_id=r.id AND m.user_id=b.owner_user_id AND m.state='active'
  WHERE b.id=target AND b.tenant_id=s.tenant_id AND b.owner_user_id=s.user_id AND b.state='active'
  AND r.kind='dm' AND r.state='active' AND r.owner_user_id=s.user_id FOR SHARE OF r,m;
  IF NOT FOUND THEN RAISE no_data_found; END IF;
 END IF;
 RETURN g;
END $$;

CREATE FUNCTION app.bot_view(b app.bots) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('id',b.id,'name',b.name,'revision',b.revision,'default_dm_id',b.default_dm_id,'avatar',b.avatar)
$$;

CREATE FUNCTION app.customer_bots(token bytea,target uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',target); result jsonb;
BEGIN
 SELECT coalesce(jsonb_agg(app.bot_view(b) ORDER BY b.id),'[]'::jsonb) INTO result FROM app.bots b
 JOIN app.rooms r ON r.id=b.default_dm_id AND r.dm_bot_id=b.id AND r.owner_user_id=b.owner_user_id AND r.kind='dm' AND r.state='active'
 JOIN app.room_members m ON m.room_id=r.id AND m.user_id=b.owner_user_id AND m.state='active'
 WHERE b.tenant_id=g.tenant_id AND b.owner_user_id=g.principal_id AND b.state='active' AND (target IS NULL OR b.id=target);
 RETURN result;
END $$;

CREATE FUNCTION app.create_bot(token bytea,k text,label text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.create',NULL); prior app.request_receipts;
 t uuid:=g.tenant_id; u uuid:=g.principal_id; b app.bots; r uuid; s uuid; result jsonb;
 digest bytea:=sha256(convert_to(label,'UTF8'));
BEGIN
 IF label IS NULL OR length(btrim(label)) NOT BETWEEN 1 AND 64 OR label ~ '[[:cntrl:]]' THEN RAISE check_violation; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(t::text,103));
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=u AND operation='bot.create' AND idempotency_key=k;
 IF FOUND THEN
  PERFORM app.authorize(token,'bot.read',prior.result_ref);
  IF prior.request_hash<>digest THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 IF (SELECT count(*) FROM app.bots WHERE tenant_id=t AND owner_user_id=u)>=coalesce((g.constraints->>'bots')::int,0)
 THEN RAISE SQLSTATE 'HS005'; END IF;
 INSERT INTO app.bots(tenant_id,owner_user_id,name,persona,avatar) VALUES(t,u,label,'','') RETURNING * INTO b;
 INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,config_version,scope_ref)
 VALUES(t,t,b.id,b.config_version,jsonb_build_object('schema_version',1,'owner',u,'purpose','personal')) RETURNING id INTO s;
 INSERT INTO app.rooms(tenant_id,owner_user_id,kind,title,state,dm_bot_id,creation_key)
 VALUES(t,u,'dm',label,'active',b.id,'dm/'||b.id) RETURNING id INTO r;
 INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,user_id,bot_id,role,state)
 VALUES(t,r,t,u,NULL,'owner','active'),(t,r,t,NULL,b.id,'bot','active');
 UPDATE app.bots SET state='active',main_session_id=s,default_dm_id=r WHERE id=b.id RETURNING * INTO b;
 result:=app.bot_view(b);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
 http_status,result_ref,expires_at,response) VALUES(t,'customer','user',u,'bot.create',k,digest,201,b.id,now()+interval '1 day',result);
 RETURN result;
END $$;
GRANT EXECUTE ON FUNCTION app.customer_ready(),app.password_challenge(bytea,bytea,text,text),
 app.password_record(bytea,bytea,text),app.password_session(bytea,bytea,text,text,bytea,text),app.logout(bytea),
 app.customer_bots(bytea,uuid),app.create_bot(bytea,text,text) TO hisuda_api;
-- +goose StatementEnd
