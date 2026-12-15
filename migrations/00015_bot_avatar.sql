-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- Keep only the current, canonical profile thumbnail. API receipts contain its digest.
ALTER TABLE app.bots ADD COLUMN avatar_jpeg bytea CHECK (avatar_jpeg IS NULL OR octet_length(avatar_jpeg) BETWEEN 1 AND 65536);
ALTER TABLE app.request_receipts DROP CONSTRAINT request_receipts_check,
 ADD CHECK(response IS NOT NULL AND (
 (operation='chat.preferences' AND http_status=200 AND message_id IS NULL AND result_ref IS NULL) OR
 (result_ref IS NOT NULL AND (
 (message_id IS NULL AND ((operation='bot.create' AND http_status=201) OR
 (operation IN ('bot.avatar','bot.rename','bot.rename_queued','bot.probe_cancel') AND http_status=200)
 OR (operation='bot.probe' AND http_status=202))) OR
 (operation='message.send' AND http_status=202 AND message_id IS NOT NULL)))));
CREATE OR REPLACE FUNCTION app.password_session(target bytea,proof bytea,flow text,stored text,token bytea,agreement text)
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
   data_release_scope,policy_epoch,data_epoch) VALUES(t,'user',u,'personal',t,ARRAY['bot.create','bot.read','bot.rename','bot.avatar'],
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

-- Provision only the original, unmodified development grant for personal owners.
UPDATE app.grants g SET actions=array_append(g.actions,'bot.avatar'),revision=g.revision+1
 FROM app.tenants t JOIN app.users u ON u.id=t.owner_user_id
 WHERE current_database()='hisuda_test' AND t.id=g.tenant_id AND t.kind='personal'
 AND u.realm='customer' AND g.principal_id=u.id AND g.principal_kind='user'
 AND g.resource_kind='personal' AND g.resource_id=t.id AND g.data_release_scope='owner'
 AND g.actions=ARRAY['bot.create','bot.read','bot.rename'] AND g.revoked_at IS NULL AND g.expires_at IS NULL
 AND g.constraints='{"schema_version":1,"bots":4,"execution":false,"cost":0}';

CREATE FUNCTION app.set_avatar(token bytea,target uuid,k text,expected bigint,style text,photo bytea)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.avatar',target); b app.bots; prior app.request_receipts;
 ref text:=style||coalesce('/'||encode(sha256(photo),'hex'),''); result jsonb;
 req bytea:=sha256(convert_to(jsonb_build_array(target,expected,ref)::text,'UTF8'));
BEGIN
 IF expected IS NULL OR expected<1 OR style IS NULL OR style !~ '^[^/]{1,12}/[^/]{1,12}$' THEN RAISE check_violation; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(g.tenant_id::text,103));
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=g.principal_id AND operation='bot.avatar' AND idempotency_key=k;
 IF FOUND THEN
   IF prior.request_hash<>req THEN RAISE SQLSTATE 'HS001'; END IF;
   RETURN prior.response;
 END IF;
 UPDATE app.bots SET avatar=ref,avatar_jpeg=photo,revision=revision+1,updated_at=clock_timestamp()
  WHERE tenant_id=g.tenant_id AND owner_user_id=g.principal_id AND id=target AND state='active' AND revision=expected
  RETURNING * INTO b;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS001'; END IF;
 result:=jsonb_build_object('version',1,'bot',app.bot_view(b));
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
 http_status,result_ref,expires_at,response) VALUES(g.tenant_id,'customer','user',g.principal_id,'bot.avatar',k,req,
 200,target,clock_timestamp()+interval '1 day',result);
 RETURN result;
END $$;

CREATE FUNCTION app.avatar_image(token bytea,target uuid,version_hash text)
 RETURNS bytea LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',target); photo bytea;
BEGIN
 SELECT avatar_jpeg INTO STRICT photo FROM app.bots
  WHERE tenant_id=g.tenant_id AND owner_user_id=g.principal_id AND id=target AND state='active'
  AND avatar_jpeg IS NOT NULL AND split_part(avatar,'/',3)=version_hash FOR SHARE;
 RETURN photo;
END $$;
REVOKE ALL ON FUNCTION app.set_avatar(bytea,uuid,text,bigint,text,bytea),app.avatar_image(bytea,uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_avatar(bytea,uuid,text,bigint,text,bytea),app.avatar_image(bytea,uuid,text) TO hisuda_api;
-- +goose StatementEnd
