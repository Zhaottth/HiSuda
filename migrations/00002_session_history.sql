-- +goose Up
-- +goose StatementBegin
ALTER TABLE run.sessions
 DROP CONSTRAINT sessions_kind_check, DROP CONSTRAINT sessions_check,
 ADD COLUMN room_id uuid,
 ADD COLUMN scope_ref jsonb NOT NULL CHECK (jsonb_typeof(scope_ref)='object' AND scope_ref @> '{"schema_version":1}'),
 ADD COLUMN input_watermarks jsonb NOT NULL DEFAULT '{"schema_version":1,"received":0,"projected":[],"processed":[]}',
 ADD CHECK (kind IN ('main','restricted','child')),
 ADD CHECK (kind='restricted' OR tenant_id=bot_tenant_id),
 ADD CHECK ((kind='restricted')=(room_id IS NOT NULL)),
 ADD FOREIGN KEY(tenant_id,room_id) REFERENCES app.rooms(tenant_id,id);
CREATE UNIQUE INDEX sessions_one_restricted_per_room ON run.sessions(tenant_id,room_id,bot_id) WHERE kind='restricted';
ALTER TABLE run.history_entries DROP CONSTRAINT history_entries_entry_kind_check, DROP CONSTRAINT history_entries_check2,
 ADD CHECK(entry_kind IN ('user_input','model_response','control','tool_call','tool_result')),
 ADD CHECK((entry_kind='user_input')=(request_id IS NULL));

CREATE FUNCTION run.protect_scope() RETURNS trigger LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF (OLD.kind,OLD.room_id,OLD.tenant_id,OLD.bot_id,OLD.bot_tenant_id,OLD.scope_ref)
 IS DISTINCT FROM (NEW.kind,NEW.room_id,NEW.tenant_id,NEW.bot_id,NEW.bot_tenant_id,NEW.scope_ref)
 THEN RAISE check_violation USING MESSAGE='session scope immutable'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER protect_scope BEFORE UPDATE ON run.sessions FOR EACH ROW EXECUTE FUNCTION run.protect_scope();

CREATE FUNCTION run.require_main() RETURNS trigger LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF EXISTS(SELECT FROM app.bots b WHERE b.id=NEW.id AND b.state='active' AND NOT EXISTS(
 SELECT FROM run.sessions s WHERE s.id=b.main_session_id AND s.kind='main'
 AND s.bot_id=b.id AND s.tenant_id=b.tenant_id))
 THEN RAISE check_violation USING MESSAGE='active bot requires Main'; END IF;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER require_main AFTER INSERT OR UPDATE ON app.bots DEFERRABLE INITIALLY DEFERRED
 FOR EACH ROW EXECUTE FUNCTION run.require_main();

-- A synthetic identity only in the explicitly marked local cluster.
DO $$
DECLARE u uuid; t uuid; b uuid; s uuid; r uuid;
BEGIN
 IF current_database()<>'hisuda_test' OR session_user<>'hisuda_migrator'
 OR NOT EXISTS(SELECT FROM pg_database WHERE datname=current_database()
 AND shobj_description(oid,'pg_database')='hisuda v2 isolated test') THEN RAISE EXCEPTION 'development only'; END IF;
 INSERT INTO app.users(realm,display_name,locale,timezone,state) VALUES('customer','Development','zh-CN','UTC','active') RETURNING id INTO u;
 INSERT INTO app.tenants(kind,owner_user_id,name,state,settings)
 VALUES('personal',u,'Development','active','{"schema_version":1,"development":true}') RETURNING id INTO t;
 INSERT INTO app.tenant_members(tenant_id,user_id,role,state) VALUES(t,u,'owner','active');
 INSERT INTO app.bots(tenant_id,owner_user_id,name,persona,avatar) VALUES(t,u,'hisuda','hisuda','hisuda') RETURNING id INTO b;
 INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,config_version,scope_ref)
 VALUES(t,t,b,1,jsonb_build_object('schema_version',1,'owner',u,'purpose','dev_chat')) RETURNING id INTO s;
 INSERT INTO app.rooms(tenant_id,owner_user_id,kind,title,state,dm_bot_id,creation_key)
 VALUES(t,u,'dm','hisuda','active',b,'dm/'||b) RETURNING id INTO r;
 INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,user_id,bot_id,role,state)
 VALUES(t,r,t,u,NULL,'owner','active'),(t,r,t,NULL,b,'bot','active');
 UPDATE app.bots SET main_session_id=s,default_dm_id=r,state='active',revision=revision+1,updated_at=clock_timestamp() WHERE id=b;
END $$;

-- The service can only execute the three scoped functions below.
GRANT USAGE ON SCHEMA public TO hisuda_execution;
GRANT SELECT ON public.goose_db_version TO hisuda_execution;
GRANT SELECT ON app.tenants,app.users,app.tenant_members,app.bots,run.sessions,run.history_entries TO hisuda_execution;
GRANT UPDATE(revision) ON app.tenants,app.users,app.tenant_members,app.bots TO hisuda_execution;
GRANT UPDATE(revision,updated_at,writer_epoch,next_seq,input_watermarks,context_projection) ON run.sessions TO hisuda_execution;
GRANT INSERT ON run.history_entries TO hisuda_execution;
DO $$
DECLARE name text;
BEGIN
 FOREACH name IN ARRAY ARRAY['app.tenants','app.users','app.tenant_members','app.bots','run.sessions','run.history_entries']
 LOOP
 EXECUTE format('CREATE POLICY local_execution ON %s TO hisuda_execution USING(session_user=''hisuda_runtime'' AND current_database()=''hisuda_test'')',name);
 END LOOP;
END $$;
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

-- The transaction-local selector only narrows the authenticated development login.
CREATE FUNCTION run.dev_main() RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; t app.tenants;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test'
 OR (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS DISTINCT FROM ARRAY[0,1,2]::bigint[] THEN RAISE EXCEPTION 'invalid development schema'; END IF;
 SELECT * INTO STRICT t FROM app.tenants WHERE state='active' AND kind='personal'
 AND settings @> '{"development":true}' FOR SHARE;
 PERFORM set_config('hisuda.tenant_id',t.id::text,true),set_config('hisuda.actor',t.owner_user_id::text,true),
 set_config('hisuda.scope','dev_chat',true);
 SELECT ss.* INTO STRICT s FROM run.sessions ss
 JOIN app.bots b ON (ss.tenant_id,ss.bot_id,ss.id)=(b.tenant_id,b.id,b.main_session_id)
 JOIN app.tenant_members m ON (b.tenant_id,b.owner_user_id)=(m.tenant_id,m.user_id)
 JOIN app.users u ON u.id=m.user_id
 WHERE ss.tenant_id=t.id AND ss.kind='main' AND ss.state='active' AND b.state='active'
 AND m.role='owner' AND m.state='active' AND u.id=t.owner_user_id AND u.realm='customer' AND u.state='active'
 AND ss.config_version=b.config_version AND ss.scope_ref=jsonb_build_object('schema_version',1,'owner',u.id,'purpose','dev_chat')
 FOR SHARE OF b,m,u;
 RETURN s;
END $$;

-- This local single-Main writer is connection-scoped. No fabricated Run or BotLease.
CREATE FUNCTION run.open_main() RETURNS TABLE(sid text,epoch bigint,rev bigint) LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions;
BEGIN
 s:=run.dev_main();
 IF NOT pg_try_advisory_lock(604,hashtext(s.id::text)) THEN RAISE lock_not_available; END IF;
 RETURN QUERY UPDATE run.sessions SET writer_epoch=writer_epoch+1 WHERE id=s.id
 AND writer_owner IS NULL RETURNING id::text,writer_epoch,revision;
END $$;

CREATE FUNCTION run.read_main() RETURNS TABLE(n bigint,p bigint,k text,data jsonb,valid boolean,watermarks jsonb,head bigint)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions;
BEGIN
 s:=run.dev_main();
 RETURN QUERY SELECT h.seq,coalesce(parent.seq,0),h.entry_key,h.body,
 h.body_hash=encode(sha256(convert_to(h.body::text,'UTF8')),'hex') AND h.redacted_at IS NULL
 AND h.redaction_epoch=0 AND h.schema_version=1 AND h.visibility='private'
 AND h.request_id IS NOT DISTINCT FROM (h.body->>'request')::uuid
 AND h.call_id IS NOT DISTINCT FROM h.body->>'call',
 s.input_watermarks,s.next_seq
 FROM run.history_entries h LEFT JOIN run.history_entries parent
 ON parent.session_id=h.session_id AND parent.id=h.parent_entry_id
 WHERE h.tenant_id=s.tenant_id AND h.session_id=s.id ORDER BY h.seq;
END $$;

CREATE FUNCTION run.append_history(epoch bigint,expected bigint,k text,payload jsonb)
 RETURNS TABLE(rev bigint,replay boolean) LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; prior run.history_entries; parent uuid; kind text:=payload->>'kind';
 req uuid:=(payload->>'request')::uuid; callkey text:=payload->>'call'; wm jsonb; field text; ids jsonb;
BEGIN
 s:=run.dev_main();
 SELECT * INTO STRICT s FROM run.sessions WHERE id=s.id FOR UPDATE;
 SELECT * INTO prior FROM run.history_entries WHERE session_id=s.id AND entry_key=k;
 IF FOUND THEN
  IF prior.body<>payload OR prior.redacted_at IS NOT NULL THEN RAISE SQLSTATE 'HS001' USING MESSAGE='key conflict'; END IF;
  RETURN QUERY SELECT s.revision,true; RETURN;
 END IF;
 IF s.revision<>expected OR s.writer_epoch<>epoch OR s.writer_owner IS NOT NULL OR NOT EXISTS(
 SELECT FROM pg_locks WHERE pid=pg_backend_pid() AND locktype='advisory' AND granted AND mode='ExclusiveLock'
 AND classid=604 AND objid=hashtext(s.id::text)::oid AND objsubid=2)
 THEN RAISE SQLSTATE 'HS002' USING MESSAGE='stale writer'; END IF;
 wm:=s.input_watermarks;
 IF kind='user_input' THEN
  IF k IS DISTINCT FROM 'input/'||(payload->>'input') OR payload->>'mode' NOT IN ('direct','steer','follow')
  OR length(payload->>'input') NOT BETWEEN 1 AND 128 OR octet_length(payload->'message'->>'content') NOT BETWEEN 1 AND 1024
  THEN RAISE check_violation; END IF;
  wm:=jsonb_set(wm,'{received}',to_jsonb((wm->>'received')::bigint+1));
 ELSIF kind='control' THEN
  ids:=payload->'inputs'; field:='projected';
  IF jsonb_typeof(ids) IS DISTINCT FROM 'array' OR jsonb_array_length(ids)=0 OR EXISTS(
   SELECT FROM jsonb_array_elements_text(ids) x WHERE NOT EXISTS(SELECT FROM run.history_entries h
   WHERE h.session_id=s.id AND h.entry_key='input/'||x AND h.entry_kind='user_input')) THEN RAISE check_violation; END IF;
 ELSE
  SELECT id,body->'inputs' INTO STRICT parent,ids FROM run.history_entries
   WHERE session_id=s.id AND request_id=req AND entry_kind='control';
  IF kind='model_response' AND payload->>'state'='completed' THEN field:='processed'; END IF;
  IF kind='tool_result' THEN
   SELECT id INTO STRICT parent FROM run.history_entries WHERE session_id=s.id AND request_id=req
    AND entry_kind='tool_call' AND call_id=callkey;
  END IF;
 END IF;
 IF field IS NOT NULL THEN
  wm:=jsonb_set(wm,ARRAY[field],(SELECT jsonb_agg(DISTINCT x ORDER BY x) FROM jsonb_array_elements((wm->field)||ids) x));
 END IF;
 INSERT INTO run.history_entries(tenant_id,session_id,seq,entry_key,parent_entry_id,entry_kind,request_id,call_id,body,body_hash)
 VALUES(s.tenant_id,s.id,s.next_seq,k,parent,kind,req,callkey,payload,encode(sha256(convert_to(payload::text,'UTF8')),'hex'));
 RETURN QUERY UPDATE run.sessions SET revision=revision+1,next_seq=next_seq+1,updated_at=clock_timestamp(),
 input_watermarks=wm,context_projection=jsonb_build_object('schema_version',1,'through_seq',s.next_seq)
 WHERE id=s.id RETURNING revision,false;
END $$;
GRANT EXECUTE ON FUNCTION run.open_main(),run.read_main(),run.append_history(bigint,bigint,text,jsonb) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
