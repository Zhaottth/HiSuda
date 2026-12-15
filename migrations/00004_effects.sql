-- +goose Up
-- +goose StatementBegin
DO $$ BEGIN
 IF EXISTS(SELECT FROM run.effects WHERE request_id IS NOT NULL) THEN RAISE EXCEPTION 'unmapped legacy request'; END IF;
END $$;
ALTER TABLE run.effects DROP CONSTRAINT effects_request_id_check,
 ALTER request_id TYPE uuid USING NULL::uuid;
GRANT SELECT,INSERT,UPDATE ON run.effects TO hisuda_execution;
CREATE POLICY local_execution ON run.effects TO hisuda_execution
 USING(session_user='hisuda_runtime' AND current_database()='hisuda_test');
CREATE FUNCTION run.guard_intent() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,run,pg_temp AS $$
BEGIN
 IF (NEW.tenant_id,NEW.executor,NEW.operation_key,NEW.intent_hash,NEW.args_ref,NEW.root_id,NEW.session_id,
 NEW.request_id,NEW.call_id,NEW.tool_name,NEW.tool_version,NEW.originating_run_id,NEW.kind,NEW.action)
 IS DISTINCT FROM (OLD.tenant_id,OLD.executor,OLD.operation_key,OLD.intent_hash,OLD.args_ref,OLD.root_id,OLD.session_id,
 OLD.request_id,OLD.call_id,OLD.tool_name,OLD.tool_version,OLD.originating_run_id,OLD.kind,OLD.action)
 OR (OLD.dispatch_evidence @> '{"reconciliation_only":true}' AND
 (NOT NEW.dispatch_evidence @> '{"reconciliation_only":true}' OR NEW.state='dispatching'))
 THEN RAISE check_violation; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER immutable_intent BEFORE UPDATE ON run.effects FOR EACH ROW EXECUTE FUNCTION run.guard_intent();
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.dev_main() RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; t app.tenants;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test'
 OR (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS DISTINCT FROM ARRAY[0,1,2,3,4]::bigint[] THEN RAISE EXCEPTION 'invalid development schema'; END IF;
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


-- Fixed runtime executor. No permissions to issue new product actions or infer
-- supplier idempotency from a request UUID.
CREATE FUNCTION run.prepare_effect(rid uuid,worker uuid,gen bigint,op text,req uuid,callkey text,args jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); d text; f run.effects; k text;
BEGIN
 k:=CASE WHEN callkey IS NULL THEN 'model' ELSE 'tool' END;
 IF args->>'schema_version' IS DISTINCT FROM '1' OR op IS DISTINCT FROM
 k||'/'||replace(req::text,'-','')||'/'||coalesce(callkey,'') THEN RAISE check_violation; END IF;
 d:=encode(sha256(convert_to(args::text,'UTF8')),'hex');
 INSERT INTO run.effects(tenant_id,executor,kind,operation_key,intent_hash,root_id,session_id,request_id,call_id,
 originating_run_id,action,tool_name,tool_version,args_ref,args_hash,replay_policy)
 VALUES(a.tenant_id,'runtime',k,op,d,a.root_id,a.session_id,req,callkey,rid,k,args->>'name',args->>'version',args,d,'verify')
 ON CONFLICT(tenant_id,operation_key) DO NOTHING;
 SELECT * INTO STRICT f FROM run.effects WHERE tenant_id=a.tenant_id AND operation_key=op FOR UPDATE;
 IF f.root_id IS DISTINCT FROM a.root_id OR f.session_id IS DISTINCT FROM a.session_id OR f.executor<>'runtime' OR f.intent_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
 IF f.state<>'prepared' THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN f.revision;
END $$;

CREATE FUNCTION run.dispatch_effect(rid uuid,worker uuid,gen bigint,op text,rev bigint)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); attempt bigint;
BEGIN
 UPDATE run.effects SET state='dispatching',dispatch_owner=worker,dispatch_generation=dispatch_generation+1,
 dispatch_until=clock_timestamp()+interval '50 seconds',revision=revision+1,updated_at=clock_timestamp(),
 dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||jsonb_build_object(
 'attempt',operation_key||'/'||(dispatch_generation+1),'generation',dispatch_generation+1,
 'request_started_at',clock_timestamp(),'run',rid,'phase','authorized'))
 WHERE tenant_id=a.tenant_id AND operation_key=op AND executor='runtime' AND root_id=a.root_id AND session_id=a.session_id
 AND revision=rev AND state='prepared' AND cancel_requested_at IS NULL AND dispatch_evidence @> '{"reconciliation_only":false}'
 RETURNING dispatch_generation INTO attempt;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN attempt;
END $$;

CREATE FUNCTION run.observe_effect(rid uuid,worker uuid,gen bigint,op text,attempt bigint,rev bigint,outcome text,evidence jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen);
BEGIN
 IF outcome NOT IN ('succeeded','failed','cancelled','unknown') OR evidence->>'schema_version' IS DISTINCT FROM '1'
 OR outcome='cancelled' AND evidence->>'proof' IS DISTINCT FROM 'unsent'
 THEN RAISE check_violation; END IF;
 UPDATE run.effects SET state=outcome,receipt=evidence,dispatch_owner=NULL,dispatch_until=NULL,
 revision=revision+1,updated_at=clock_timestamp(),next_check_at=CASE WHEN outcome='unknown' THEN clock_timestamp() END,
 dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||jsonb_build_object(
 'generation',attempt,'phase',outcome,'observed_at',clock_timestamp(),'provider',evidence->'provider'))
 WHERE tenant_id=a.tenant_id AND operation_key=op AND executor='runtime' AND root_id=a.root_id AND session_id=a.session_id
 AND dispatch_owner=worker AND dispatch_generation=attempt AND revision=rev AND state='dispatching' AND dispatch_until>clock_timestamp();
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
END $$;

-- Recovery never authorizes I/O. No provider query or verified external retry
-- contract is available for this development adapter.
CREATE FUNCTION run.reconcile() RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.dev_main(); n integer;
BEGIN
 WITH due AS (SELECT id FROM run.effects WHERE session_id=s.id AND executor='runtime'
 AND state='dispatching' AND dispatch_until<=clock_timestamp() ORDER BY id LIMIT 16 FOR UPDATE SKIP LOCKED)
 UPDATE run.effects e SET state='unknown',dispatch_owner=NULL,dispatch_until=NULL,dispatch_generation=dispatch_generation+1,
 revision=revision+1,updated_at=clock_timestamp(),next_check_at=clock_timestamp(),
 dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||jsonb_build_object(
 'phase','expired','generation',dispatch_generation,'at',clock_timestamp()))
 FROM due WHERE e.id=due.id;
 GET DIAGNOSTICS n=ROW_COUNT;
 RETURN n;
END $$;

CREATE FUNCTION run.prepared_model(rid uuid,worker uuid,gen bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen);
BEGIN
 IF EXISTS(SELECT FROM run.effects WHERE root_id=a.root_id AND executor='runtime' AND state IN ('unknown','pending','dispatching')
 AND NOT (state='unknown' AND kind='model' AND EXISTS (SELECT FROM run.history_entries h
 WHERE h.session_id=a.session_id AND h.request_id=run.effects.request_id AND h.entry_kind='model_response' AND h.body->>'state'='interrupted'))) THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN (SELECT args_ref->'spec' FROM run.effects WHERE root_id=a.root_id AND executor='runtime' AND kind='model' AND state='prepared');
END $$;
GRANT EXECUTE ON FUNCTION run.prepare_effect(uuid,uuid,bigint,text,uuid,text,jsonb),run.dispatch_effect(uuid,uuid,bigint,text,bigint),
 run.observe_effect(uuid,uuid,bigint,text,bigint,bigint,text,jsonb),run.reconcile(),run.prepared_model(uuid,uuid,bigint) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd
