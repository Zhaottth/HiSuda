-- +goose Up
-- +goose StatementBegin
ALTER TABLE run.root_scopes ADD max_steps integer NOT NULL DEFAULT 100,
 ADD steps_used integer NOT NULL DEFAULT 0, ADD policy_version bigint NOT NULL DEFAULT 1,
 ADD children_started integer NOT NULL DEFAULT 0,
 ADD CHECK (steps_used BETWEEN 0 AND max_steps AND policy_version>0),
 ADD CHECK (children_started BETWEEN 0 AND max_children);
-- Never infer first starts from legacy creation counts.
DO $$ BEGIN
 IF EXISTS(SELECT FROM run.root_scopes WHERE children_created<>0) THEN
  RAISE EXCEPTION 'first start reconciliation required';
 END IF;
END $$;
GRANT CREATE ON SCHEMA run TO hisuda_execution;
GRANT SELECT,INSERT,UPDATE ON run.root_scopes,run.events,run.bot_leases,run.runs,run.dispatch_scopes TO hisuda_execution;
GRANT UPDATE(writer_owner,writer_until) ON run.sessions TO hisuda_execution;
GRANT SELECT,UPDATE(revision) ON app.rooms TO hisuda_execution;
DO $$ DECLARE name text; BEGIN
 FOREACH name IN ARRAY ARRAY['run.root_scopes','run.events','run.bot_leases','run.runs','run.dispatch_scopes','app.rooms'] LOOP
 EXECUTE format('CREATE POLICY local_execution ON %s TO hisuda_execution USING(session_user=''hisuda_runtime'' AND current_database()=''hisuda_test'')',name);
 END LOOP;
END $$;
SET LOCAL ROLE hisuda_execution;
DROP FUNCTION run.open_main(),run.append_history(bigint,bigint,text,jsonb);
CREATE OR REPLACE FUNCTION run.dev_main() RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; t app.tenants;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test'
 OR (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS DISTINCT FROM ARRAY[0,1,2,3]::bigint[] THEN RAISE EXCEPTION 'invalid development schema'; END IF;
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


CREATE FUNCTION run.open_main() RETURNS TABLE(sid text,epoch bigint,rev bigint)
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT id::text,writer_epoch,next_seq FROM run.dev_main()
$$;
CREATE FUNCTION run.write_fact(s run.sessions, rid uuid, root uuid, ev uuid, k text, payload jsonb)
 RETURNS bigint LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE parent uuid; kind text:=payload->>'kind'; head bigint;
 req uuid:=(payload->>'request')::uuid; callkey text:=payload->>'call'; wm jsonb; field text; ids jsonb;
BEGIN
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
 INSERT INTO run.history_entries(tenant_id,session_id,seq,entry_key,parent_entry_id,entry_kind,request_id,call_id,body,body_hash,root_id,run_id,source_event_id)
 VALUES(s.tenant_id,s.id,s.next_seq,k,parent,kind,req,callkey,payload,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),root,rid,ev);
 UPDATE run.sessions SET revision=revision+1,next_seq=next_seq+1,updated_at=clock_timestamp(),
 input_watermarks=wm,context_projection=jsonb_build_object('schema_version',1,'through_seq',s.next_seq)
 WHERE id=s.id RETURNING next_seq INTO head;
 RETURN head;
END $$;

CREATE FUNCTION run.lock_scope(s run.sessions, root uuid) RETURNS run.root_scopes
LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g run.root_scopes;
BEGIN
 IF s.room_id IS NOT NULL THEN
  PERFORM FROM app.rooms WHERE tenant_id=s.tenant_id AND id=s.room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 END IF;
 SELECT * INTO STRICT g FROM run.root_scopes WHERE tenant_id=s.tenant_id AND id=root FOR UPDATE;
 PERFORM FROM run.dispatch_scopes WHERE tenant_id=s.tenant_id AND consumer='runtime' FOR UPDATE;
 PERFORM FROM run.bot_leases WHERE bot_id=s.bot_id FOR UPDATE;
 PERFORM FROM run.sessions WHERE id=s.id FOR UPDATE;
 RETURN g;
END $$;

-- All writes revalidate independent owner, generation, epochs and leases after locking.
CREATE FUNCTION run.fence(rid uuid, worker uuid, gen bigint) RETURNS run.runs
LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.dev_main(); g run.root_scopes; a run.runs;
BEGIN
 SELECT * INTO STRICT a FROM run.runs WHERE id=rid AND session_id=s.id;
 g:=run.lock_scope(s,a.root_id);
 SELECT r.* INTO a FROM run.runs r JOIN run.bot_leases b ON b.owner_run_id=r.id
 JOIN run.sessions v ON v.writer_owner=r.id AND v.bot_id=b.bot_id AND v.id=r.session_id
 WHERE r.id=rid AND r.state='active' AND r.claim_owner=worker AND r.claim_generation=gen
 AND g.state='active' AND g.cancel_epoch=r.root_cancel_epoch
 AND b.epoch=r.bot_lease_epoch AND v.writer_epoch=r.session_writer_epoch
 AND least(b.expires_at,v.writer_until,r.claim_until,g.deadline)>clock_timestamp() FOR UPDATE OF r;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 RETURN a;
END $$;

CREATE FUNCTION run.submit_input(body jsonb, parent_run uuid, worker uuid, gen bigint)
 RETURNS TABLE(event_id uuid,replayed boolean) LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
#variable_conflict use_variable
DECLARE s run.sessions:=run.dev_main(); root uuid; ev uuid:=uuidv7(); prior run.events; h run.history_entries;
 data jsonb:=jsonb_build_object('schema_version',1,'input',body);
BEGIN
 IF body->>'kind' IS DISTINCT FROM 'user_input' OR body->>'mode' NOT IN ('direct','steer','follow') THEN RAISE check_violation; END IF;
 IF parent_run IS NOT NULL THEN root:=(run.fence(parent_run,worker,gen)).root_id; END IF;
 SELECT * INTO prior FROM run.events WHERE tenant_id=s.tenant_id AND source='dev_chat' AND dedupe_key=body->>'input';
 IF FOUND THEN
  IF prior.payload<>data THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN QUERY SELECT prior.id,true; RETURN;
 END IF;
 SELECT * INTO h FROM run.history_entries hh WHERE hh.session_id=s.id AND hh.entry_key='input/'||(body->>'input');
 IF FOUND THEN
  IF h.body<>body OR h.redacted_at IS NOT NULL THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN QUERY SELECT h.source_event_id,true; RETURN;
 END IF;
 IF root IS NULL THEN
  INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,deadline)
  VALUES(s.tenant_id,ev,'{"schema_version":1,"development":true}',4096,clock_timestamp()+interval '1 hour') RETURNING id INTO root;
 END IF;
 INSERT INTO run.dispatch_scopes(tenant_id,consumer) VALUES(s.tenant_id,'runtime') ON CONFLICT DO NOTHING;
 INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id)
 VALUES(ev,s.tenant_id,'runtime','dev_chat','input',body->>'input',encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,s.bot_tenant_id,s.bot_id);
 RETURN QUERY SELECT ev,false;
EXCEPTION WHEN unique_violation THEN
 SELECT * INTO STRICT prior FROM run.events WHERE tenant_id=s.tenant_id AND source='dev_chat' AND dedupe_key=body->>'input';
 IF prior.payload<>data THEN RAISE SQLSTATE 'HS001'; END IF;
 RETURN QUERY SELECT prior.id,true;
END $$;

CREATE FUNCTION run.claim_input(ev uuid, worker uuid) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.dev_main(); n bigint;
BEGIN
 UPDATE run.events SET state='claimed',claim_owner=worker,claim_generation=claim_generation+1,
 claim_until=clock_timestamp()+interval '5 seconds',attempts=attempts+1,revision=revision+1
 WHERE id=ev AND tenant_id=s.tenant_id AND bot_id=s.bot_id AND consumer='runtime' AND source='dev_chat'
 AND available_at<=clock_timestamp() AND (state='ready' OR (state='claimed' AND claim_until<=clock_timestamp()))
 RETURNING claim_generation INTO n;
 IF NOT FOUND THEN RAISE lock_not_available; END IF;
 RETURN n;
END $$;

CREATE FUNCTION run.next_input() RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT jsonb_build_object('id',e.id,'body',e.payload->'input') FROM run.dev_main() s JOIN run.events e ON e.bot_id=s.bot_id
 WHERE e.consumer='runtime' AND e.source='dev_chat' AND (e.state='ready' OR (e.state='claimed' AND e.claim_until<=clock_timestamp()))
 ORDER BY e.created_at,e.id LIMIT 1
$$;

CREATE FUNCTION run.admit(ev uuid, worker uuid, gen bigint, expected bigint, current_run uuid, current_gen bigint, pending text)
RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.dev_main(); g run.root_scopes; e run.events; b run.bot_leases; a run.runs;
 expiry timestamptz; h run.history_entries; data jsonb; resume boolean:=ev IS NULL;
BEGIN
 IF resume THEN
  SELECT * INTO STRICT h FROM run.history_entries WHERE session_id=s.id AND entry_key='input/'||pending
  AND NOT (s.input_watermarks->'processed' ? pending);
  ev:=h.source_event_id;
  IF ev IS NULL THEN
   -- A v2 input predates events. Bind a recovery event without rewriting its history.
   data:=jsonb_build_object('schema_version',1,'legacy',h.id);
   SELECT id INTO ev FROM run.events WHERE tenant_id=s.tenant_id AND source='legacy' AND dedupe_key=pending;
   IF NOT FOUND THEN
    ev:=uuidv7();
    INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,deadline)
    VALUES(s.tenant_id,ev,'{"schema_version":1,"development":true}',4096,clock_timestamp()+interval '1 hour') RETURNING id INTO root;
    INSERT INTO run.dispatch_scopes(tenant_id,consumer) VALUES(s.tenant_id,'runtime') ON CONFLICT DO NOTHING;
    INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id,state)
    VALUES(ev,s.tenant_id,'runtime','legacy','resume',pending,encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,s.bot_tenant_id,s.bot_id,'done');
   END IF;
  END IF;
 END IF;
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND tenant_id=s.tenant_id AND bot_id=s.bot_id AND consumer='runtime';
 root:=e.root_id;
 IF current_run IS NULL THEN
  g:=run.lock_scope(s,root);
  IF g.state<>'active' OR g.deadline<=clock_timestamp() THEN RAISE SQLSTATE 'HS002'; END IF;
  SELECT * INTO STRICT s FROM run.sessions WHERE id=s.id;
  IF s.next_seq<>expected THEN RAISE SQLSTATE 'HS002'; END IF;
  IF s.writer_until>clock_timestamp() THEN RAISE lock_not_available; END IF;
  IF resume AND s.input_watermarks->'processed' ? pending THEN RAISE SQLSTATE 'HS002'; END IF;
  expiry:=least(clock_timestamp()+interval '15 seconds',g.deadline);
  rid:=uuidv7();
  INSERT INTO run.bot_leases(bot_tenant_id,bot_id,owner_run_id,epoch,expires_at)
  VALUES(s.bot_tenant_id,s.bot_id,rid,1,expiry) ON CONFLICT(bot_id) DO UPDATE
  SET owner_run_id=excluded.owner_run_id,epoch=run.bot_leases.epoch+1,expires_at=expiry,revision=run.bot_leases.revision+1
  WHERE run.bot_leases.expires_at IS NULL OR run.bot_leases.expires_at<=clock_timestamp() RETURNING * INTO b;
  IF NOT FOUND THEN RAISE lock_not_available; END IF;
  UPDATE run.sessions SET writer_epoch=writer_epoch+1,writer_owner=rid,writer_until=expiry,revision=revision+1 WHERE id=s.id RETURNING * INTO s;
  UPDATE run.runs SET state='interrupted',ended_at=clock_timestamp(),revision=revision+1
  WHERE session_id=s.id AND state='active' AND claim_until<=clock_timestamp();
  run_gen:=b.epoch;
  INSERT INTO run.runs(id,tenant_id,root_id,session_id,event_refs,claim_owner,claim_generation,claim_until,
  session_writer_epoch,bot_lease_epoch,root_cancel_epoch,checkpoint)
  VALUES(rid,s.tenant_id,root,s.id,ARRAY[ev],worker,run_gen,expiry,s.writer_epoch,b.epoch,g.cancel_epoch,'{"schema_version":1}');
 ELSE
  a:=run.fence(current_run,worker,current_gen);
  IF a.root_id<>root OR resume THEN RAISE SQLSTATE 'HS002'; END IF;
  SELECT * INTO STRICT s FROM run.sessions WHERE id=s.id AND next_seq=expected;
  rid:=a.id; run_gen:=a.claim_generation;
  UPDATE run.runs SET event_refs=array_append(event_refs,ev) WHERE id=a.id;
 END IF;
 head:=s.next_seq;
 IF NOT resume THEN
  head:=run.write_fact(s,rid,root,ev,'input/'||e.dedupe_key,e.payload->'input');
  UPDATE run.events SET state='done',claim_owner=NULL,claim_until=NULL,revision=revision+1
  WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
  IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 END IF;
 RETURN NEXT;
END $$;

CREATE FUNCTION run.append_history(rid uuid,worker uuid,gen bigint,expected bigint,k text,body jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); s run.sessions;
BEGIN
 SELECT * INTO STRICT s FROM run.sessions WHERE id=a.session_id;
 IF s.next_seq<>expected OR body->>'kind'='user_input' THEN RAISE SQLSTATE 'HS002'; END IF;
 RETURN run.write_fact(s,rid,a.root_id,NULL,k,body);
END $$;

CREATE FUNCTION run.step_lease(rid uuid,worker uuid,gen bigint,action text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); expiry timestamptz; holder uuid;
BEGIN
 IF action='renew' THEN
  SELECT least(deadline,clock_timestamp()+interval '15 seconds') INTO expiry FROM run.root_scopes WHERE id=a.root_id;
  holder:=rid;
  UPDATE run.runs SET claim_until=expiry,revision=revision+1 WHERE id=rid;
 ELSIF action IN ('succeeded','interrupted','failed','yielded','cancelled') THEN
  UPDATE run.runs SET state=action,ended_at=clock_timestamp(),revision=revision+1 WHERE id=rid;
  PERFORM pg_notify('hisuda_ready','');
 ELSE RAISE check_violation; END IF;
 UPDATE run.sessions SET writer_until=expiry,writer_owner=holder,revision=revision+1 WHERE id=a.session_id;
 UPDATE run.bot_leases SET expires_at=expiry,owner_run_id=holder,revision=revision+1 WHERE owner_run_id=rid;
END $$;
GRANT EXECUTE ON FUNCTION run.open_main(),run.submit_input(jsonb,uuid,uuid,bigint),run.next_input(),
 run.claim_input(uuid,uuid),run.admit(uuid,uuid,bigint,bigint,uuid,bigint,text),
 run.append_history(uuid,uuid,bigint,bigint,text,jsonb),run.step_lease(uuid,uuid,bigint,text) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
